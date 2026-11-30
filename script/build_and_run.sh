#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mode="${1:-run}"
configuration=debug
bundle="$PWD/dist/ZaKray.app"
if [[ "$mode" == "--release" ]]; then
    configuration=release
    bundle="$PWD/dist/release/ZaKray.app"
fi
executable="$bundle/Contents/MacOS/ZaKray"

swift build -c "$configuration" --product ZaKray
mkdir -p "$bundle/Contents/MacOS"
if [[ -f "$executable" && "$mode" != "--build" && "$mode" != "--release" ]]; then
    pkill -f -x "$executable" || true
fi
install -m 755 "$(swift build -c "$configuration" --show-bin-path)/ZaKray" "$executable"
cp script/Info.plist "$bundle/Contents/Info.plist"
if [[ "$configuration" == debug ]]; then
    plutil -replace CFBundleIdentifier -string io.github.megabars.ZaKray.dev "$bundle/Contents/Info.plist"
    plutil -insert CFBundleDisplayName -string "ZaKray Dev" "$bundle/Contents/Info.plist"
fi
codesign --force --sign - "$bundle"
case "$mode" in
    --build|--release) ;;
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
    *) echo "Usage: $0 [--build|--release|--verify|--debug|--logs|--telemetry]" >&2; exit 2 ;;
esac
