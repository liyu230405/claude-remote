"""claude-remote daemon：在游戏本上运行 Claude（Agent SDK），通过 WebSocket 把会话同步到 iPad App。

环境变量：
  ANTHROPIC_API_KEY        你的 API key（只存在本机，App 拿不到）
  CR_TOKEN                 访问令牌（必填，App 连接时带上）
  CR_WORKDIR               Claude 的工作目录（默认 ~/claude-work）
  CR_HOST / CR_PORT        监听地址（默认 0.0.0.0:8765）
  CR_MODEL                 可选，指定模型
  CR_FAKE=1                不调用 API，用假数据测试 App 和协议
  CR_SHUTDOWN_ON_UNPLUG=1  拔电 60 秒后中断所有会话并关机（游戏本用）
"""
import asyncio
import json
import math
import os
import platform
import re
import secrets
import shutil
import subprocess
import time
import uuid
from contextlib import asynccontextmanager
from pathlib import Path

import psutil
from fastapi import FastAPI, HTTPException, Request, WebSocket, WebSocketDisconnect
from urllib.parse import unquote

import claude_agent_sdk as sdk

TOKEN = os.environ.get("CR_TOKEN", "")
WORKDIR = Path(os.environ.get("CR_WORKDIR", str(Path.home() / "claude-work"))).expanduser()
FAKE = os.environ.get("CR_FAKE") == "1"
SHUTDOWN_ON_UNPLUG = os.environ.get("CR_SHUTDOWN_ON_UNPLUG") == "1"
# 任何模式下都自动放行的只读工具
AUTO_ALLOW = {"Read", "Glob", "Grep", "LS", "TodoWrite"}
MAX_TEXT = 4000

# App 里可选的模式。auto 是本项目自己的规则（不是 SDK 的分类器模式，中转站未必支持）：
# 编辑文件和普通命令直接执行，只有下面 DANGER 匹配到的命令才弹窗。
# 名称与 Claude Code 菜单一致：(名称, 说明)
MODES = {
    "auto": ("Auto", "Claude 自行处理权限，仅危险命令询问"),
    "default": ("Manual", "改动前总是询问"),
    "acceptEdits": ("Accept edits", "自动接受文件编辑"),
    "plan": ("Plan", "先出计划，不做改动"),
    "bypass": ("Bypass permissions", "全部放行"),
}
EFFORTS = ["low", "medium", "high", "xhigh", "max"]
DEFAULT_EFFORT = os.environ.get("CR_DEFAULT_EFFORT", "high")
_SDK_MODE = {"auto": "acceptEdits", "default": "default", "acceptEdits": "acceptEdits",
             "plan": "plan", "bypass": "bypassPermissions"}
DEFAULT_MODE = os.environ.get("CR_DEFAULT_MODE", "auto")


def sdk_mode(mode: str) -> str:
    return _SDK_MODE.get(mode, "default")


DANGER = re.compile(
    r"\brm\s+(-\w*[rf]\w*\s+)+|\brmdir\b|\bdel\s+/[sq]|\brd\s+/s|Remove-Item.*-Recurse|\bformat\s+[a-z]:"
    r"|\bmkfs|\bdd\s+if=|\bshutdown\b|\breboot\b|\bgit\s+push\b.*(-f\b|--force)|\bgit\s+reset\s+--hard"
    r"|\bgit\s+clean\s+-\w*f|\b(curl|wget|iwr|Invoke-WebRequest)\b[^|]*\|\s*(sh|bash|iex|python)"
    r"|\bsudo\b|\bchmod\s+-R|\bchown\s+-R|\bkill(all)?\s+-9|\btaskkill\b|>\s*/dev/sd|\bdrop\s+(table|database)\b",
    re.IGNORECASE)


def is_dangerous(tool: str, tool_input: dict) -> bool:
    if tool in ("Bash", "PowerShell"):
        return bool(DANGER.search(str(tool_input.get("command", ""))))
    # 写到工作目录以外的敏感位置也问一下
    path = str(tool_input.get("file_path") or tool_input.get("path") or "")
    return any(s in path.replace("\\", "/") for s in ("/.ssh/", "/.claude/", "/etc/", "/Windows/System32"))


def _models() -> dict:
    """App 里可选的模型：别名 → 实际模型名。实际名取自 settings.json 的 ANTHROPIC_DEFAULT_*_MODEL（中转站命名）。"""
    env = {**settings_env_file(), **os.environ}
    out = {}
    for alias in ("opus", "sonnet", "haiku"):
        out[alias] = env.get(f"ANTHROPIC_DEFAULT_{alias.upper()}_MODEL") or alias
    return out


def settings_env_file() -> dict:
    try:
        env = json.loads((Path.home() / ".claude" / "settings.json").read_text(encoding="utf-8")).get("env") or {}
        return {k: str(v) for k, v in env.items()}
    except Exception:
        return {}


