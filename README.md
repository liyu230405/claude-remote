# Claude Remote

Claude 在游戏本上运行（走你的 API 中转站），iPad App 实时看输出、发自然语言指令、批准命令。

```
iPad App ──WebSocket(Tailscale)──▶ 游戏本 daemon（Claude Agent SDK，工具在本机执行）
```

## 1. 游戏本（Windows）

1. 装 Python 3.11+、Node.js、Claude Code（`npm i -g @anthropic-ai/claude-code`），装 Tailscale 并登录。
2. 把本目录的 `daemon/` 拷到游戏本，例如 `D:\claude-remote\daemon`。
3. 在 PowerShell 里：

```
cd D:\claude-remote
python -m venv .venv
.venv\Scripts\pip install claude-agent-sdk==0.2.190 fastapi "uvicorn[standard]" psutil
```

4. API 凭据（中转站）：把 Mac 上 `~/.claude/settings.json` 里的 `env` 段（`ANTHROPIC_BASE_URL`、
   `ANTHROPIC_AUTH_TOKEN`、各 `ANTHROPIC_DEFAULT_*_MODEL` 等）原样复制到游戏本的
   `C:\Users\<你>\.claude\settings.json`。daemon 会读取它并注入给 Claude；不必另设 `ANTHROPIC_API_KEY`。
   注意：daemon 不加载该文件里的 `permissions`（否则 `defaultMode: auto` 会绕过 App 审批）。
5. 设环境变量（只设一次，`setx` 后重开 PowerShell）：

```
setx CR_TOKEN "自己编一串长随机字符"
setx CR_WORKDIR "D:\work"
setx CR_SHUTDOWN_ON_UNPLUG "1"
```

6. 先用假模式试（不花钱）：`$env:CR_FAKE="1"; .venv\Scripts\python daemon\server.py`
7. 正式运行：`.venv\Scripts\python daemon\server.py`
8. 开机自启：任务计划程序 → 创建任务 → 触发器"登录时" → 操作运行
   `D:\claude-remote\.venv\Scripts\pythonw.exe`，参数 `daemon\server.py`，起始于 `D:\claude-remote`。
   再在"设置 → 帐户 → 登录选项"里让 Windows 自动登录，或改用"无论用户是否登录都运行"。

Windows 防火墙首次运行会弹窗，只勾"专用网络"。

## 2. iPad（免费 Apple ID）

1. iPad 装 Tailscale 并登录同一账号。
2. Mac 上：`cd ios && xcodegen generate && open ClaudeRemote.xcodeproj`
3. Xcode → Signing & Capabilities → Team 选你的 Apple ID（Personal Team）；Bundle ID 若冲突改成别的。
4. iPad 用线连 Mac，iPad 上 设置 → 隐私与安全性 → 开发者模式 打开。选 iPad 为目标，⌘R。
5. iPad 上 设置 → 通用 → VPN 与设备管理 → 信任你的开发者证书。
6. 打开 App → 齿轮：地址填游戏本的 Tailscale IP + `:8765`，令牌填 `CR_TOKEN`。

免费签名 7 天过期，到期后连 Mac 重新 ⌘R 一次即可，App 内设置会保留。

## 行为

- 只读工具（Read/Glob/Grep）自动放行；Bash、写文件等每次弹窗批准。
- 会话保存在游戏本磁盘上，断电重启后在列表里点开即可续聊（Agent SDK resume）。
- 拔电 60 秒（`CR_SHUTDOWN_ON_UNPLUG=1`）：中断所有会话并关机。
- 每个回合显示 API 费用（来自 SDK 返回的 `total_cost_usd`）；看 App 本身不消耗 API。
- 长时间没有输出时，对话底部有一行状态提示，区分"在干活"和"出问题了"：
  - 正常（转圈）：正在思考 / 正在输出回答 / 正在执行某个工具（带已运行时间）/ 等待你批准。
  - 橙色：超过一段时间没有任何新内容（effort 为 high 及以下约 45 秒，xhigh/max 约 90 秒）。
  - 红色：更久还是没动静（约 2 分钟 / 4 分钟），或中转站接口报错正在重试（显示错误码和重试倒计时），或本机 Claude 进程已退出。
  - 判定在 daemon 里（`CR_STALL_WARN` / `CR_STALL_BAD` 秒可覆盖阈值），App 每秒本地刷新计时。

## 依赖

`pip install -r requirements.txt`（版本与开发时一致：claude-agent-sdk 0.2.190）。
另外需要本机装好 Claude Code 命令行（`npm i -g @anthropic-ai/claude-code`）。

## 测试

- `daemon/test_protocol.py`：鉴权、流式、审批允许/拒绝、卡顿提示、重连回放。假模式下运行：
  `CR_FAKE=1 CR_TOKEN=t123 python daemon/server.py`，另开窗口 `CR_TOKEN=t123 python daemon/test_protocol.py`。
- `daemon/test_activity.py`：活动状态分类，不需要启动服务。
- `ios/run_ui_tests.sh`：全新模拟器 + 本机只读测试 daemon，真的点开历史会话、切模式/模型/effort。不发消息，不花钱。

## 安全

daemon 没有用户体系，持有 `CR_TOKEN` 就能在那台机器上批准命令、读写 `CR_WORKDIR`。
令牌当密码对待；只通过 Tailscale 或局域网访问，不要把 8765 端口暴露到公网。
API 凭据留在本机的 `~/.claude/settings.json`，不要写进本仓库。

## 许可

MIT，见 `LICENSE`。Claude Code、Claude Agent SDK 遵循 Anthropic 的条款。
