#!/bin/bash
# Builds Kadr on this Mac (Apple Silicon) and puts Kadr.app into ./build/.
# A locally built app carries no quarantine flag, so Gatekeeper does not block it.
#
# Usage:   ./other/build_kadr.sh            # build
#          ./other/build_kadr.sh --install  # build and copy to /Applications

set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$(pwd)"

red()   { printf '\033[0;31m%s\033[0m\n' "$*"; }
green() { printf '\033[0;32m%s\033[0m\n' "$*"; }
blue()  { printf '\033[0;34m%s\033[0m\n' "$*"; }

if [[ "$(uname -m)" != "arm64" ]]; then
  red "Цей скрипт розрахований на Mac з Apple Silicon (M1/M2/M3/M4)."
  exit 1
fi

DEV_DIR="$(xcode-select -p 2>/dev/null || true)"
if [[ "$DEV_DIR" != *Xcode*.app* ]]; then
  red "Не знайдено Xcode. Встановіть Xcode з App Store, відкрийте його один раз, потім виконайте:"
  echo "  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer"
  exit 1
fi
XCODE_VERSION="$(xcodebuild -version 2>/dev/null | sed -n 1p | awk '{print $2}')"
XCODE_MAJOR="${XCODE_VERSION%%.*}"
blue "Xcode: ${XCODE_VERSION:-?}"
if [[ -z "$XCODE_MAJOR" || "$XCODE_MAJOR" -lt 26 ]]; then
  red "Потрібен Xcode 26 або новіший (знайдено: ${XCODE_VERSION:-невідомо})."
  echo "Оновіть Xcode в App Store. Xcode 26 працює на macOS 15.6 або новішій."
  exit 1
fi

blue "1/3 Завантажую бібліотеки mpv / FFmpeg (arm64)…"
if [[ ! -f deps/lib/libmpv.2.dylib ]]; then
  ./other/download_libs.sh --arch arm64
else
  echo "   вже завантажено, пропускаю (видаліть deps/lib, щоб оновити)"
fi

blue "2/3 Збираю (це займе 3–10 хвилин)…"
set +e
xcodebuild -project iina.xcodeproj -scheme iina -configuration Release \
  -derivedDataPath "$ROOT/build/DerivedData" ARCHS=arm64 ONLY_ACTIVE_ARCH=NO \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= \
  build > "$ROOT/build.log" 2>&1
status=$?
set -e
if [[ $status -ne 0 ]] || ! grep -q "BUILD SUCCEEDED" "$ROOT/build.log"; then
  red "Збірка не вдалася. Помилки:"
  grep -E "error:" "$ROOT/build.log" | sort -u | head -30
  echo "Повний журнал: $ROOT/build.log"
  exit 1
fi

blue "3/3 Готую Kadr.app…"
mkdir -p "$ROOT/build"
rm -rf "$ROOT/build/Kadr.app"
ditto "$ROOT/build/DerivedData/Build/Products/Release/IINA.app" "$ROOT/build/Kadr.app"
codesign --force --deep --sign - --entitlements iina/IINA.entitlements --options runtime "$ROOT/build/Kadr.app"
xattr -cr "$ROOT/build/Kadr.app" 2>/dev/null || true

if [[ "${1:-}" == "--install" ]]; then
  rm -rf /Applications/Kadr.app
  ditto "$ROOT/build/Kadr.app" /Applications/Kadr.app
  green "Готово: /Applications/Kadr.app"
  open /Applications/Kadr.app
else
  green "Готово: $ROOT/build/Kadr.app"
  echo "Запуск: open \"$ROOT/build/Kadr.app\""
  echo "Встановити в «Програми»: ./other/build_kadr.sh --install"
fi
