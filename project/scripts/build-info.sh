#!/bin/sh
# Метка сборки для CFBundleVersion бандла (печатает одну строку в stdout):
#   ""             — релизная сборка: HEAD точно на теге v<версия>, дерево чистое;
#   <хеш>[-dirty]  — сборка из коммита; «-dirty», если есть незакоммиченные правки
#                    (в том числе неотслеженные файлы);
#   nogit          — исходники без .git.
# Аргумент: версия из Info.plist (CFBundleShortVersionString).
# Вызывается из project/ (make-app.sh, make-distrib-linux.sh). Метка учитывает состояние
# всего репозитория, а не только project/: правки в README, CI или неотслеженные файлы
# тоже дают «-dirty».
VERSION="${1:?версия}"
BUILD="nogit"
if command -v git >/dev/null 2>&1 && git rev-parse --git-dir >/dev/null 2>&1; then
    # --untracked-files задан явно: результат не зависит от status.showUntrackedFiles.
    DIRTY="$(git status --porcelain --untracked-files=normal)"
    if git describe --tags --exact-match --match "v${VERSION}" >/dev/null 2>&1 \
        && [ -z "$DIRTY" ]; then
        BUILD=""
    else
        BUILD="$(git rev-parse --short HEAD)"
        if [ -n "$DIRTY" ]; then
            BUILD="${BUILD}-dirty"
        fi
    fi
fi
printf '%s' "$BUILD"
