#!/bin/bash
# Сборка дистрибутива для отправки: zip с Espresso.app + README.
# Результат: dist/Espresso-<версия>.zip в корне репозитория.
set -euo pipefail
# Скрипт лежит в <repo>/project/scripts/ — переходим в корень репозитория.
cd "$(dirname "$0")/../.."

echo "=== Сборка релиза ==="
project/scripts/make-app.sh

APP="project/Espresso.app"
VERSION=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")

mkdir -p dist
STAGING="dist/staging"
rm -rf "$STAGING"
mkdir -p "$STAGING"
cp -R "$APP" "$STAGING/Espresso.app"
cp README.md "$STAGING/README.md"

rm -f "dist/Espresso-${VERSION}.zip"
# ditto корректно упаковывает бандлы (подпись, метаданные, права)
ditto -c -k --sequesterRsrc --keepParent "$STAGING" "dist/Espresso-${VERSION}.zip"
rm -rf "$STAGING"

echo ""
echo "Готово: $(pwd)/dist/Espresso-${VERSION}.zip"
ls -lh "dist/Espresso-${VERSION}.zip"
shasum -a 256 "dist/Espresso-${VERSION}.zip"