MODELS = _models()
DEFAULT_MODEL = os.environ.get("CR_DEFAULT_MODEL", "sonnet")
if DEFAULT_MODEL not in MODELS:
    DEFAULT_MODEL = "sonnet"

# ---- 卡顿提示：判断"在思考 / 在跑工具 / 出问题了" ----
# 模型阶段（思考、输出、等待）多久没有新内容算"可能卡住"。高 effort 深度思考本来就慢，阈值放宽。
# CR_STALL_WARN / CR_STALL_BAD（秒）可覆盖，测试时调小。
HEARTBEAT_S = 1.5


def stall_limits(effort: str) -> tuple[float, float]:
    deep = effort in ("xhigh", "max")
    warn = float(os.environ.get("CR_STALL_WARN") or (90 if deep else 45))
    bad = float(os.environ.get("CR_STALL_BAD") or (240 if deep else 120))
    return warn, max(bad, warn)


def _dur(sec: float) -> str:
    sec = int(sec)
    return f"{sec} 秒" if sec < 60 else f"{sec // 60} 分 {sec % 60} 秒"


MODEL_PHASES = {
    "waiting": "正在思考",
    "thinking": "正在思考",
    "writing": "正在输出回答",
    "tool_input": "正在生成工具调用",
}


def classify_activity(phase: str, idle: float, effort: str, tool: str = "", tool_elapsed: float = 0,
                      retry: dict | None = None, now: float | None = None) -> dict:
    """把当前状态翻译成 {level: ok|warn|bad, label, detail}。纯函数，方便测试。
    idle = 距离上次收到任何输出（含思考内容）过了多久。"""
    if phase == "dead":
        return {"level": "bad", "label": "Claude 进程已退出", "detail": "本机上的 Claude 进程没了，这一轮不会再有输出。点停止后重新发送。"}
    if phase == "approval":
        return {"level": "ok", "label": f"等待你批准 {tool}", "detail": "批准或拒绝之后才会继续，不是卡住。"}
    if phase == "retry" and retry:
        now = now or time.time()
        n, m = retry.get("attempt", 0), retry.get("max_retries", 0)
        remain = retry.get("ts", now) + retry.get("delay_ms", 0) / 1000 - now
        why = retry.get("error") or "未知错误"
        if retry.get("status"):
            why += f"（HTTP {retry['status']}）"
        if retry.get("waited_ms"):
            why += f"，已等待 {_dur(retry['waited_ms'] / 1000)} 无响应"
        nxt = f"{math.ceil(remain)} 秒后重试" if remain > 0 else "正在重试…"
        return {"level": "bad" if n >= 4 else "warn", "label": f"接口出错，重试中（{n}/{m}）",
                "detail": f"{why}。{nxt}。多半是中转站或网络问题，不是模型在思考。"}
    if phase == "tool":
        d = "命令仍在运行，是工具在跑，不是模型卡住。" if tool_elapsed >= 60 else ""
        return {"level": "ok", "label": f"正在执行 {tool}", "detail": d}
    label = MODEL_PHASES.get(phase, "处理中")
    warn, bad = stall_limits(effort)
    if idle >= bad:
        return {"level": "bad", "label": "疑似卡住",
                "detail": f"已 {_dur(idle)} 没有任何输出，也没报错。很可能网络或中转站卡住了，建议点停止后重试。"}
    if idle >= warn:
        return {"level": "warn", "label": f"{label}…好久没动静了",
                "detail": f"已 {_dur(idle)} 没有新内容。effort {effort} 时深度思考可能要几分钟；若一直不动，可以停止后重试。"}
    return {"level": "ok", "label": label, "detail": ""}


clients: set[WebSocket] = set()
lives: dict[str, "Live"] = {}
pending: dict[str, asyncio.Future] = {}
pending_info: dict[str, dict] = {}


@asynccontextmanager
async def lifespan(_app):
    WORKDIR.mkdir(parents=True, exist_ok=True)
    task = asyncio.create_task(status_loop())
    yield
    task.cancel()


app = FastAPI(lifespan=lifespan)


async def broadcast(msg: dict):
    data = json.dumps(msg, ensure_ascii=False, default=str)
    for ws in list(clients):
        try:
            await ws.send_text(data)
        except Exception:
            clients.discard(ws)


def clip(s, n=MAX_TEXT):
    s = s if isinstance(s, str) else json.dumps(s, ensure_ascii=False, default=str)
    return s if len(s) <= n else s[:n] + f"\n…（截断，共 {len(s)} 字符）"


def result_text(content):
    if isinstance(content, list):
        return "\n".join(c.get("text", "") if isinstance(c, dict) else str(c) for c in content)
    return content if isinstance(content, str) else ("" if content is None else str(content))


