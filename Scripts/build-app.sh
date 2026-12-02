#!/usr/bin/env bash
# Builds SoftLive.app into ./build.
#   Scripts/build-app.sh          release build
#   Scripts/build-app.sh --run    build, then (re)launch the app
#
# macOS ties TCC grants (Automation, Screen Recording, Microphone, Accessibility) to the code signature. Ad-hoc signatures
# change cdhash on every build, so if SIGN_IDENTITY is unset we auto-select the local
# "SoftLive Local Sign" code-signing certificate when present (see `security find-identity -v -p codesigning`)
# and fall back to ad-hoc "-" otherwise.
set -euo pipefail

cd "$(dirname "$0")/.."
APP="build/SoftLive.app"

swift build -c release
BIN_DIR="$(swift build -c release --show-bin-path)"
BIN="$BIN_DIR/SoftLive"

# Compile the native icon stack so macOS does not wrap a legacy icon in another tile.
ICON_BUILD_DIR="$(mktemp -d "${TMPDIR:-/tmp/}SoftLiveIcon.XXXXXX")"
trap 'rm -rf "$ICON_BUILD_DIR"' EXIT
xcrun actool --output-format human-readable-text --platform macosx --target-device mac \
    --minimum-deployment-target 26.0 --app-icon AppIcon \
    --output-partial-info-plist "$ICON_BUILD_DIR/partial.plist" \
    --compile "$ICON_BUILD_DIR" Resources/Branding/AppIcon.icon

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/SoftLive"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp "$ICON_BUILD_DIR/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cp "$ICON_BUILD_DIR/Assets.car" "$APP/Contents/Resources/Assets.car"
cp Sources/SoftLive/UI/Branding/Resources/SyncTemplate.png "$APP/Contents/Resources/SyncTemplate.png"
cp -R Resources/zh-Hans.lproj Resources/en.lproj "$APP/Contents/Resources/"
if [[ -d "$BIN_DIR/KeyboardShortcuts_KeyboardShortcuts.bundle" ]]; then
    cp -R "$BIN_DIR/KeyboardShortcuts_KeyboardShortcuts.bundle" "$APP/Contents/Resources/"
fi
DEFAULT_LOCAL_SIGN_IDENTITY="SoftLive Local Sign"
if [[ -z "${SIGN_IDENTITY:-}" ]]; then
    if security find-identity -v -p codesigning 2>/dev/null | grep -F "\"$DEFAULT_LOCAL_SIGN_IDENTITY\"" >/dev/null; then
        SIGN_IDENTITY="$DEFAULT_LOCAL_SIGN_IDENTITY"
    else
        SIGN_IDENTITY="-"
    fi
fi

codesign --force --sign "$SIGN_IDENTITY" "$APP"
echo "Built $APP (signed with: $SIGN_IDENTITY)"

if [[ "${1:-}" == "--run" ]]; then
    pkill -x SoftLive || true
    for _ in {1..30}; do
        pgrep -x SoftLive >/dev/null 2>&1 || break
        sleep 0.1
    done
    if pgrep -x SoftLive >/dev/null 2>&1; then
        pkill -9 -x SoftLive || true
        sleep 0.1
    fi
    open "$APP"
fi
