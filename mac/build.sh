#!/bin/bash
# 서가 앱 만들기: ./build.sh   테스트: ./build.sh test
set -euo pipefail
cd "$(dirname "$0")"
TOOLS=/Library/Developer/CommandLineTools
# The newest Command Line Tools SDK lacks the SwiftUI macro plugin, so build against 26 when it is there.
SDK=$(ls -d "$TOOLS"/SDKs/MacOSX26.*.sdk 2>/dev/null | sort -V | tail -1 || true)
[ -z "$SDK" ] || export SDKROOT="$SDK"
if [ "${1:-}" = test ]; then
  exec swift test -Xswiftc -plugin-path -Xswiftc "$TOOLS/usr/lib/swift/host/plugins/testing"
fi
swift build -c release -Xlinker -platform_version -Xlinker macos -Xlinker 15.0 -Xlinker 26.5
APP="Seoga.app"     # 한글 파일 이름은 맥의 앱 목록에 두 번 나타날 수 있어, 보이는 이름만 ko.lproj에서 서가로 정합니다
mkdir -p "$APP/Contents/MacOS"
cp -L .build/release/Y24App "$APP/Contents/MacOS/Y24App"
if [ ! -f AppIcon.icns ]; then
  mkdir -p .build/AppIcon.iconset
  swift icon.swift .build/AppIcon.iconset
  iconutil -c icns .build/AppIcon.iconset -o AppIcon.icns
fi
mkdir -p "$APP/Contents/Resources"
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp -R ko.lproj "$APP/Contents/Resources/"
cp Info.plist "$APP/Contents/Info.plist"
plutil -replace Y24Project -string "$(cd .. && pwd)" "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
touch "$APP"   # so that Finder and the Dock read the icon again
[ -n "${NO_REGISTER:-}" ] || /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP" || true
echo "$(pwd)/$APP"
