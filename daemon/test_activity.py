"""卡顿提示判定逻辑的单元测试（纯函数，不需要 daemon / 网络）。用法：python daemon/test_activity.py"""
import os, sys
os.environ.setdefault("CR_TOKEN", "x")
sys.path.insert(0, os.path.dirname(__file__))
from server import classify_activity as c


def lv(*a, **k):
    return c(*a, **k)["level"]


# 思考：刚开始正常；high 超 45s 提醒、超 120s 判卡住
assert lv("thinking", 5, "high") == "ok"
assert lv("thinking", 50, "high") == "warn"
assert lv("thinking", 130, "high") == "bad"
# max / xhigh 深度思考阈值放宽
assert lv("thinking", 50, "max") == "ok"
assert lv("thinking", 100, "max") == "warn"
assert lv("thinking", 250, "max") == "bad"
# 等待审批、跑工具：不管多久都不算卡住（工具有自己的运行计时）
assert lv("approval", 9999, "high", tool="Bash") == "ok"
assert lv("tool", 9999, "high", tool="Bash", tool_elapsed=300) == "ok"
assert "不是模型卡住" in c("tool", 0, "high", tool="Bash", tool_elapsed=300)["detail"]
# 接口重试：直接点明是接口问题，带错误码和倒计时
r = c("retry", 0, "high", retry={"attempt": 2, "max_retries": 10, "delay_ms": 8000, "status": 529,
                                  "error": "overloaded", "ts": 100.0}, now=101.0)
assert r["level"] == "warn" and "529" in r["detail"] and "7 秒后重试" in r["detail"], r
assert c("retry", 0, "high", retry={"attempt": 5, "max_retries": 10, "delay_ms": 1, "ts": 0}, now=9)["level"] == "bad"
# 进程退出
assert lv("dead", 0, "high") == "bad"
print("PASS classify_activity")
