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
import os
import platform
import secrets
import shutil
import subprocess
import time
import uuid
from contextlib import asynccontextmanager
from pathlib import Path

import psutil
from fastapi import FastAPI, WebSocket, WebSocketDisconnect

import claude_agent_sdk as sdk

TOKEN = os.environ.get("CR_TOKEN", "")
WORKDIR = Path(os.environ.get("CR_WORKDIR", str(Path.home() / "claude-work"))).expanduser()
FAKE = os.environ.get("CR_FAKE") == "1"
SHUTDOWN_ON_UNPLUG = os.environ.get("CR_SHUTDOWN_ON_UNPLUG") == "1"
# 只读工具自动放行；其余（Bash、Write、Edit 等）都要在 App 上批准
AUTO_ALLOW = {"Read", "Glob", "Grep", "LS", "TodoWrite"}
MAX_TEXT = 4000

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

    def __init__(self, sid: str, resume: str | None = None, title: str = "新会话"):
        self.sid = sid
        self.sdk_id = resume
        self.seen_ids: set[str] = {resume} if resume else set()
        self.title = title
        self.events: list[dict] = []
        self.busy = False
        self.client: sdk.ClaudeSDKClient | None = None
        self.task: asyncio.Task | None = None
        self.cost = 0.0
        self.tokens = {"input": 0, "output": 0, "cache_read": 0}

    async def emit(self, ev: dict):
        ev = {"sid": self.sid, "ts": time.time(), **ev}
        self.events.append(ev)
        del self.events[:-2000]
        await broadcast(ev)

    def summary(self):
        return {"sid": self.sid, "sdk_id": self.sdk_id, "title": self.title, "busy": self.busy,
                "cost": round(self.cost, 4), "tokens": self.tokens, "live": True}

    async def can_use_tool(self, tool, tool_input, ctx):
        if tool in AUTO_ALLOW:
            return sdk.PermissionResultAllow()
        pid = uuid.uuid4().hex[:12]
        fut = asyncio.get_running_loop().create_future()
        pending[pid] = fut
        info = {"type": "permission_request", "sid": self.sid, "id": pid, "tool": tool,
                "input": clip(tool_input, 2000), "title": getattr(ctx, "title", None)}
        pending_info[pid] = info
        await broadcast(info)
        try:
            ok, note = await fut
        finally:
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
            cwd=str(WORKDIR), resume=self.sdk_id, include_partial_messages=True,
            can_use_tool=self.can_use_tool, permission_mode="default",
            system_prompt={"type": "preset", "preset": "claude_code"},
            # 不加载 user/project 设置：否则 permissions.defaultMode=auto 等会绕过 App 审批（实测）。
            # 中转凭据和模型名由 settings_env() 显式注入。
            setting_sources=[], env=settings_env(),
            model=os.environ.get("CR_MODEL") or None)
        self.client = sdk.ClaudeSDKClient(options=opts)
        await self.client.connect()

    async def send(self, text: str):
        if self.busy:
            await self.emit({"type": "notice", "text": "上一条还在执行，先等它结束或点停止"})
            return
        if self.title == "新会话":
            self.title = text.strip().splitlines()[0][:40] or "新会话"
        self.busy = True
        await self.emit({"type": "user", "text": text})
        await broadcast({"type": "session_update", **self.summary()})
        self.task = asyncio.create_task(self._run(text))

    async def _run(self, text: str):
        try:
            if FAKE:
                await fake_turn(self, text)
            else:
                await self.ensure_client()
                await self.client.query(text)
                async for m in self.client.receive_response():
                    await self.handle(m)
        except asyncio.CancelledError:
            await self.emit({"type": "notice", "text": "已停止"})
        except Exception as e:
            await self.emit({"type": "error", "text": f"{type(e).__name__}: {e}"})
            await self.close_client()
        finally:
            self.busy = False
            await self.emit({"type": "turn_end"})
            await broadcast({"type": "session_update", **self.summary()})

    async def handle(self, m):
        if isinstance(m, sdk.StreamEvent):
            ev = m.event or {}
            if ev.get("type") == "content_block_delta":
                d = ev.get("delta", {})
                if d.get("type") == "text_delta":
                    await broadcast({"type": "text_delta", "sid": self.sid, "text": d.get("text", "")})
        elif isinstance(m, sdk.SystemMessage):
            if m.subtype == "init":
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
                    await self.emit({"type": "thinking", "text": clip(b.thinking, 1500)})
                elif isinstance(b, sdk.ToolUseBlock):
                    await self.emit({"type": "tool_use", "id": b.id, "tool": b.name, "input": clip(b.input, 2000)})
        elif isinstance(m, sdk.UserMessage):
            if m.parent_tool_use_id or not isinstance(m.content, list):
                return
            for b in m.content:
                if isinstance(b, sdk.ToolResultBlock):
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

    async def interrupt(self):
        for pid, info in list(pending_info.items()):
            if info["sid"] == self.sid and pid in pending:
                pending[pid].set_result((False, "用户停止"))
        if self.client and self.busy:
            try:
                await self.client.interrupt()
                return
            except Exception:
                pass
        if self.task and not self.task.done():
            self.task.cancel()

    async def close_client(self):
        if self.client:
            try:
                await self.client.disconnect()
            except Exception:
                pass
            self.client = None


