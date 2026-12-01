#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/EdgeProfileDock.app"
STUB="$APP/Contents/Resources/LauncherStub"

echo "==> 检查应用产物"
/usr/bin/plutil -lint "$APP/Contents/Info.plist"
/usr/bin/codesign --verify --strict "$APP"
SIGNING_REQUIREMENT="$(/usr/bin/codesign -d -r- "$APP" 2>&1)"
[[ "$SIGNING_REQUIREMENT" == *$'\ndesignated => identifier "com.local.EdgeProfileDock" and certificate leaf = H"'* ]]
test -x "$APP/Contents/MacOS/EdgeProfileDock"
test -x "$STUB"
test ! -e "$APP/Contents/Resources/LauncherAppKit.dylib"
test -s "$APP/Contents/Resources/AppIcon.icns"
cmp "$ROOT/build/LauncherStub" "$STUB"
/usr/bin/codesign --verify --strict "$STUB"
dependencies="$(/usr/bin/otool -L "$STUB")"
[[ "$dependencies" == *'/AppKit.framework/'* ]]

echo "==> 读取 Edge 资料"
python3 - <<'PY'
import json, os, sys
path = os.path.expanduser("~/Library/Application Support/Microsoft Edge/Local State")
if not os.path.exists(path):
    print("跳过：未找到 Edge 资料状态")
    sys.exit(0)
try:
    with open(path) as f:
        data = json.load(f)
except PermissionError:
    print("跳过：测试进程未获准读取 Edge 资料")
    sys.exit(0)
cache = data.get("profile", {}).get("info_cache", {})
assert cache, "未找到资料"
for key, meta in cache.items():
    name = meta.get("name") or key
    print(f"  - {key}: {name}")
print(f"已读取 {len(cache)} 个资料")
PY

for launcher in "$@"; do
    echo "==> 检查启动器 $launcher"
    info="$launcher/Contents/Info.plist"
    /usr/bin/plutil -lint "$info"
    test "$(/usr/libexec/PlistBuddy -c 'Print :EPDOwner' "$info")" = EdgeProfileDock
    test "$(/usr/libexec/PlistBuddy -c 'Print :EPDWrapperStyle' "$info")" = window-dock
    test "$(/usr/libexec/PlistBuddy -c 'Print :LSUIElement' "$info")" = true
    case "$(/usr/libexec/PlistBuddy -c 'Print :EPDIconSource' "$info")" in
        local-avatar|initial) ;;
        *) exit 1 ;;
    esac
    test -s "$launcher/Contents/Resources/AppIcon.icns"
    test -x "$launcher/Contents/MacOS/EdgeProfileLauncher"
    launcher_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$info")"
    if [[ "$launcher_version" == 8 ]]; then
        dependencies="$(/usr/bin/otool -L "$launcher/Contents/MacOS/EdgeProfileLauncher")"
        [[ "$dependencies" == *'/AppKit.framework/'* ]]
        test ! -e "$launcher/Contents/Frameworks/LauncherAppKit.dylib"
    fi
    /usr/bin/codesign --verify --deep --strict "$launcher"
done

echo "==> 冒烟检查通过"
