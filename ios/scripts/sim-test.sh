#!/bin/bash
# アプリのテスト（WorktreeKanbanTests）を、シミュレーターのアプリに差し込んで動かす。
# CoreSimulator が Xcode より古いマシンでは xcodebuild test がシミュレーターを使えないので、その代わりに使う。
#   使い方: scripts/sim-test.sh <シミュレーターの UDID>
#   先に: xcodebuild build-for-testing ... -derivedDataPath build/dd （README を見てください）
set -u
udid="${1:?シミュレーターの UDID を渡してください（simctl list devices）}"
here="$(cd "$(dirname "$0")/.." && pwd)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-$(xcode-select -p)}"
simctl=/Library/Developer/PrivateFrameworks/CoreSimulator.framework/Versions/A/Resources/bin/simctl
[ -x "$simctl" ] || simctl="xcrun simctl"
plat="$DEVELOPER_DIR/Platforms/iPhoneSimulator.platform/Developer"
app="$here/build/dd/Build/Products/Debug-iphonesimulator/Worktree Kanban.app"
bundle_id=dev.agentkanban.ios

if [ ! -d "$app/PlugIns/WorktreeKanbanTests.xctest" ]; then
  echo "error: アプリにテストが入っていません。先に xcodebuild build-for-testing を流してください" >&2
  exit 1
fi
$simctl boot "$udid" >/dev/null 2>&1
$simctl terminate "$udid" "$bundle_id" >/dev/null 2>&1
$simctl install "$udid" "$app" || exit 1
container="$($simctl get_app_container "$udid" "$bundle_id")"
export SIMCTL_CHILD_DYLD_INSERT_LIBRARIES="$plat/usr/lib/libXCTestBundleInject.dylib"
export SIMCTL_CHILD_DYLD_FRAMEWORK_PATH="$plat/Library/Frameworks:$plat/Library/PrivateFrameworks"
export SIMCTL_CHILD_DYLD_LIBRARY_PATH="$plat/usr/lib"
export SIMCTL_CHILD_XCTestBundlePath="$container/PlugIns/WorktreeKanbanTests.xctest"
export SIMCTL_CHILD_XCInjectBundle="$container/PlugIns/WorktreeKanbanTests.xctest"
export SIMCTL_CHILD_XCInjectBundleInto="$container/Worktree Kanban"
log="$(mktemp)"
$simctl launch --console-pty --terminate-running-process "$udid" "$bundle_id" 2>&1 | tee "$log" | grep -E "Test Case .*(failed|skipped)|error:|Executed"
grep -q "Test Suite 'All tests' passed" "$log"
