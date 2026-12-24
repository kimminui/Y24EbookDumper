#!/bin/bash
# 릴리즈 파일 만들기: ./package.sh  →  mac/.build/Seoga-<버전>.zip
# 커밋된 파일만 담으므로 저장한 책과 수집 데이터는 들어가지 않습니다.
set -euo pipefail
cd "$(dirname "$0")"
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Info.plist)
NAME="Seoga-$VERSION" WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
git -C .. archive --prefix="$NAME/" HEAD | tar -x -C "$WORK"
"$WORK/$NAME/mac/build.sh" >/dev/null
APP="$WORK/$NAME/mac/서가.app"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$APP" || true   # 곧 지울 앱
plutil -remove Y24Project "$APP/Contents/Info.plist"      # install.sh가 받은 폴더의 위치를 적습니다
strip -Sx "$APP/Contents/MacOS/Y24App" 2>/dev/null
codesign --force --sign - "$APP"
rm -rf "$WORK/$NAME/mac/.build"
mkdir -p .build
rm -f ".build/$NAME.zip"
ditto -c -k --norsrc --keepParent "$WORK/$NAME" ".build/$NAME.zip"
echo "$(pwd)/.build/$NAME.zip"
