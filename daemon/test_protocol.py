"""协议冒烟测试（假模式，不花钱）：鉴权、模式/模型列表、default 模式审批允许/拒绝、
auto 模式安全命令免审批、切换模式、重连回放。用法：CR_FAKE=1 CR_TOKEN=t123 python server.py 后运行本文件。"""
import asyncio, json, os, sys, websockets
PORT = os.environ.get("CR_PORT", "8765")
URL = f"ws://127.0.0.1:{PORT}/ws?token="
async def recv_until(ws, pred, n=300):
    seen = []
    for _ in range(n):
        m = json.loads(await asyncio.wait_for(ws.recv(), 10)); seen.append(m["type"])
        if pred(m): return m, seen
    raise RuntimeError(seen)
async def turn(ws, sid, allow=None):
    await ws.send(json.dumps({"type": "send", "sid": sid, "text": "测试一下"}))
    m, seen = await recv_until(ws, lambda m: m["type"] in ("permission_request", "turn_end"))
    asked = m["type"] == "permission_request"
    if asked:
        await ws.send(json.dumps({"type": "permission", "id": m["id"], "allow": allow}))
        _, more = await recv_until(ws, lambda m: m["type"] == "turn_end"); seen += more
    assert "text_delta" in seen and "tool_result" in seen and "result" in seen, seen
    return asked
async def activity_check(ws, sid):
    """#retry 场景：应收到 level=warn 的 api_retry 提示，回合结束后收到 phase=idle 清除。"""
    await ws.send(json.dumps({"type": "send", "sid": sid, "text": "#retry 测试"}))
    a, _ = await recv_until(ws, lambda m: m["type"] == "activity" and m.get("phase") == "retry", 60)
    assert a["level"] in ("warn", "bad") and "529" in a["detail"] and "重试" in a["label"], a
    await recv_until(ws, lambda m: m["type"] == "activity" and m.get("phase") == "idle", 600)
async def main():
    try:
        async with websockets.connect(URL + "wrong") as ws: await ws.recv()
        print("FAIL 错误令牌未被拒绝"); sys.exit(1)
    except websockets.ConnectionClosed as e: print("PASS 错误令牌被拒 close", e.rcvd.code)
    except websockets.exceptions.InvalidStatus as e: print("PASS 错误令牌被拒 HTTP", e.response.status_code)
    async with websockets.connect(URL + "t123") as ws:
        h, _ = await recv_until(ws, lambda m: m["type"] == "hello")
        assert h["default_mode"] == "auto" and "auto" in [x["id"] for x in h["modes"]], h
        assert {"opus", "sonnet", "haiku"} <= set(h["models"]), h["models"]
        print("PASS hello 默认模式", h["default_mode"], "模型", h["models"])
        await ws.send(json.dumps({"type": "new_session", "mode": "default", "model": "haiku"}))
        c, _ = await recv_until(ws, lambda m: m["type"] == "session_created"); sid = c["sid"]
        for allow in (True, False):
            assert await turn(ws, sid, allow), "default 模式应当询问"
            print(f"PASS default 模式询问并 allow={allow}")
        await ws.send(json.dumps({"type": "set_options", "sid": sid, "mode": "auto", "model": "opus"}))
        u, _ = await recv_until(ws, lambda m: m["type"] == "session_update" and m.get("mode") == "auto")
        assert u["model"] == "opus", u
        print("PASS 切换到 auto / opus")
        assert not await turn(ws, sid), "auto 模式下 nvidia-smi 不应询问"
        print("PASS auto 模式安全命令免审批")
        await activity_check(ws, sid)
        print("PASS 卡顿提示：接口重试被识别，回合结束后清除")
        await ws.send(json.dumps({"type": "new_session"}))
        c2, _ = await recv_until(ws, lambda m: m["type"] == "session_update" and m["sid"] != sid)
        assert c2["mode"] == "auto", c2
        print("PASS 新会话默认 auto")
    async with websockets.connect(URL + "t123") as ws:
        await recv_until(ws, lambda m: m["type"] == "hello")
        await ws.send(json.dumps({"type": "open", "sid": sid}))
        h, _ = await recv_until(ws, lambda m: m["type"] == "history")
        kinds = [e["type"] for e in h["events"]]
        assert kinds.count("user") == 4 and "tool_result" in kinds, kinds
        print("PASS 重连后回放", len(kinds), "条事件")
asyncio.run(main())
