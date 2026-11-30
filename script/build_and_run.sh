#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
bundle="$PWD/dist/ZaKray.app"
executable="$bundle/Contents/MacOS/ZaKray"
mode="${1:-run}"

swift build --product ZaKray
mkdir -p "$bundle/Contents/MacOS"
if [[ -f "$executable" ]] && [[ "$mode" != "--build" ]]; then
    pkill -f -x "$executable" || true
fi
install -m 755 "$(swift build --show-bin-path)/ZaKray" "$executable"
cp script/Info.plist "$bundle/Contents/Info.plist"
codesign --force --sign - --identifier local.secondscreen.prototype "$bundle"
case "$mode" in
    --build) ;;
    run) open "$bundle" ;;
    --verify)
        open "$bundle"
        sleep 2
        pgrep -x ZaKray
        ;;
    --debug) lldb -- "$executable" ;;
    --logs|--telemetry)
        open "$bundle"
        /usr/bin/log stream --info --style compact --predicate 'process == "ZaKray"'
        ;;
    *) echo "Usage: $0 [--build|--verify|--debug|--logs|--telemetry]" >&2; exit 2 ;;
esac