def gpu_info():
    if not shutil.which("nvidia-smi"):
        return None
    try:
        out = subprocess.run(
            ["nvidia-smi", "--query-gpu=name,utilization.gpu,memory.used,memory.total,temperature.gpu",
             "--format=csv,noheader,nounits"], capture_output=True, text=True, timeout=5).stdout.strip()
        name, util, used, total, temp = [x.strip() for x in out.splitlines()[0].split(",")]
        return {"name": name, "util": int(util), "mem_used": int(used), "mem_total": int(total), "temp": int(temp)}
    except Exception:
        return None


def machine_status():
    b = psutil.sensors_battery()
    return {"host": platform.node(), "cpu": psutil.cpu_percent(), "ram": psutil.virtual_memory().percent,
            "plugged": None if b is None else b.power_plugged, "battery": None if b is None else round(b.percent),
            "gpu": gpu_info(), "running": [k for k, v in lives.items() if v.busy], "fake": FAKE}


async def status_loop():
    unplugged_since = None
    while True:
        st = await asyncio.to_thread(machine_status)
        await broadcast({"type": "status", **st})
        if SHUTDOWN_ON_UNPLUG and st["plugged"] is False:
            unplugged_since = unplugged_since or time.time()
            if time.time() - unplugged_since > 60:
                await broadcast({"type": "notice", "text": "游戏本已断电超过 60 秒：中断所有会话并关机"})
                for live in lives.values():
                    await live.interrupt()
                await asyncio.sleep(3)
                if platform.system() == "Windows":
                    subprocess.run(["shutdown", "/s", "/t", "30"])
                return
        else:
            unplugged_since = None
        await asyncio.sleep(5)


