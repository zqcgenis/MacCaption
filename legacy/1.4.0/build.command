#!/bin/bash
set -euo pipefail
cd -- "$(dirname -- "$0")"
APP="$PWD/MacCaption Gemini.app"
mkdir -p "$APP/Contents/MacOS"
xcrun swiftc -swift-version 5 -parse-as-library -O -target arm64-apple-macosx13.0 CaptionApp.swift CaptionReader.swift Transcript.swift -o "$APP/Contents/MacOS/MacCaption" -framework Cocoa -framework SwiftUI -framework ApplicationServices -framework UniformTypeIdentifiers
cp Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
echo "已生成：$APP"
if [ "${1:-}" != "--no-open" ]; then open "$APP"; fi
