#!/bin/bash
# 서가 설치: Python 환경을 만들고, 앱에 이 폴더의 위치를 적은 뒤 앱을 엽니다. 다시 실행해도 됩니다.
set -euo pipefail
cd "$(dirname "$0")"
ROOT="$(pwd)" APP="mac/Seoga.app" VENV=".venv-1/bin/python"

# 필요한 패키지가 나와 있는 버전만 고릅니다
fits() { "$1" -c 'import sys; sys.exit(not (3, 10) <= sys.version_info[:2] <= (3, 13))' 2>/dev/null; }

if ! { [ -x "$VENV" ] && fits "$VENV" && "$VENV" -m pip --version >/dev/null 2>&1; }; then
  PY=""
  for p in python3.13 python3.12 python3.11 python3.10 python3; do
    if command -v "$p" >/dev/null && fits "$p"; then PY="$p"; break; fi
  done
  [ -n "$PY" ] || { echo "Python 3.10~3.13이 필요합니다. https://www.python.org/downloads/macos/ 에서 3.13을 설치한 뒤 다시 실행하세요." >&2; exit 1; }
  echo "Python 환경을 만드는 중 ($("$PY" --version))"
  "$PY" -m venv --clear .venv-1
fi
"$VENV" -m pip install --quiet --disable-pip-version-check -r requirements.txt

if [ -d "$APP" ]; then      # 릴리즈 파일에는 앱이 들어 있어 Xcode 도구가 없어도 됩니다
  plutil -replace Y24Project -string "$ROOT" "$APP/Contents/Info.plist"
  codesign --force --sign - "$APP" || { echo "앱에 서명하지 못했습니다. 위의 오류를 확인하세요." >&2; exit 1; }
else
  mac/build.sh
fi
echo "설치했습니다: $ROOT/$APP"
[ "${1:-}" = --no-open ] || open "$APP"