class Live:
    """一个正在内存里的会话：持有 SDK 客户端、事件日志（供重连回放）、忙闲状态。"""

    def __init__(self, sid: str, resume: str | None = None, title: str = "新会话",
                 cwd: str | None = None, mode: str | None = None, model: str | None = None,
                 effort: str | None = None):
        self.sid = sid
        self.sdk_id = resume
        self.seen_ids: set[str] = {resume} if resume else set()
        self.title = title
        # 续聊历史会话时用它原来的目录，否则 resume 找不到会话文件
        self.cwd = cwd if cwd and Path(cwd).is_dir() else str(WORKDIR)
        self.mode = mode if mode in MODES else DEFAULT_MODE
        self.model = model if model in MODELS else DEFAULT_MODEL
        self.effort = effort if effort in EFFORTS else DEFAULT_EFFORT
        self.events: list[dict] = []
        self.busy = False
        self.client: sdk.ClaudeSDKClient | None = None
        self.task: asyncio.Task | None = None
        self.reader: asyncio.Task | None = None   # 常驻读消息的任务：一次提问之后 Claude 自己追加的输出也能收到
        self.beat: asyncio.Task | None = None
        self.turn_done = asyncio.Event()
        self.cost = 0.0
        self.tokens = {"input": 0, "output": 0, "cache_read": 0}
        self.reset_activity()

    # ---- 活动跟踪（给 App 的卡顿提示用）----
    def reset_activity(self):
        now = time.time()
        self.turn_start = now
        self.last_progress = now      # 上次收到任何输出
        self.model_phase = "waiting"  # waiting / thinking / writing / tool_input
        self.model_tool = ""
        self.running_tools: dict[str, tuple[str, float]] = {}
        self.approvals = 0
        self.retry: dict | None = None
        self._pk: tuple | None = None
        self._pk_ts = now

    def progress(self, phase: str | None = None, tool: str | None = None):
        """收到任何输出都算"还活着"：清掉重试状态，重置无输出计时。"""
        self.last_progress = time.time()
        self.retry = None
        if phase:
            self.model_phase = phase
            self.model_tool = tool or ""

    def proc_dead(self) -> bool:
        proc = getattr(getattr(self.client, "_transport", None), "_process", None)
        return proc is not None and getattr(proc, "returncode", None) is not None

    def activity(self) -> dict | None:
        if not self.busy:
            return None
        now = time.time()
        tool, tool_elapsed = "", 0.0
        if self.proc_dead():
            phase = "dead"
        elif self.approvals:
            phase = "approval"
            tool = next(iter(pending_info.values()), {}).get("tool", "") if pending_info else ""
        elif self.retry:
            phase = "retry"
        elif self.running_tools:
            phase = "tool"
            tid = max(self.running_tools, key=lambda k: self.running_tools[k][1])
            tool = self.running_tools[tid][0]
            tool_elapsed = now - min(t for _, t in self.running_tools.values())
        else:
            phase, tool = self.model_phase, self.model_tool
        key = (phase, tool)
        if key != self._pk:
            self._pk, self._pk_ts = key, now
        idle = now - self.last_progress
        info = classify_activity(phase, idle, self.effort, tool, tool_elapsed, self.retry, now)
        if phase == "approval":
            for p in pending_info.values():
                if p.get("sid") == self.sid:
                    info["label"] = f"等待你批准 {p.get('tool', '')}"
        return {"phase": phase, **info, "tool": tool, "idle": round(idle, 1),
                "timer": round(tool_elapsed if phase == "tool" else now - self._pk_ts, 1),
                "elapsed": round(now - self.turn_start, 1)}

    async def _heartbeat(self):
        while True:
            a = self.activity()
            if a:
                await broadcast({"type": "activity", "sid": self.sid, **a})
            await asyncio.sleep(HEARTBEAT_S)

    async def emit(self, ev: dict):
        ev = {"sid": self.sid, "ts": time.time(), **ev}
        self.events.append(ev)
        del self.events[:-2000]
        await broadcast(ev)

    def summary(self):
        return {"sid": self.sid, "sdk_id": self.sdk_id, "title": self.title, "busy": self.busy,
                "cost": round(self.cost, 4), "tokens": self.tokens, "live": True,
                "cwd": self.cwd, "mode": self.mode, "model": self.model, "effort": self.effort, "last_modified": time.time() * 1000}

    async def set_options(self, mode: str | None, model: str | None, effort: str | None = None):
        """切换模式/模型/effort。模式和模型对运行中的客户端即时生效；
        effort 只能在启动时设置，所以空闲时断开客户端，下一条消息用 resume 重新连接（会话不丢）。"""
        if effort and effort in EFFORTS and effort != self.effort:
            self.effort = effort
            if self.client and not self.busy:
                await self.close_client()
        if mode and mode in MODES and mode != self.mode:
            self.mode = mode
            if self.client:
                await self.client.set_permission_mode(sdk_mode(mode))
        if model and model in MODELS and model != self.model:
            self.model = model
            if self.client:
                await self.client.set_model(MODELS[model])
        await self.emit({"type": "system", "text": f"模式 {MODES[self.mode][0]} · 模型 {self.model} · effort {self.effort}"})
        await broadcast({"type": "session_update", **self.summary()})

    async def can_use_tool(self, tool, tool_input, ctx):
        # 只有 SDK 判定需要询问时才会走到这里；按当前模式决定是否打扰用户
        if tool in AUTO_ALLOW or self.mode == "bypass":
            return sdk.PermissionResultAllow()
        if self.mode == "auto" and not is_dangerous(tool, tool_input):
            return sdk.PermissionResultAllow()
        pid = uuid.uuid4().hex[:12]
        fut = asyncio.get_running_loop().create_future()
        pending[pid] = fut
        info = {"type": "permission_request", "sid": self.sid, "id": pid, "tool": tool,
                "input": clip(tool_input, 2000), "title": getattr(ctx, "title", None)}
        pending_info[pid] = info
        self.approvals += 1
        await broadcast(info)
        try:
            ok, note = await fut
        finally:
            self.approvals = max(0, self.approvals - 1)
            self.progress()
            pending.pop(pid, None)
            pending_info.pop(pid, None)
            await broadcast({"type": "permission_resolved", "sid": self.sid, "id": pid})
        if ok:
            return sdk.PermissionResultAllow()
        return sdk.PermissionResultDeny(message=note or "用户在 App 上拒绝了这一步")

    async def ensure_client(self):
        if self.client:
            return
        opts = sdk.ClaudeAgentOptions(
            cwd=self.cwd, resume=self.sdk_id, include_partial_messages=True,
            can_use_tool=self.can_use_tool, permission_mode=sdk_mode(self.mode),
            system_prompt={"type": "preset", "preset": "claude_code"},
            # 不加载 user/project 设置：否则 settings 里的 permissions 会绕过 App 的模式控制（实测）。
            # 中转凭据和模型名由 settings_env() 显式注入。
            setting_sources=[], env=settings_env(),
            model=MODELS[self.model], effort=self.effort)
        self.client = sdk.ClaudeSDKClient(options=opts)
        await self.client.connect()
        self.reader = asyncio.create_task(self._read_loop(self.client))

    async def _read_loop(self, client):
        """常驻读取 Claude 的所有输出，不在第一个 ResultMessage 就停。
        后台命令/子任务完成后 Claude 会自己接着说话（新一轮），以前这些输出没人读，看板就只剩第一段。"""
        try:
            async for m in client.receive_messages():
                if client is not self.client:
                    return
                # 空闲时收到模型输出 = Claude 自发开了新一轮，补上忙碌状态和心跳
                if not self.busy and isinstance(m, (sdk.StreamEvent, sdk.AssistantMessage)):
                    self.begin_turn()
                await self.handle(m)
            # 迭代器结束：Claude 进程退出了
            if client is self.client:
                self.client = None
                if self.busy:
                    await self.emit({"type": "error", "text": "Claude 进程已退出"})
                    await self.end_turn()
        except asyncio.CancelledError:
            raise
        except Exception as e:
            if client is self.client:
                self.client = None
                await self.emit({"type": "error", "text": f"{type(e).__name__}: {e}"})
                await self.end_turn()

    def begin_turn(self):
        self.busy = True
        self.turn_done.clear()
        self.reset_activity()
        if self.beat:
            self.beat.cancel()
        self.beat = asyncio.create_task(self._heartbeat())
        asyncio.create_task(broadcast({"type": "session_update", **self.summary()}))

    async def end_turn(self):
        if not self.busy:
            return
        self.busy = False
        if self.beat:
            self.beat.cancel()
            self.beat = None
        self.turn_done.set()
        await broadcast({"type": "activity", "sid": self.sid, "phase": "idle"})
        await self.emit({"type": "turn_end"})
        await broadcast({"type": "session_update", **self.summary()})

    async def send(self, text: str):
        if self.busy:
            await self.emit({"type": "notice", "text": "上一条还在执行，先等它结束或点停止"})
            return
        if self.title == "新会话":
            self.title = text.strip().splitlines()[0][:40] or "新会话"
        self.begin_turn()
        await self.emit({"type": "user", "text": text})
        self.task = asyncio.create_task(self._run(text))

    async def _run(self, text: str):
        try:
            if FAKE:
                await fake_turn(self, text)
            else:
                await self.ensure_client()
                await self.client.query(text)
                # 回合结束由 _read_loop 读到 ResultMessage 时 end_turn() 触发
                await self.turn_done.wait()
        except asyncio.CancelledError:
            await self.emit({"type": "notice", "text": "已停止"})
        except Exception as e:
            await self.emit({"type": "error", "text": f"{type(e).__name__}: {e}"})
            await self.close_client()
        finally:
            await self.end_turn()

    async def handle(self, m):
        # 子 agent / 后台任务的输出同样说明"还活着"
        if not (isinstance(m, sdk.SystemMessage) and m.subtype == "api_retry"):
            self.progress()
        if isinstance(m, sdk.StreamEvent):
            ev = m.event or {}
            et = ev.get("type")
            if et == "message_start":
                self.model_phase, self.model_tool = "waiting", ""
            elif et == "content_block_start":
                cb = ev.get("content_block") or {}
                bt = cb.get("type", "")
                if bt in ("thinking", "redacted_thinking"):
                    self.model_phase, self.model_tool = "thinking", ""
                elif bt == "text":
                    self.model_phase, self.model_tool = "writing", ""
                elif bt in ("tool_use", "server_tool_use"):
                    self.model_phase, self.model_tool = "tool_input", cb.get("name", "")
            elif et == "content_block_delta":
                d = ev.get("delta", {})
                if d.get("type") == "text_delta":
                    await broadcast({"type": "text_delta", "sid": self.sid, "text": d.get("text", "")})
        elif isinstance(m, sdk.SystemMessage):
            if m.subtype == "api_retry":
                d = m.data or {}
                nr = d.get("no_response") or {}
                self.retry = {"attempt": d.get("attempt", 0), "max_retries": d.get("max_retries", 0),
                              "delay_ms": d.get("retry_delay_ms", 0), "status": d.get("error_status"),
                              "error": str(d.get("error") or ""), "waited_ms": nr.get("waited_ms"), "ts": time.time()}
            elif m.subtype == "init":
                self.sdk_id = m.data.get("session_id", self.sdk_id)
                self.seen_ids.add(self.sdk_id)
                await self.emit({"type": "system", "text": f"模型 {m.data.get('model')} · 目录 {m.data.get('cwd')}"})
        elif isinstance(m, sdk.AssistantMessage):
            if m.parent_tool_use_id:
                return  # 子 agent 内部消息不刷屏
            for b in m.content:
                if isinstance(b, sdk.TextBlock) and b.text.strip():
                    await self.emit({"type": "assistant_text", "text": b.text})
                elif isinstance(b, sdk.ThinkingBlock):
                    await self.emit({"type": "thinking", "text": b.thinking})
                elif isinstance(b, sdk.ToolUseBlock):
                    self.running_tools[b.id] = (b.name, time.time())
                    await self.emit({"type": "tool_use", "id": b.id, "tool": b.name, "input": clip(b.input, 2000)})
            self.model_phase, self.model_tool = "waiting", ""
        elif isinstance(m, sdk.UserMessage):
            if m.parent_tool_use_id or not isinstance(m.content, list):
                return
            for b in m.content:
                if isinstance(b, sdk.ToolResultBlock):
                    self.running_tools.pop(b.tool_use_id, None)
                    await self.emit({"type": "tool_result", "id": b.tool_use_id,
                                     "text": clip(result_text(b.content)), "error": bool(b.is_error)})
        elif isinstance(m, sdk.ResultMessage):
            self.sdk_id = m.session_id or self.sdk_id
            self.seen_ids.add(self.sdk_id)
            # total_cost_usd 是 CLI 进程内的累计值（实测每回合递增），不能再累加
            self.cost = max(self.cost, m.total_cost_usd or 0.0)
            u = m.usage or {}
            self.tokens["input"] += u.get("input_tokens", 0) + u.get("cache_creation_input_tokens", 0)
            self.tokens["output"] += u.get("output_tokens", 0)
            self.tokens["cache_read"] += u.get("cache_read_input_tokens", 0)
            turn_cost = (m.total_cost_usd or 0.0) - getattr(self, "_last_total", 0.0)
            self._last_total = m.total_cost_usd or 0.0
            await self.emit({"type": "result", "error": m.is_error, "turns": m.num_turns,
                             "cost": round(max(turn_cost, 0.0), 6), "duration_ms": m.duration_ms,
                             "text": clip(m.result or "", 500) if m.is_error else ""})
            await self.end_turn()

    async def interrupt(self):
        for pid, info in list(pending_info.items()):
            if info["sid"] == self.sid and pid in pending:
                pending[pid].set_result((False, "用户停止"))
        if self.client and self.busy:
            try:
                await self.client.interrupt()
                # 正常情况下 Claude 会回一个 ResultMessage 结束回合；5 秒内没结束就强制收尾
                asyncio.create_task(self._force_end(5))
                return
            except Exception:
                pass
        if self.task and not self.task.done():
            self.task.cancel()
        else:
            await self.end_turn()

    async def _force_end(self, delay: float):
        await asyncio.sleep(delay)
        if self.busy:
            if self.task and not self.task.done():
                self.task.cancel()
            else:
                await self.end_turn()

    async def close_client(self):
        c, self.client = self.client, None
        r, self.reader = self.reader, None
        if r and r is not asyncio.current_task():
            r.cancel()
        if c:
            try:
                await c.disconnect()
            except Exception:
                pass