async def fake_turn(live: Live, text: str):
    """CR_FAKE=1 时的假回合：不花钱，走一遍流式文本 + 工具审批 + 结果，用来测 App。"""
    await live.emit({"type": "system", "text": "（假模式，未调用 API）"})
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


def history_events(sdk_id: str, sid: str) -> list[dict]:
    """从磁盘上的 SDK 会话记录重建事件（daemon 重启/断电后回看历史用）。"""
    out = []
    try:
        msgs = sdk.get_session_messages(sdk_id, directory=str(WORKDIR))
    except Exception as e:
        return [{"sid": sid, "type": "error", "text": f"读取历史失败：{e}"}]
    for m in msgs:
        if m.parent_tool_use_id:
            continue
        body = m.message or {}
        content = body.get("content")
        if m.type == "user":
            if isinstance(content, str):
                out.append({"sid": sid, "type": "user", "text": content})
            elif isinstance(content, list):
                for b in content:
                    if b.get("type") == "text":
                        out.append({"sid": sid, "type": "user", "text": b.get("text", "")})
                    elif b.get("type") == "tool_result":
                        out.append({"sid": sid, "type": "tool_result", "id": b.get("tool_use_id"),
                                    "text": clip(result_text(b.get("content"))), "error": bool(b.get("is_error"))})
        elif m.type == "assistant" and isinstance(content, list):
            for b in content:
                if b.get("type") == "text" and b.get("text", "").strip():
                    out.append({"sid": sid, "type": "assistant_text", "text": b["text"]})
                elif b.get("type") == "tool_use":
                    out.append({"sid": sid, "type": "tool_use", "id": b.get("id"), "tool": b.get("name"),
                                "input": clip(b.get("input"), 2000)})
    return out


def session_list():
    rows = {v.sdk_id or v.sid: v.summary() for v in lives.values()}
    seen = set().union(*(v.seen_ids for v in lives.values())) if lives else set()
    if not FAKE:
        try:
            for s in sdk.list_sessions(directory=str(WORKDIR), limit=50):
                if s.session_id in rows or s.session_id in seen:
                    continue
                rows[s.session_id] = {"sid": s.session_id, "sdk_id": s.session_id, "live": False, "busy": False,
                                      "title": s.custom_title or s.summary or (s.first_prompt or "")[:40] or "会话",
                                      "cost": None, "tokens": None, "last_modified": s.last_modified}
        except Exception:
            pass
    return list(rows.values())


def get_live(sid: str) -> Live:
    if sid in lives:
        return lives[sid]
    for v in lives.values():
        if v.sdk_id == sid or sid in v.seen_ids:
            return v
    v = Live(sid, resume=None if FAKE else sid, title="恢复的会话")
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


@app.websocket("/ws")
async def ws_endpoint(ws: WebSocket):
    if not TOKEN or not secrets.compare_digest(ws.query_params.get("token", ""), TOKEN):
        await ws.close(code=4401)
        return
    await ws.accept()
    clients.add(ws)
    await ws.send_text(json.dumps({"type": "hello", "workdir": str(WORKDIR), "sessions": session_list(),
                                   "pending": list(pending_info.values())}, ensure_ascii=False, default=str))
    try:
        while True:
            msg = json.loads(await ws.receive_text())
            t = msg.get("type")
            if t == "new_session":
                sid = uuid.uuid4().hex[:12]
                lives[sid] = Live(sid)
                await broadcast({"type": "session_update", **lives[sid].summary()})
                await ws.send_text(json.dumps({"type": "session_created", "sid": sid}))
            elif t == "list_sessions":
                await ws.send_text(json.dumps({"type": "sessions", "sessions": session_list()}, default=str))
            elif t == "open":
                sid = msg["sid"]
                if sid in lives and lives[sid].events:
                    evs = lives[sid].events
                elif not FAKE:
                    evs = await asyncio.to_thread(history_events, sid, sid)
                else:
                    evs = []
                await ws.send_text(json.dumps({"type": "history", "sid": sid, "events": evs},
                                              ensure_ascii=False, default=str))
            elif t == "send":
                await get_live(msg["sid"]).send(msg["text"])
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
