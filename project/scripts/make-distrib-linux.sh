#!/bin/bash
# Кросс-компиляция дистрибутива на Linux: swift build с macOS SDK bundle
# (swift sdk install), сборка Espresso.app, псевдо-подпись ldid, zip.
# Результат: dist/Espresso-<версия>.zip — как у make-distrib.sh на macOS.
#
# Требуется: swift 6.x, в него установлен macOS SDK bundle (swift sdk list),
# python3 (чтение версии из plist), zip, ldid (опционально).
set -euo pipefail
cd "$(dirname "$0")/.."

command -v swift >/dev/null || { echo "swift не найден" >&2; exit 1; }
SWIFT_SDK_ID="$(swift sdk list | head -n1)"
if [ -z "$SWIFT_SDK_ID" ]; then
    echo "Не установлен macOS SDK bundle: swift sdk install <macos-sdk.artifactbundle.zip>" >&2
    exit 1
fi
echo "=== Swift SDK: $SWIFT_SDK_ID ==="

swift build -c release --swift-sdk "$SWIFT_SDK_ID"
BIN=".build/$SWIFT_SDK_ID/release"
for f in Espresso EspressoHelper; do
    [ -x "$BIN/$f" ] || { echo "Не найден бинарник $BIN/$f" >&2; exit 1; }
done

VERSION="$(python3 -c "import plistlib;print(plistlib.load(open('Info.plist','rb'))['CFBundleShortVersionString'])")"

APP="Espresso.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$BIN/Espresso" "$APP/Contents/MacOS/Espresso"
cp "$BIN/EspressoHelper" "$APP/Contents/MacOS/EspressoHelper"
cp Info.plist "$APP/Contents/Info.plist"

# Метка сборки → CFBundleVersion бандла (то же, что make-app.sh на macOS).
BUILD="$(scripts/build-info.sh "$VERSION")"
python3 - "$APP/Contents/Info.plist" "$BUILD" <<'EOF'
import plistlib, sys
path, build = sys.argv[1], sys.argv[2]
with open(path, 'rb') as f:
    info = plistlib.load(f)
info['CFBundleVersion'] = build
with open(path, 'wb') as f:
    plistlib.dump(info, f, fmt=plistlib.FMT_XML)
EOF
echo "Сборка: версия ${VERSION}, метка: ${BUILD:-релиз}"

# Псевдо-подпись (аналог ad-hoc codesign). Не критично: хелпер ставится
# через sudo cp, строгой проверки подписи нет; Gatekeeper и так требует
# ПКМ → Открыть для скачанных приложений.
if command -v ldid >/dev/null; then
    for bin in "$APP/Contents/MacOS/"*; do
        ldid -S "$bin"
    done
else
    echo "ldid не найден — бандл без подписи (Gatekeeper: ПКМ → Открыть)"
fi

mkdir -p ../dist
STAGING="../dist/Espresso-${VERSION}"
rm -rf "$STAGING"
mkdir -p "$STAGING"
cp -R "$APP" "$STAGING/Espresso.app"
cp ../README.md "$STAGING/README.md"

ZIP="../dist/Espresso-${VERSION}.zip"
rm -f "$ZIP"
(cd "$STAGING/.." && zip -r -q "$(basename "$ZIP")" "$(basename "$STAGING")")

rm -rf "$APP" "$STAGING"

echo ""
echo "Готово: $(cd .. && pwd)/dist/Espresso-${VERSION}.zip"
ls -lh "$ZIP"
sha256sum "$ZIP"
