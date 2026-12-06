#!/bin/bash
# Builds "AIFF Splitter.app" and the `splitter` command-line tool into ./build
# Requirements: macOS 14+, Xcode or the Command Line Tools (xcode-select --install)
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="AIFF Splitter"
OUT="build"
APP="${OUT}/${APP_NAME}.app"

echo "▸ Building (release)…"
swift build -c release
BIN="$(swift build -c release --show-bin-path)"

echo "▸ Self-test: loudness core, AIFF markers, parts, export (fades, resample, formats, correction)…"
if "${BIN}/splitter" --selftest; then
    echo "SELFTEST=OK"
else
    echo "SELFTEST=FAILED (the app is still assembled – see the lines above)"
fi

echo "▸ Assembling ${APP}…"
rm -rf "${APP}"
mkdir -p "${APP}/Contents/MacOS" "${APP}/Contents/Resources"
cp "${BIN}/AIFFSplitter" "${APP}/Contents/MacOS/AIFFSplitter"
cp Resources/Info.plist "${APP}/Contents/Info.plist"
if command -v iconutil >/dev/null 2>&1; then
    iconutil -c icns Resources/AppIcon.iconset -o "${APP}/Contents/Resources/AppIcon.icns"
fi
codesign --force --deep --sign - "${APP}" >/dev/null 2>&1 || echo "  (ad-hoc signing skipped)"
cp "${BIN}/splitter" "${OUT}/splitter"

echo ""
echo "✓ Done:"
echo "   ${PWD}/${APP}"
echo "   ${PWD}/${OUT}/splitter   (CLI: ./build/splitter --info file.aif)"
echo ""
echo "Copy the app to /Applications or run:  open \"${APP}\""