async def fake_turn(live: Live, text: str):
    """CR_FAKE=1 时的假回合：不花钱，走一遍流式文本 + 工具审批 + 结果，用来测 App。"""
    await live.emit({"type": "system", "text": "（假模式，未调用 API）"})
    # 卡顿提示的演示场景：消息里带 #retry / #stall 时模拟接口重试 / 长时间无输出
    if "#retry" in text:
        live.model_phase = "waiting"
        for n in (1, 2, 3):
            live.retry = {"attempt": n, "max_retries": 10, "delay_ms": 4000, "status": 529,
                          "error": "overloaded", "waited_ms": None, "ts": time.time()}
            await asyncio.sleep(4)
        live.progress()
    if "#stall" in text:
        live.model_phase = "thinking"
        await asyncio.sleep(float(os.environ.get("CR_STALL_BAD") or 120) + 3)
        live.progress()
    live.model_phase = "writing"
    for w in f"收到：{text}。我先看一下 GPU。".split():
        await broadcast({"type": "text_delta", "sid": live.sid, "text": w + " "})
        await asyncio.sleep(0.15)
    await live.emit({"type": "assistant_text", "text": f"收到：{text}。我先看一下 GPU。"})
    await live.emit({"type": "tool_use", "id": "fake1", "tool": "Bash", "input": '{"command": "nvidia-smi"}'})
    r = await live.can_use_tool("Bash", {"command": "nvidia-smi"}, None)
    if isinstance(r, sdk.PermissionResultAllow):
        await live.emit({"type": "tool_result", "id": "fake1", "text": "NVIDIA GeForce RTX 4070 Laptop GPU  1024MiB / 8188MiB", "error": False})
        await live.emit({"type": "assistant_text", "text": "显存占用 1.0 / 8.0 GB，可以开跑。"})
    else:
        await live.emit({"type": "tool_result", "id": "fake1", "text": "用户拒绝", "error": True})
        await live.emit({"type": "assistant_text", "text": "好的，不运行这条命令。"})
    live.cost += 0.0
    await live.emit({"type": "result", "error": False, "turns": 2, "cost": 0.0, "duration_ms": 1200, "text": ""})


