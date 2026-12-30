#!/bin/sh
# WIRED VPN 0.2.10 — чистое удаление с сервера.
#   sudo sh uninstall.sh            спросит подтверждение
#   sudo sh uninstall.sh --yes      без вопросов
#   sudo sh uninstall.sh --purge    удалить ещё сертификат, копии и журнал
set -eu
[ "$(id -u)" = 0 ] || { echo "Ошибка: нужны права root: sudo sh uninstall.sh" >&2; exit 1; }
dir=$(cd "$(dirname "$0")" && pwd)

s=/usr/local/lib/wired-vpn/server.sh
[ -f "$s" ] || s=$dir/server.sh
[ -f "$s" ] || { echo "WIRED VPN не найден — удалять нечего." >&2; exit 0; }
exec bash "$s" uninstall all "$@"
