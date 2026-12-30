#!/bin/sh
# WIRED VPN 0.2.10 — запуск установки на сервере (Ubuntu 22.04+, Debian 12+).
#
#   На сервере под root:
#     curl -fsSL https://raw.githubusercontent.com/LainTHeWoid/wired-vpn/v0.2.10/install.sh -o /root/wired-install.sh
#     sh /root/wired-install.sh
#   Из папки:        sh install.sh
#
# Параметры передаются дальше:  sh install.sh install-mieru --exit direct --yes
set -eu

# Откуда брать server.sh, если его нет рядом: тег той же версии
BASE_URL=${WIRED_BASE_URL:-https://raw.githubusercontent.com/LainTHeWoid/wired-vpn/v0.2.10}

die() { printf 'Ошибка: %s\n' "$*" >&2; exit 1; }

load() { if command -v curl >/dev/null 2>&1; then curl -fsSL -o "$2" "$1"; else wget -q -O "$2" "$1"; fi; }
get() { load "$1" "$2" || die "не скачалось: $1"; }

# Сумма файла $1 в папке $tmp совпадает с SHA256SUMS
sum_ok() {
    want=$(sed -n "s/^\([0-9a-f]\{64\}\) [ *]$1\$/\1/p" "$tmp/SHA256SUMS")
    have=$(sha256sum "$tmp/$1" | cut -d' ' -f1)
    [ -n "$want" ] && [ "$want" = "$have" ]
}

# Всё внутри функции: если скрипт скачался не до конца, не выполнится ничего
main() {
    [ "$(id -u)" = 0 ] || die "нужны права root: sudo sh install.sh"
    command -v apt-get >/dev/null 2>&1 || die "поддерживаются Ubuntu и Debian"

    dir=''
    case $0 in */install.sh | install.sh) dir=$(cd "$(dirname "$0")" && pwd) ;; esac

    if [ -n "$dir" ] && [ -f "$dir/server.sh" ]; then
        file=$dir/server.sh
    else
        tmp=$(mktemp -d)
        trap 'rm -rf "$tmp"' EXIT
        file=$tmp/server.sh
        get "$BASE_URL/server.sh" "$file"
        get "$BASE_URL/SHA256SUMS" "$tmp/SHA256SUMS"
        sum_ok server.sh || die "файл server.sh повреждён при скачивании, попробуйте ещё раз"
        # Анимация — украшение: не скачалась или повреждена, значит ставим без неё
        { load "$BASE_URL/success.txt" "$tmp/success.txt" 2>/dev/null && sum_ok success.txt; } || rm -f "$tmp/success.txt"
    fi

    # При запуске через «curl | sh» клавиатура занята, поэтому вопросы читаем из терминала
    # Терминала нет совсем (cloud-init, панель) — ввод пустой, чтобы ничего не ждало ответа
    if [ -t 0 ]; then bash "$file" "$@"
    elif (: </dev/tty) 2>/dev/null; then bash "$file" "$@" </dev/tty
    else bash "$file" "$@" </dev/null; fi
}

main "$@"