HISTORY_LIMIT = 400  # 打开很长的历史会话时只取最后这么多条消息，避免一次推几 MB 到 iPad


def _is_noise(text: str) -> bool:
    """跳过 CLI 注入的系统提醒、命令回显等，不当成用户发言显示。"""
    t = text.lstrip()
    return t.startswith(("<system-reminder>", "<command-", "<local-command", "Caveat:", "<user-prompt-submit-hook>"))


def history_events(sdk_id: str, sid: str) -> list[dict]:
    """从磁盘上的 SDK 会话记录重建事件。不限目录：本机任何 Claude Code 会话都能读（含终端/桌面版里开的）。"""
    out = []
    try:
        msgs = sdk.get_session_messages(sdk_id)
    except Exception as e:
        return [{"sid": sid, "type": "error", "text": f"读取历史失败：{e}"}]
    if len(msgs) > HISTORY_LIMIT:
        out.append({"sid": sid, "type": "notice",
                    "text": f"这个会话共 {len(msgs)} 条消息，只显示最后 {HISTORY_LIMIT} 条"})
        msgs = msgs[-HISTORY_LIMIT:]
    for m in msgs:
        if m.parent_tool_use_id:
            continue
        body = m.message or {}
        content = body.get("content")
        if m.type == "user":
            if isinstance(content, str):
                if not _is_noise(content):
                    out.append({"sid": sid, "type": "user", "text": content})
            elif isinstance(content, list):
                for b in content:
                    if b.get("type") == "text" and not _is_noise(b.get("text", "")):
                        out.append({"sid": sid, "type": "user", "text": b.get("text", "")})
                    elif b.get("type") == "tool_result":
                        out.append({"sid": sid, "type": "tool_result", "id": b.get("tool_use_id"),
                                    "text": clip(result_text(b.get("content"))), "error": bool(b.get("is_error"))})
        elif m.type == "assistant" and isinstance(content, list):
            for b in content:
                if b.get("type") == "text" and b.get("text", "").strip():
                    out.append({"sid": sid, "type": "assistant_text", "text": b["text"]})
                elif b.get("type") == "thinking" and b.get("thinking", "").strip():
                    out.append({"sid": sid, "type": "thinking", "text": b["thinking"]})
                elif b.get("type") == "tool_use":
                    out.append({"sid": sid, "type": "tool_use", "id": b.get("id"), "tool": b.get("name"),
                                "input": clip(b.get("input"), 2000)})
    return out


