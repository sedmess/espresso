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

# Метка сборки → CFBundleVersion бандла (исходный Info.plist не меняется):
# хеш коммита и «-dirty» при незакоммиченных правках, пусто для релизной сборки.
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist)"
BUILD="$(scripts/build-info.sh "$VERSION")"
/usr/libexec/PlistBuddy -c "Add :CFBundleVersion string '${BUILD}'" "$APP/Contents/Info.plist" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Set :CFBundleVersion '${BUILD}'" "$APP/Contents/Info.plist"
echo "Сборка: версия ${VERSION}, метка: ${BUILD:-релиз}"

codesign --force --sign - "$APP"

echo "Готово: $(pwd)/$APP"
echo "Установка: cp -R \"$APP\" /Applications/ (затем добавить в «Объекты входа» для автозапуска)"
