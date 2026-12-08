#!/bin/sh
# Сборка Kill Switch. Двойной клик или: sh Build.command [--test|--test-only]
# Версия берётся из файла VERSION. Собирается универсальная версия (Apple Silicon + Intel) и архив.
set -eu
cd "$(dirname "$0")"
if [ "$(uname -s)" != Darwin ]; then
    echo "Нужен Mac с Xcode Command Line Tools (xcode-select --install)." >&2
    exit 2
fi
if ! command -v swiftc >/dev/null 2>&1; then
    echo "Не найден swiftc. Установите Xcode Command Line Tools: xcode-select --install" >&2
    exit 2
fi
version=$(tr -d ' \n' < VERSION)
dest="$HOME/Applications/KillSwitch.app"
zip="$(pwd)/KillSwitch-$version.zip"
lsreg=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
if [ "${1:-}" != "--test-only" ]; then
    # 1. Собираем во временную папку: если сборка упадёт, рабочая версия останется на месте.
    work=$(mktemp -d)
    trap 'rm -rf "$work"' EXIT
    sh Source/scripts/build-filter.sh "$work/KillSwitch.app"
    xattr -cr "$work/KillSwitch.app" 2>/dev/null || true
    echo "Архитектуры: $(lipo -archs "$work/KillSwitch.app/Contents/MacOS/KillSwitch")"

    # 2. Закрываем запущенный Kill Switch. Защита при этом снимается штатно:
    #    сторож видит, что окно закрылось, и сам снимает паузу с приложений.
    if pgrep -x KillSwitch >/dev/null 2>&1; then
        echo "Закрываю запущенный Kill Switch…"
        pkill -TERM -x KillSwitch 2>/dev/null || true
        i=0
        while pgrep -x KillSwitch >/dev/null 2>&1 || pgrep -x KillSwitchGuard >/dev/null 2>&1; do
            i=$((i + 1))
            if [ $i -ge 50 ]; then
                pkill -KILL -x KillSwitch 2>/dev/null || true
                pkill -TERM -x KillSwitchGuard 2>/dev/null || true
                sleep 0.5
                break
            fi
            sleep 0.1
        done
    fi

    # 3. Удаляем все прежние сборки и архивы, убираем их из Spotlight и Launchpad.
    for old in "$HOME/Applications"/KillSwitch*.app /Applications/KillSwitch*.app \
               "$HOME/Downloads"/KillSwitch*.app "$HOME/.Trash"/KillSwitch*.app "$HOME/.Trash"/KillSwitch*.zip; do
        [ -e "$old" ] || continue
        "$lsreg" -u "$old" >/dev/null 2>&1 || true
        rm -rf "$old" 2>/dev/null && echo "Удалено: $old" || echo "Не удалось удалить (нужны права): $old"
    done
    rm -f KillSwitch-*.zip

    # 4. Ставим новую сборку и делаем архив для релиза.
    mkdir -p "$HOME/Applications"
    mv "$work/KillSwitch.app" "$dest"
    "$lsreg" -f "$dest" >/dev/null 2>&1 || true
    # ditto сохраняет подпись и атрибуты пакета.
    ditto -c -k --sequesterRsrc --keepParent "$dest" "$zip"
    echo "Сборка готова: Kill Switch $version → $dest"
    echo "Архив: $zip"
fi
case "${1:-}" in
    --test|--test-only)
        [ -x "$dest/Contents/MacOS/KillSwitch" ] || { echo "Сначала соберите Kill Switch"; exit 1; }
        tmp=$(mktemp -d)
        trap 'rm -rf "$tmp" "${work:-}"' EXIT
        swiftc Source/macOS/Host/Localization.swift Source/macOS/Host/SwitchArtwork.swift Source/macOS/Host/SwitchFace.swift \
            Source/macOS/Host/ActivitySidebar.swift Source/Verification/SidebarChecks.swift -o "$tmp/sidebar"
        "$tmp/sidebar"
        swiftc Source/macOS/Host/Localization.swift Source/macOS/Host/STUN.swift Source/macOS/Host/IPDiagnostics.swift Source/macOS/Host/WebsiteAddress.swift \
            Source/Verification/WebsiteChecks.swift -o "$tmp/website"
        "$tmp/website"
        python3 Source/Verification/verify_connections.py "$dest"
        python3 Source/Verification/verify_outage.py "$dest/Contents/Helpers/KillSwitchGuard"
        ;;
esac
# 5. Запускаем новую версию.
[ "${1:-}" = "--test-only" ] || open "$dest"
