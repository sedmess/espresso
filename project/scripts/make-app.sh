#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release

APP="Espresso.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/Espresso "$APP/Contents/MacOS/Espresso"
cp .build/release/EspressoHelper "$APP/Contents/MacOS/EspressoHelper"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>Espresso</string>
    <key>CFBundleIdentifier</key>
    <string>dev.serge.espresso</string>
    <key>CFBundleName</key>
    <string>Espresso</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.5</string>
    <key>LSMinimumSystemVersion</key>
    <string>11.0</string>
    <key>LSUIElement</key>
    <true/>
</dict>
</plist>
PLIST

codesign --force --sign - "$APP"

echo "Готово: $(pwd)/$APP"
echo "Установка: cp -R \"$APP\" /Applications/ (затем добавить в «Объекты входа» для автозапуска)"