disk_meta: dict[str, dict] = {}  # session_id → {cwd, title}，续聊时用


def session_list(limit: int = 200):
    """本机所有 Claude Code 会话（不限目录），加上内存里正在跑的，按最近活动排序。"""
    rows = {v.sdk_id or v.sid: v.summary() for v in lives.values()}
    seen = set().union(*(v.seen_ids for v in lives.values())) if lives else set()
    if not FAKE:
        try:
            for s in sdk.list_sessions(limit=limit):
                title = s.custom_title or s.summary or (s.first_prompt or "")[:60] or "会话"
                disk_meta[s.session_id] = {"cwd": s.cwd, "title": title}
                if s.session_id in rows or s.session_id in seen:
                    continue
                rows[s.session_id] = {"sid": s.session_id, "sdk_id": s.session_id, "live": False, "busy": False,
                                      "title": title, "cwd": s.cwd, "cost": None, "tokens": None,
                                      "last_modified": s.last_modified, "size": s.file_size}
        except Exception as e:
            print("list_sessions 失败:", e)
    return sorted(rows.values(), key=lambda r: r.get("last_modified") or 0, reverse=True)


def get_live(sid: str) -> Live:
    if sid in lives:
        return lives[sid]
    for v in lives.values():
        if v.sdk_id == sid or sid in v.seen_ids:
            return v
    meta = disk_meta.get(sid, {})
    v = Live(sid, resume=None if FAKE else sid, title=meta.get("title", "恢复的会话"), cwd=meta.get("cwd"))
    lives[sid] = v
    return v


def settings_env() -> dict:
    """读 ~/.claude/settings.json 的 env（中转站 BASE_URL/AUTH_TOKEN、模型名等），显式传给 SDK 子进程。
    实测只靠 setting_sources 时子进程报 Not logged in，所以这里直接注入。环境变量优先于文件。"""
    try:
        env = json.loads((Path.home() / ".claude" / "settings.json").read_text(encoding="utf-8")).get("env") or {}
    except Exception:
        env = {}
    env = {k: str(v) for k, v in env.items()}
    env.update({k: v for k, v in os.environ.items() if k.startswith(("ANTHROPIC_", "CLAUDE_CODE_", "API_TIMEOUT"))})
    return env


def has_credentials() -> bool:
    """环境变量或 ~/.claude/settings.json 的 env 里有 API key / 中转站 token 之一即可。
    SDK 启动的 claude 会读取 settings.json（setting_sources 含 user），所以中转配置写在那里就生效。"""
    keys = ("ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN")
    if any(os.environ.get(k) for k in keys):
        return True
    try:
        env = json.loads((Path.home() / ".claude" / "settings.json").read_text(encoding="utf-8")).get("env") or {}
        return any(env.get(k) for k in keys)
    except Exception:
        return False


@app.get("/health")
def health():
    return {"ok": True}


MAX_UPLOAD = 50 * 1024 * 1024  # 50 MB
_SAFE_NAME = re.compile(r"[^\w.\-一-鿿 ]+")


def _safe_filename(name: str) -> str:
    """只保留文件名本身，去掉路径和奇怪字符，防止 ../ 之类写到工作目录外面。"""
    base = Path(name.replace("\\", "/")).name.strip() or "file"
    base = _SAFE_NAME.sub("_", base)[:120].lstrip(".") or "file"
    return base


