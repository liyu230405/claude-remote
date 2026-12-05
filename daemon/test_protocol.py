"""协议冒烟测试：连接、鉴权、新建会话、流式输出、审批允许/拒绝、断开重连回放。"""
import asyncio, json, sys, websockets
URL = "ws://127.0.0.1:8765/ws?token="
async def recv_until(ws, pred, n=200):
    seen = []
    for _ in range(n):
        m = json.loads(await asyncio.wait_for(ws.recv(), 10)); seen.append(m["type"])
        if pred(m): return m, seen
    raise RuntimeError(seen)
async def main():
    try:
        async with websockets.connect(URL + "wrong") as ws: await ws.recv()
        print("FAIL 错误令牌未被拒绝"); sys.exit(1)
    except websockets.ConnectionClosed as e: print("PASS 错误令牌被拒 close", e.rcvd.code)
    except websockets.exceptions.InvalidStatus as e: print("PASS 错误令牌被拒 HTTP", e.response.status_code)
    async with websockets.connect(URL + "t123") as ws:
        h, _ = await recv_until(ws, lambda m: m["type"] == "hello"); print("PASS hello", h["workdir"])
        await ws.send(json.dumps({"type": "new_session"}))
        c, _ = await recv_until(ws, lambda m: m["type"] == "session_created"); sid = c["sid"]
        for allow in (True, False):
            await ws.send(json.dumps({"type": "send", "sid": sid, "text": "测试一下"}))
            p, seen = await recv_until(ws, lambda m: m["type"] == "permission_request")
            assert "text_delta" in seen, seen
            await ws.send(json.dumps({"type": "permission", "id": p["id"], "allow": allow}))
            r, seen = await recv_until(ws, lambda m: m["type"] == "turn_end")
            assert "tool_result" in seen and "result" in seen, seen
            print(f"PASS 回合 allow={allow}:", p["tool"], "→ 完成")
    async with websockets.connect(URL + "t123") as ws:
        await recv_until(ws, lambda m: m["type"] == "hello")
        await ws.send(json.dumps({"type": "open", "sid": sid}))
        h, _ = await recv_until(ws, lambda m: m["type"] == "history")
        kinds = [e["type"] for e in h["events"]]
        assert kinds.count("user") == 2 and "tool_result" in kinds, kinds
        print("PASS 重连后回放", len(kinds), "条事件")
asyncio.run(main())
