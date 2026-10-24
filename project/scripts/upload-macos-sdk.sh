#!/bin/bash
# Разовая (per-версия Swift) загрузка macOS SDK bundle в GitLab Package Registry
# для кросс-компиляции на Linux-раннере. Запускается на Mac, где собран бандл
# через swiftlang/swift-sdk-generator.
#
# Использование:
#   export GITLAB_TOKEN=glpat-...        # токен с ролью api/maintainer
#   project/scripts/upload-macos-sdk.sh <dir-or-file.artifactbundle> <swift-версия>
#     например: upload-macos-sdk.sh ~/src/sdk/6.0.1-RELEASE_macos.artifactbundle 6.0
#
# В CI бандл доступен по пути packages/generic/espresso-sdk/<swift-версия>/
# и должен называться macos-sdk.artifactbundle.zip — скрипт переименует сам.
set -euo pipefail

SRC="${1:?Путь к artifactbundle (каталог или .zip)}"
SWIFT_VER="${2:?Версия Swift, например 6.0}"
PROJECT="${GITLAB_PROJECT:-n1ks/tools/espresso}"
: "${GITLAB_TOKEN:?Задайте GITLAB_TOKEN (glpat-…, scope api)}"

API="https://gitlab.com/api/v4"
PID="$(curl -sSf --header "PRIVATE-TOKEN: ${GITLAB_TOKEN}" \
    "${API}/projects/$(python3 -c "import urllib.parse,sys;print(urllib.parse.quote(sys.argv[1],safe=''))" "${PROJECT}")" \
    | python3 -c "import json,sys;print(json.load(sys.stdin)['id'])")"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
FILE="$WORK/macos-sdk.artifactbundle.zip"
if [ -d "$SRC" ]; then
    (cd "$SRC/.." && zip -r -q "$FILE" "$(basename "$SRC")")
else
    cp "$SRC" "$FILE"
fi

echo "Проект: ${PROJECT} (id ${PID})"
echo "Загрузка $(basename "$FILE") → espresso-sdk/${SWIFT_VER} ..."
curl -sSf --header "PRIVATE-TOKEN: ${GITLAB_TOKEN}" \
    --upload-file "$FILE" \
    "${API}/projects/${PID}/packages/generic/espresso-sdk/${SWIFT_VER}/$(basename "$FILE")" >/dev/null

echo ""
echo "Готово. Убедитесь, что в .gitlab-ci.yml SWIFT_IMAGE/SWIFT_SDK_VERSION = ${SWIFT_VER}."
echo "SHA-256: $(shasum -a 256 "$FILE" | cut -d' ' -f1)"