@app.post("/upload")
async def upload(request: Request):
    """App 上传文件：原始字节放在请求体里，文件名放在 X-Filename（URL 编码）。
    存到会话工作目录的 uploads/ 下，返回相对路径，发消息时附给 Claude。"""
    if not TOKEN or not secrets.compare_digest(request.headers.get("x-token", ""), TOKEN):
        raise HTTPException(status_code=401, detail="令牌不对")
    sid = request.query_params.get("sid", "")
    live = get_live(sid) if sid else None
    base = Path(live.cwd if live else WORKDIR)
    name = _safe_filename(unquote(request.headers.get("x-filename", "file")))
    data = bytearray()
    async for chunk in request.stream():
        data.extend(chunk)
        if len(data) > MAX_UPLOAD:
            raise HTTPException(status_code=413, detail="文件超过 50 MB")
    folder = base / "uploads"
    folder.mkdir(parents=True, exist_ok=True)
    stem, suffix = Path(name).stem, Path(name).suffix
    target = folder / name
    n = 1
    while target.exists():
        target = folder / f"{stem}-{n}{suffix}"
        n += 1
    target.write_bytes(bytes(data))
    rel = target.relative_to(base).as_posix()
    return {"path": rel, "name": target.name, "size": len(data)}


@app.websocket("/ws")
async def ws_endpoint(ws: WebSocket):
    if not TOKEN or not secrets.compare_digest(ws.query_params.get("token", ""), TOKEN):
        await ws.close(code=4401)
        return
    await ws.accept()
    clients.add(ws)
    sessions = await asyncio.to_thread(session_list)
    await ws.send_text(json.dumps({"type": "hello", "workdir": str(WORKDIR), "sessions": sessions,
                                   "pending": list(pending_info.values()),
                                   "modes": [{"id": k, "label": v[0], "desc": v[1]} for k, v in MODES.items()],
                                   "efforts": EFFORTS, "default_effort": DEFAULT_EFFORT,
                                   "models": list(MODELS.keys()),
                                   "default_mode": DEFAULT_MODE, "default_model": DEFAULT_MODEL},
                                  ensure_ascii=False, default=str))
    try:
        while True:
            msg = json.loads(await ws.receive_text())
            t = msg.get("type")
            if t == "new_session":
                sid = uuid.uuid4().hex[:12]
                lives[sid] = Live(sid, mode=msg.get("mode"), model=msg.get("model"), effort=msg.get("effort"))
                await broadcast({"type": "session_update", **lives[sid].summary()})
                await ws.send_text(json.dumps({"type": "session_created", "sid": sid}))
            elif t == "list_sessions":
                rows = await asyncio.to_thread(session_list)
                await ws.send_text(json.dumps({"type": "sessions", "sessions": rows}, ensure_ascii=False, default=str))
            elif t == "open":
                sid = msg["sid"]
                live = next((v for v in lives.values() if v.sid == sid or sid in v.seen_ids), None)
                if live and live.events:
                    evs = live.events
                elif not FAKE:
                    evs = await asyncio.to_thread(history_events, sid, sid)
                else:
                    evs = []
                await ws.send_text(json.dumps({"type": "history", "sid": sid, "events": evs},
                                              ensure_ascii=False, default=str))
            elif t == "set_options":
                await get_live(msg["sid"]).set_options(msg.get("mode"), msg.get("model"), msg.get("effort"))
            elif t == "send":
                text = msg.get("text", "")
                files = [f for f in (msg.get("files") or []) if isinstance(f, str) and f.startswith("uploads/")]
                if files:
                    listing = "\n".join(f"- {f}" for f in files)
                    text = (text + "\n\n" if text.strip() else "") + \
                        f"[我上传了以下文件，在当前工作目录下，请用 Read 工具查看]\n{listing}"
                await get_live(msg["sid"]).send(text)
            elif t == "permission":
                fut = pending.get(msg["id"])
                if fut and not fut.done():
                    fut.set_result((bool(msg.get("allow")), msg.get("note", "")))
            elif t == "interrupt":
                if msg["sid"] in lives:
                    await lives[msg["sid"]].interrupt()
            elif t == "ping":
                await ws.send_text('{"type":"pong"}')
    except WebSocketDisconnect:
        pass
    finally:
        clients.discard(ws)


if __name__ == "__main__":
    import uvicorn
    if not TOKEN:
        raise SystemExit("请先设置环境变量 CR_TOKEN（App 连接用的访问令牌）")
    if not FAKE and not has_credentials():
        raise SystemExit("没找到 API 凭据：设置 ANTHROPIC_API_KEY，或在 ~/.claude/settings.json 的 env 里配置"
                         " ANTHROPIC_BASE_URL + ANTHROPIC_AUTH_TOKEN（中转站），或用 CR_FAKE=1 假模式测试")
    uvicorn.run(app, host=os.environ.get("CR_HOST", "0.0.0.0"), port=int(os.environ.get("CR_PORT", "8765")))
