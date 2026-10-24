#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release

APP="Espresso.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/Espresso "$APP/Contents/MacOS/Espresso"
cp .build/release/EspressoHelper "$APP/Contents/MacOS/EspressoHelper"

# Плист живёт в project/Info.plist — единый источник версии для macOS- и Linux-сборок.
cp Info.plist "$APP/Contents/Info.plist"

codesign --force --sign - "$APP"

echo "Готово: $(pwd)/$APP"
echo "Установка: cp -R \"$APP\" /Applications/ (затем добавить в «Объекты входа» для автозапуска)"
