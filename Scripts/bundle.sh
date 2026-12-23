#!/bin/bash
# Build Wingsuit.app, sign it with one steady identity (so macOS keeps its Accessibility, Screen
# Recording and microphone permissions across rebuilds) and install it to ~/Applications.
# Set SIGN_IDENTITY to your own; the default is the author's.
#
#   Scripts/bundle.sh            build + sign + install + (re)launch
#   Scripts/bundle.sh --no-run   build + sign + install only
set -euo pipefail
cd "$(dirname "$0")/.."

IDENTITY="${SIGN_IDENTITY:-Developer ID Application: Sameer Gupta (9B6HPGD2B9)}"
DEST="$HOME/Applications/Wingsuit.app"
APP="dist/Wingsuit.app"

swift build -c release --arch arm64 >/dev/null
BIN="$(swift build -c release --arch arm64 --show-bin-path)"
rm -rf dist && mkdir -p "$APP/Contents/MacOS"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp "$BIN/Wingsuit" "$BIN/wingsuit-mcp" "$APP/Contents/MacOS/"
codesign --force --options runtime --sign "$IDENTITY" "$APP/Contents/MacOS/wingsuit-mcp"
codesign --force --options runtime --entitlements Resources/Wingsuit.entitlements --sign "$IDENTITY" "$APP"
codesign --verify --strict "$APP"

pkill -f "$DEST/Contents/MacOS/Wingsuit" 2>/dev/null || true
for _ in {1..50}; do pgrep -f "$DEST/Contents/MacOS/Wingsuit" >/dev/null || break; sleep 0.1; done # open fails while the old one is still quitting
mkdir -p "$HOME/Applications" && rm -rf "$DEST" && cp -R "$APP" "$DEST"
mkdir -p "$HOME/.local/bin" && ln -sf "$DEST/Contents/MacOS/wingsuit-mcp" "$HOME/.local/bin/wingsuit"
echo "installed $DEST (and the wingsuit command)"
[[ "${1:-}" == "--no-run" ]] || open "$DEST"
