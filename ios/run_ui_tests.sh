#!/bin/zsh
# 每次新功能后跑：起一个只读的测试 daemon + 全新模拟器，跑 UI 测试，结束清理。
# 不发消息给 Claude，不花 API 费用。用法：ios/run_ui_tests.sh
set -u
cd "$(dirname "$0")/.."
CR_TOKEN=uitest CR_HOST=127.0.0.1 CR_PORT=8801 CR_WORKDIR=$HOME/claude-work .venv/bin/python daemon/server.py > /tmp/cr-ui.log 2>&1 &
DPID=$!
RT=$(xcrun simctl list runtimes -j | python3 -c "import json,sys;print([r['identifier'] for r in json.load(sys.stdin)['runtimes'] if r['platform']=='iOS' and r['isAvailable']][-1])")
U=$(xcrun simctl create cr-uit-$$ "com.apple.CoreSimulator.SimDeviceType.iPad-Pro-11-inch-M5-16GB" "$RT")
sleep 3
cd ios
xcodebuild test -project ClaudeRemote.xcodeproj -scheme ClaudeRemote -destination "id=$U" \
  -derivedDataPath /tmp/cr-uit -resultBundlePath /tmp/cr-uit-result-$(date +%s) CODE_SIGNING_ALLOWED=NO 2>&1 \
  | grep -E "error:|TEST (SUCCEEDED|FAILED)|passed \(|failed \("
RC=${pipestatus[1]}
kill $DPID 2>/dev/null; xcrun simctl shutdown "$U" 2>/dev/null; xcrun simctl delete "$U"
exit $RC
