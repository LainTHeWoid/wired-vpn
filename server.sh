#!/usr/bin/env bash
# WIRED VPN 0.2.7 — установка на сервер (Ubuntu 22.04+ / Debian 12+)
#
#   Схема 1: клиент → Cloudflare → nginx:443 (TLS) → Xray VLESS+WS 127.0.0.1:10000 → сайт
#   Схема 2: клиент → mita (mieru, TCP+UDP 30443)  → IP сервера | WARP | второй IP → сайт
#
# Меню:            wired-vpn
# Без вопросов:    wired-vpn install-vless --domain vpn.example.com --yes
#                  wired-vpn install-mieru --exit direct --yes
# Подписка:        wired-vpn subscription
# Все команды:     wired-vpn help
#
# Секретов в этом файле нет: ключи и пароли создаются при установке
# и лежат на сервере в /etc/wired-vpn (доступ только у root).

set -Eeuo pipefail
umask 077
export LC_ALL=C.UTF-8
export HOME=${HOME:-/root} # cloud-init запускает команды без HOME

# ---------- версии и контрольные суммы ----------
readonly WV_VERSION="0.2.7"
readonly XRAY_VERSION="26.11.9"
readonly XRAY_SHA_AMD64="b651f7e1d9966ee2c1b1ee1bf8b52c72771824d3065dce96bbc8bcc19ed95f82"
readonly XRAY_SHA_ARM64="64ed6858982a7f5eb85d88b811089063bd4f17561f4c8f44e0f1dc8e6f6430be"
readonly MITA_VERSION="3.40.0"
readonly MITA_SHA_AMD64="4de66f6e8617a92fe5a873bb29ef792cb43a0bc729ecec179b955d135645dabb"
readonly MITA_SHA_ARM64="07838f0e89049343eb9ab8f30d882be0ba240c696342036b52f140d3c5fa059e"
readonly WARP_KEY_FPR="C068A2B5771775193CBE1F2F6E2DD2174FA1C3BA"
# Одна строка = LOW_ENTROPY_MODE_56 + ROTATE_RIGHT_7 (как в проверенных конфигах)
readonly TRAFFIC_PATTERN="MgQIBBAH"

# ---------- пути ----------
readonly ETC=/etc/wired-vpn
readonly LIB=/usr/local/lib/wired-vpn
readonly BACKUPS=/var/backups/wired-vpn
readonly LOG=/var/log/wired-vpn.log
readonly STATE=$ETC/state.env
readonly CLIENT=$ETC/client
readonly RUN_USER=wired-vpn
readonly XRAY_JSON=$ETC/xray.json
readonly XRAY_UNIT=/etc/systemd/system/wired-xray.service
readonly XRAY_WANTS=/etc/systemd/system/multi-user.target.wants/wired-xray.service
readonly NGX=/etc/nginx/conf.d/wired-vpn.conf
readonly ACME_ROOT=/var/www/wired-vpn-acme
readonly SUB_ROOT=/var/www/wired-sub # подписка: $SUB_ROOT/<токен>/clash.yaml и vless.txt
readonly SITE_ROOT=/var/www/wired-site # сайт-заглушка: $SITE_ROOT/<домен>/index.html и остальные страницы
# Сети Cloudflare, https://www.cloudflare.com/ips-v4
readonly CF_NETS="173.245.48.0/20 103.21.244.0/22 103.22.200.0/22 103.31.4.0/22 141.101.64.0/18 108.162.192.0/18 190.93.240.0/20 188.114.96.0/20 197.234.240.0/22 198.41.128.0/17 162.158.0.0/15 104.16.0.0/13 104.24.0.0/14 172.64.0.0/13 131.0.72.0/22"
# Общие адреса Cloudflare из разных сетей. Доступность конкретного домена через них не гарантирована.
# Удлинять список незачем: что закрыто у провайдера клиента, отсюда не видно. Это проверяет client/cf-probe
readonly CF_KNOWN="104.21.29.85 172.67.148.165 188.114.96.0 188.114.97.0 104.21.32.1 172.67.160.1"
readonly LE_HOOK=/etc/letsencrypt/renewal-hooks/deploy/wired-vpn-nginx.sh
readonly CF_INI=$ETC/cloudflare.ini
readonly MITA_JSON=$ETC/mita.json
readonly MITA_PB=/etc/mita/server.conf.pb
readonly MITA_ORIG=$ETC/mita-original.pb
readonly NETPLAN=/etc/netplan/90-wired-vpn.yaml
readonly NETPLAN_TRY=/run/netplan/90-wired-vpn.yaml # проба: главнее файла в /etc и исчезает при перезагрузке
readonly WARP_LIST=/etc/apt/sources.list.d/wired-vpn-warp.list
readonly WARP_KEY=/usr/share/keyrings/wired-vpn-warp.gpg
readonly WARP_PORT_DEFAULT=40000
readonly ROUTE_TABLE=100
# По этим адресам провайдеры отдают данные о сервере, там бывают пароли и токены. Клиентам VPN туда нельзя
readonly META_NETS="169.254.0.0/16 100.100.100.200/32 fd00:ec2::254/128"
readonly IP_ECHO="${WIRED_IP_ECHO:-https://api.ipify.org https://ifconfig.me/ip https://icanhazip.com}"
readonly TRACE_URL="${WIRED_TRACE_URL:-https://www.cloudflare.com/cdn-cgi/trace}"

# ---------- параметры командной строки ----------
YES=0
O_DOMAIN="" O_EMAIL="" O_CERT="" O_TRANSPORT="" O_WS_PROFILE="" O_SITE="" O_DECOY="" O_XRAY_PORT=""
O_EXIT="" O_PORT="" O_SERVER_IP="" O_ENTRY_IP="" O_EXIT_IP="" O_EXIT_GW=""
O_REPLACE_MITA=0 O_WARP_TOS=0 O_NET_OK=0 O_ROTATE=0 O_PURGE=0
HAS_TTY=0   # есть ли кому отвечать на вопросы
LEFTOVERS=0 # при удалении что-то осталось
PUBLIC_OK=0 # VLESS открывается через Cloudflare, а не только на самом сервере
CMD=""

SELF=$(readlink -f "${BASH_SOURCE[0]}")
declare -A ST=()
TX_DIR=""
TX_PATHS=()
TX_UNDO=()

# ---------- вывод ----------
# Вид взят из терминала Arch: «::» как у pacman, «==>» и «->» как у makepkg, «[  OK  ]» как при загрузке systemd
LIVE=0 COLORS=0 # LIVE: вывод идёт на экран, можно рисовать. COLORS: сколько цветов умеет терминал
if [[ -t 2 && ${TERM:-dumb} != dumb ]]; then
    LIVE=1
    case $TERM in
        *256color* | alacritty | foot* | *kitty | *ghostty) COLORS=256 ;; # последних нет в terminfo на старых серверах
        *) COLORS=$(tput colors 2>/dev/null) || COLORS=8 ;;
    esac
    [[ -z ${NO_COLOR:-} ]] || COLORS=0
fi
C_R="" C_G="" C_Y="" C_A="" C_M="" C_B="" C_0="" # ошибка, успех, внимание, акцент, приглушённый, жирный, сброс
if ((COLORS >= 256)); then C_R=$'\e[38;5;167m' C_G=$'\e[38;5;71m' C_Y=$'\e[38;5;179m' C_A=$'\e[38;5;74m' C_M=$'\e[38;5;245m' C_B=$'\e[1m' C_0=$'\e[0m'
elif ((COLORS >= 8)); then C_R=$'\e[31m' C_G=$'\e[32m' C_Y=$'\e[33m' C_A=$'\e[36m' C_B=$'\e[1m' C_0=$'\e[0m'; fi

log()   { [[ -w $LOG || -w ${LOG%/*} ]] && printf '%s %s\n' "$(date '+%F %T')" "$*" >>"$LOG" 2>/dev/null; return 0; }
say()   { printf '%s\n' "$*" >&2; }
title() { printf '%s::%s %s%s\n' "$C_B$C_A" "$C_0$C_B" "$*" "$C_0" >&2; }
note()  { printf '  %s->%s %s\n' "$C_B$C_A" "$C_0" "$*" >&2; }
step()  { printf '%s==>%s %s%s\n' "$C_B$C_G" "$C_0$C_B" "$*" "$C_0" >&2; log "== $*"; }
ok()    { printf ' [%s  OK  %s] %s\n' "$C_G" "$C_0" "$*" >&2; log "ok $*"; }
warn()  { printf ' [%s WARN %s] %s\n' "$C_Y" "$C_0" "$*" >&2; log "warn $*"; }
bad()   { printf ' [%sFAILED%s] %s\n' "$C_R" "$C_0" "$*" >&2; log "bad $*"; }
err()   { printf '%s==> Ошибка:%s %s\n' "$C_B$C_R" "$C_0" "$*" >&2; log "ERROR $*"; }
fact()  { local pad="           "; printf ' %s%s%s%s %s\n' "$C_M" "$1" "$C_0" "${pad:${#1}}" "$2" >&2; } # строка «название  значение»
item()  { printf '  %s%s)%s %s\n' "$C_B$C_A" "$1" "$C_0" "$2" >&2; }

# Pac-Man, как в pacman с опцией ILoveCandy: команда работает дольше секунды — видно, что установка не зависла
CANDY=""
candy_start() {
    ((LIVE)) || return 0
    (
        trap - ERR
        set +eu
        dots=" o  o  o  o  o  o  o  o " eaten="------------------------" i=0 start=$SECONDS
        sleep 1
        while kill -0 "$$" 2>/dev/null; do
            pos=$((i / 2 % 24)) mouth=C
            ((i % 4 < 2)) || mouth=c
            printf '\r  [%s%s%s%s%s] %s с' "${eaten:0:pos}" "$C_B$C_Y" "$mouth" "$C_0" "${dots:pos+1}" "$((SECONDS - start))" >&2
            i=$((i + 1))
            sleep 0.12
        done
    ) 9>&- </dev/null >/dev/null &
    CANDY=$!
}
candy_stop() {
    [[ -n $CANDY ]] || return 0
    kill "$CANDY" 2>/dev/null || true
    wait "$CANDY" 2>/dev/null || true
    CANDY=""
    printf '\r\e[K' >&2
}

# Кадры из success.txt → строки для экрана. Кадры разделены байтом 1, первый — порядок показа
art_frames() { # файл высота
    awk -v want="$2" '
        $1 == "size" { on = ($3 == want); w = $2; h = $3; left = 0; next }
        !on { next }
        left > 0 { left--; t = substr($0, 1, w); gsub(/[^ -~]/, " ", t); printf "%s\033[K\n", t; next }
        $1 == "order" { sub(/^order /, ""); order = $0 }
        $1 == "final" { printf "%s|%d", order, $2 }
        $1 == "frame" { printf "\001"; left = h }' "$1"
}

# Установка удалась: 3 секунды анимации. Любая клавиша — пропустить. Нет экрана или он мал — ничего не показываем
celebrate() {
    local art=${SELF%/*}/success.txt rows=0 cols=0 w h best=0 i n stop=0 order final
    local -a frames=() seq=()
    ((LIVE && HAS_TTY)) && [[ -r $art ]] || return 0
    read -r rows cols < <(stty size <&3 2>/dev/null) || return 0
    while read -r _ w h; do
        if ((h < rows && w < cols && h > best)); then best=$h; fi
    done < <(grep -E '^size [0-9]+ [0-9]+$' "$art")
    ((best)) || return 0
    mapfile -d $'\001' -t frames < <(art_frames "$art" "$best")
    order=${frames[0]%|*} final=${frames[0]#*|}
    for ((i = 0; i < 6; i++)); do read -ra seq <<<"${seq[*]} $order"; done
    trap 'stop=1' INT
    printf '\n\e[?25l' >&2
    for n in "${seq[@]}"; do
        printf '%s' "${frames[n + 1]}" >&2
        if read -rsn1 -t 0.07 -u 3; then stop=1; fi
        printf '\e[%dA\r' "$best" >&2
        ((!stop)) || break
    done
    printf '%s\e[?25h\n' "${frames[final + 1]}" >&2
    trap on_signal INT
}

# Шапка меню в духе fastfetch: слева знак, справа то, что сейчас на сервере
banner() {
    local i os n ink clients="0 из 2" vless="не установлен" subs="выключены"
    local -a mark=('▄▄             ▄▄'
                   ' ██           ██ '
                   ' ▀██    ▄    ██▀ '
                   '  ▀██  ███  ██▀  '
                   '   ▀███▀ ▀███▀   '
                   '    ▀▀     ▀▀    ')
    local -a info=() blue=(159 117 81 39 33 32) swatch=(236 242 249 255 25 32 39 81)
    os=$(sed -n 's/^PRETTY_NAME="\{0,1\}\([^"]*\).*/\1/p' /etc/os-release 2>/dev/null || true)
    if [[ $(st VLESS) == 1 ]]; then
        vless="$(tr_name "$(transport)") · $(st DOMAIN)"
        clients="1 из 2"
        [[ -z $(st GUEST_UUID) ]] || clients="2 из 2"
        case "$(st SUB_TOKEN):$(st GUEST_TOKEN)" in
            :) ;;
            :*) subs="второй пользователь" ;;
            *:) subs="владелец" ;;
            *) subs="оба пользователя" ;;
        esac
    fi
    info=("$C_B$C_A${USER:-root}$C_0@$C_B$C_A${HOSTNAME%%.*}$C_0" "WIRED VPN|$WV_VERSION" "Система|$os"
        "VLESS|$vless" "Клиенты|$clients"
        "mieru|$([[ $(st MIERU) == 1 ]] && echo "порт $(st MIERU_PORT), $(variant_name "$(st MIERU_EXIT)")" || echo "не установлен")"
        "Подписки|$subs")
    say ""
    for i in "${!info[@]}"; do
        ink=$C_A
        if ((COLORS >= 256 && i < ${#blue[@]})); then printf -v ink '\e[38;5;%dm' "${blue[i]}"; fi
        n="${mark[i]:-}                 "
        printf '  %s%s%s   ' "$ink" "${n:0:17}" "$C_0" >&2
        if [[ ${info[i]} == *"|"* ]]; then fact "${info[i]%%|*}" "${info[i]#*|}"; else printf ' %s\n' "${info[i]}" >&2; fi
    done
    if ((COLORS >= 256)); then
        printf '%23s' "" >&2
        for i in "${swatch[@]}"; do printf '\e[38;5;%dm███' "$i" >&2; done
        printf '%s\n' "$C_0" >&2
    fi
    say ""
}

# ---------- откат ----------
tx_begin() {
    TX_DIR="$BACKUPS/$(date +%Y%m%d-%H%M%S)-$1"
    [[ ! -e $TX_DIR ]] || TX_DIR+="-$$"
    mkdir -p "$TX_DIR/files"
    : >"$TX_DIR/absent"
    : >"$TX_DIR/present"
    TX_PATHS=()
    TX_UNDO=()
    tx_save "$STATE"
    log "backup dir $TX_DIR"
}

# Запомнить файл перед изменением (или то, что его не было)
tx_save() {
    local p q
    [[ -n $TX_DIR ]] || return 0
    for p in "$@"; do
        for q in "${TX_PATHS[@]:-}"; do [[ $q != "$p" ]] || continue 2; done
        TX_PATHS+=("$p")
        if [[ -e $p || -L $p ]]; then
            mkdir -p "$TX_DIR/files${p%/*}"
            cp -a -- "$p" "$TX_DIR/files$p"
            printf '%s\n' "$p" >>"$TX_DIR/present"
        else printf '%s\n' "$p" >>"$TX_DIR/absent"; fi
    done
}

tx_undo() { TX_UNDO+=("$1"); }

tx_rollback() {
    [[ -n $TX_DIR && $BASHPID == "$$" ]] || return 0
    local d=$TX_DIR p i
    TX_DIR=""
    trap - ERR INT TERM HUP
    set +e
    say ""
    step "Возвращаю всё, как было"
    while IFS= read -r p; do [[ -n $p ]] && rm -f -- "$p"; done <"$d/absent"
    # Каждый файл отдельно: копировать папку целиком нельзя — поменяются права у / и /etc
    while IFS= read -r p; do
        [[ -n $p ]] || continue
        mkdir -p "${p%/*}"
        rm -f -- "$p"
        cp -a -- "$d/files$p" "$p" 2>>"$LOG" || bad "не вернулся файл $p, копия: $d/files$p"
    done <"$d/present"
    for ((i = ${#TX_UNDO[@]} - 1; i >= 0; i--)); do
        log "undo ${TX_UNDO[i]}"
        ${TX_UNDO[i]} >>"$LOG" 2>&1
    done
    ok "Откат выполнен. Копии файлов: $d"
}

tx_commit() {
    TX_DIR=""
    TX_UNDO=()
    # Храним 15 последних резервных копий
    local old
    while IFS= read -r old; do rm -rf -- "${BACKUPS:?}/$old"; done \
        < <(find "$BACKUPS" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort -r | tail -n +16)
}

die() {
    err "$*"
    [[ $BASHPID == "$$" ]] && tx_rollback
    exit 1
}

on_err() {
    local rc=$1 line=$2
    trap - ERR
    if [[ $BASHPID == "$$" ]]; then
        err "сбой на строке $line (код $rc). Подробности: $LOG"
        tx_rollback
    fi
    exit "$rc"
}

on_signal() {
    trap - ERR INT TERM HUP
    candy_stop
    err "прервано"
    tx_rollback
    exit 130
}

# Итог каждой установки — в журнал. Без терминала ещё и на экран: его видно в журнале cloud-init или панели
on_exit() {
    local rc=$?
    [[ -f $LOG ]] || return 0
    log "=== $CMD: конец, код $rc"
    ((HAS_TTY)) || say "WIRED VPN, $CMD: $( ((rc)) && echo "не выполнено" || echo "выполнено"), код $rc. Журнал: $LOG"
    return 0
}

# Выполнить команду, вывод — в журнал; при ошибке показать хвост журнала
run() {
    log "+ $*"
    local rc=0
    candy_start
    "$@" >>"$LOG" 2>&1 || rc=$?
    candy_stop
    if ((rc)); then
        err "не выполнилось: $*"
        tail -n 12 "$LOG" | sed 's/^/    /' >&2
    fi
    return "$rc"
}

# out_has РЕГЭКСП команда... — есть ли такая строка в выводе команды
out_has() {
    local re=$1 o
    shift
    o=$("$@" 2>/dev/null) || true
    grep -Eiq -- "$re" <<<"$o"
}

# ---------- состояние ----------
state_load() {
    local line
    ST=()
    [[ -f $STATE ]] || return 0
    while IFS= read -r line; do
        if [[ $line =~ ^([A-Z0-9_]+)=(.*)$ ]]; then ST[${BASH_REMATCH[1]}]=${BASH_REMATCH[2]}; fi
    done <"$STATE"
}

state_save() {
    local k
    {
        echo "# WIRED VPN: состояние установки. Здесь секреты — никому не показывайте."
        for k in "${!ST[@]}"; do printf '%s=%s\n' "$k" "${ST[$k]}"; done | sort
    } >"$STATE.new"
    chmod 600 "$STATE.new"
    mv -f "$STATE.new" "$STATE"
}

st() { printf '%s' "${ST[$1]:-${2:-}}"; }

# ---------- проверки значений ----------
is_domain() { [[ ${#1} -le 253 && $1 =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{0,61}[a-z0-9]$ ]]; }
is_email()  { [[ $1 == "-" || $1 =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]]; }
is_url()    { [[ $1 =~ ^https?://[A-Za-z0-9._~:/?%=\&+-]+$ ]]; }
is_port()   { [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && ((10#$1 <= 65535)); }
is_ipv4() {
    [[ $1 =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    local o
    for o in "${BASH_REMATCH[@]:1}"; do ((10#$o <= 255)) || return 1; done
}
is_private_ip() { [[ $1 =~ ^(10\.|127\.|192\.168\.|169\.254\.|172\.(1[6-9]|2[0-9]|3[01])\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.) ]]; }
is_cert_method() { [[ $1 == http || $1 == dns ]]; }
is_transport()   { [[ $1 == ws || $1 == xhttp || $1 == grpc ]]; }
is_site()        { [[ $1 == page || $1 == redirect ]]; }
is_exit_vless()  { [[ $1 == direct || $1 == ip2 ]]; }
is_exit_mieru()  { [[ $1 == direct || $1 == warp || $1 == ip2 ]]; }
is_variant()     { [[ $1 == [123] ]]; }

# ---------- вопросы ----------
open_tty() {
    HAS_TTY=1
    if [[ -t 0 ]]; then exec 3<&0
    elif { : </dev/tty; } 2>/dev/null; then exec 3</dev/tty
    else HAS_TTY=0; exec 3</dev/null; fi
    # Панель может держать ввод открытым и молчать. apt и другие программы не должны ждать из него ответа
    exec </dev/null
}

# ask ПЕРЕМЕННАЯ "вопрос" "значение по умолчанию" проверка
ask() {
    local -n _ask_out=$1
    local _ask_q=$2 _ask_def=$3 _ask_check=$4 _ask_a
    if [[ -n $_ask_out ]]; then
        "$_ask_check" "$_ask_out" || die "неправильное значение «$_ask_out» ($_ask_q)"
        return 0
    fi
    if ((YES)); then
        [[ -n $_ask_def ]] || die "нужен параметр: $_ask_q. Список параметров: wired-vpn help"
        _ask_out=$_ask_def
        return 0
    fi
    while :; do
        printf '%s::%s %s%s: ' "$C_B$C_A" "$C_0" "$_ask_q" "${_ask_def:+ ${C_M}[$_ask_def]$C_0}" >&2
        IFS= read -r _ask_a <&3 || die "ввод прерван"
        _ask_a=${_ask_a//[[:space:]]/}
        # Домен часто вставляют из адресной строки: https://VPN.example.com/
        if [[ $_ask_check == is_domain ]]; then _ask_a=${_ask_a,,}; _ask_a=${_ask_a#http*://}; _ask_a=${_ask_a%%/*}; fi
        _ask_a=${_ask_a:-$_ask_def}
        if [[ -n $_ask_a ]] && "$_ask_check" "$_ask_a"; then _ask_out=$_ask_a; return 0; fi
        warn "Не подходит. Попробуйте ещё раз."
    done
}

# confirm "вопрос" y|n  — в режиме --yes берёт ответ по умолчанию
confirm() {
    local a def=${2:-n}
    if ((YES)); then [[ $def == y ]]; return; fi
    printf '%s::%s %s %s[%s]%s: ' "$C_B$C_A" "$C_0" "$1" "$C_M" "$([[ $def == y ]] && echo 'Y/n' || echo 'y/N')" "$C_0" >&2
    IFS= read -r a <&3 || return 1
    case ${a:-$def} in y | Y | yes | д | Д | да | Да | ДА) return 0 ;; *) return 1 ;; esac
}

# choose ПЕРЕМЕННАЯ "заголовок" "значение по умолчанию" проверка "значение|подпись" ...
# Показывает нумерованный список и возвращает выбранное значение.
choose() {
    local -n _ch_out=$1
    local _ch_q=$2 _ch_def=$3 _ch_check=$4
    shift 4
    local -a _ch_vals=() _ch_labels=()
    local _ch_item _ch_i _ch_a _ch_defnum=1
    for _ch_item in "$@"; do
        _ch_vals+=("${_ch_item%%|*}")
        _ch_labels+=("${_ch_item#*|}")
    done
    if [[ -n $_ch_out ]]; then
        "$_ch_check" "$_ch_out" || die "неправильное значение «$_ch_out» ($_ch_q)"
        return 0
    fi
    for _ch_i in "${!_ch_vals[@]}"; do
        [[ ${_ch_vals[$_ch_i]} == "$_ch_def" ]] && _ch_defnum=$((_ch_i + 1))
    done
    if ((YES)); then
        [[ -n $_ch_def ]] || die "нужен параметр: $_ch_q. Список параметров: wired-vpn help"
        _ch_out=$_ch_def
        return 0
    fi
    title "$_ch_q"
    for _ch_i in "${!_ch_vals[@]}"; do item "$((_ch_i + 1))" "${_ch_labels[$_ch_i]}"; done
    while :; do
        printf '%s::%s Выберите цифру %s[%s]%s: ' "$C_B$C_A" "$C_0" "$C_M" "$_ch_defnum" "$C_0" >&2
        IFS= read -r _ch_a <&3 || die "ввод прерван"
        _ch_a=${_ch_a//[[:space:]]/}
        if [[ -z $_ch_a ]]; then _ch_out=${_ch_vals[$((_ch_defnum - 1))]}; return 0; fi
        if [[ $_ch_a =~ ^[0-9]+$ ]] && ((_ch_a >= 1 && _ch_a <= ${#_ch_vals[@]})); then
            _ch_out=${_ch_vals[$((_ch_a - 1))]}
            return 0
        fi
        for _ch_i in "${!_ch_vals[@]}"; do
            if [[ $_ch_a == "${_ch_vals[$_ch_i]}" ]]; then _ch_out=$_ch_a; return 0; fi
        done
        warn "Нет такого варианта. Введите число от 1 до ${#_ch_vals[@]}."
    done
}

# ---------- система ----------
need_root() { ((EUID == 0)) || { err "запустите от root: sudo wired-vpn"; exit 1; }; }

detect_os() {
    [[ -r /etc/os-release ]] || die "не понимаю, что это за система"
    local ID="" VERSION_ID="" VERSION_CODENAME="" PRETTY_NAME=""
    # shellcheck disable=SC1091
    . /etc/os-release
    OS_CODENAME=$VERSION_CODENAME
    case $ID in
        ubuntu) dpkg --compare-versions "$VERSION_ID" ge 22.04 || die "нужна Ubuntu 22.04 или новее, а здесь $PRETTY_NAME" ;;
        debian) dpkg --compare-versions "${VERSION_ID:-99}" ge 12 || die "нужен Debian 12 или новее, а здесь $PRETTY_NAME" ;;
        *) die "поддерживаются Ubuntu и Debian, а здесь ${PRETTY_NAME:-неизвестная система}" ;;
    esac
    ARCH=$(dpkg --print-architecture)
    case $ARCH in amd64 | arm64) ;; *) die "процессор $ARCH не поддерживается (нужен amd64 или arm64)" ;; esac
    [[ -d /run/systemd/system ]] || die "нужен systemd"
}

pkg_installed() { [[ $(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null) == installed ]]; }

# Сразу после первого запуска сервера apt занят автообновлением. DPkg::Lock::Timeout ждёт только dpkg,
# а «apt-get update» при занятом замке падает сразу, поэтому ждём сами
apt_update() {
    local end=$((SECONDS + 300)) tries=3 told=0 out
    while :; do
        candy_start
        if out=$(apt-get -o APT::Update::Error-Mode=any update 2>&1); then candy_stop; log "ok apt-get update"; return 0; fi
        candy_stop
        printf '%s\n' "$out" >>"$LOG"
        if [[ $out == *"Could not get lock"* ]] && ((SECONDS < end)); then
            if ((!told)); then told=1; warn "apt занят другой программой (обычно автообновление) — жду до 5 минут"; fi
        elif ((--tries <= 0)); then break; fi
        sleep 2
    done
    run apt-get update # не отвечает чужой репозиторий — это не всегда мешает
}

apt_install() {
    local p miss=()
    for p in "$@"; do pkg_installed "$p" || miss+=("$p"); done
    ((${#miss[@]})) || return 0
    step "Ставлю пакеты: ${miss[*]}"
    apt_update
    run env DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l \
        apt-get -o DPkg::Lock::Timeout=300 -o Dpkg::Options::=--force-confold install -y --no-install-recommends "${miss[@]}"
}

# fetch ИМЯ SHA256 URL КУДА — скачать и проверить сумму (готовый файл можно положить в $WIRED_CACHE)
fetch() {
    local name=$1 sha=$2 url=$3 dst=$4 cached="${WIRED_CACHE:-/nonexistent}/$1"
    if [[ -f $cached ]] && sha256sum -c --status <<<"$sha  $cached"; then
        cp -- "$cached" "$dst"
        return 0
    fi
    run curl -fsSL --proto '=https' --tlsv1.2 --retry 3 --connect-timeout 15 -o "$dst.part" "$url"
    if ! sha256sum -c --status <<<"$sha  $dst.part"; then
        rm -f "$dst.part"
        die "контрольная сумма $name не совпала — файл не использую"
    fi
    mv -f "$dst.part" "$dst"
}

# Кто слушает порт: port_owner t|u 443 → имена процессов
port_owner() {
    ss -H -ln"$1"p "sport = :$2" 2>/dev/null | grep -o '(("[^"]*"' | tr -d '("' | sort -u | paste -sd, - || true
}

wait_port() { # t|u порт секунд
    local i
    for ((i = 0; i < $3 * 5; i++)); do
        [[ -z $(ss -H -ln"$1" "sport = :$2" 2>/dev/null) ]] || return 0
        sleep 0.2
    done
    return 1
}

public_ip() { # [локальный адрес] → адрес, который видят сайты
    local u ip
    for u in $IP_ECHO; do
        ip=$(curl -4 -fsS -m 8 ${1:+--interface "$1"} "$u" 2>>"$LOG" | tr -d '[:space:]') || continue
        if is_ipv4 "$ip"; then printf '%s' "$ip"; return 0; fi
    done
    return 1
}

# Сразу после смены маршрутов связь появляется не мгновенно — пробуем до 30 секунд
public_ip_wait() {
    local end=$((SECONDS + 30))
    while ! public_ip "$@"; do
        ((SECONDS < end)) || return 1
        sleep 1
    done
}

has_addr() { out_has " ${1//./\\.}/" ip -4 -o addr show; }

route_src() { ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n1 || true; }

# Главный адрес сервера: тот, к которому подключается SSH, иначе — адрес маршрута по умолчанию
default_entry_ip() {
    local a=""
    if [[ -n $(st ENTRY_LOCAL) ]]; then st ENTRY_LOCAL; return 0; fi
    # shellcheck disable=SC2034
    [[ -z ${SSH_CONNECTION:-} ]] || read -r _ _ a _ <<<"$SSH_CONNECTION"
    if [[ -n $a ]] && is_ipv4 "$a" && has_addr "$a"; then printf '%s' "$a"; return 0; fi
    route_src
}

sync_time() {
    [[ $(timedatectl show -p NTPSynchronized --value 2>/dev/null) == yes ]] && { ok "Часы синхронизированы"; return 0; }
    timedatectl set-ntp true >>"$LOG" 2>&1 || true
    warn "Часы ещё не синхронизированы. Для mieru разница больше 4 минут = нет связи. Проверьте позже: timedatectl"
}

# ---------- firewall: только если ufw уже включён; сам ufw никогда не включаем ----------
fw_active() { command -v ufw >/dev/null && out_has '^Status: active' ufw status; }

fw_allow() {
    local r out
    fw_active || return 0
    for r in "$@"; do
        out=$(ufw allow "$r" comment wired-vpn 2>&1) || die "ufw не принял правило $r: $out"
        log "ufw $r: $out"
        if [[ $out == *"Rule added"* ]]; then
            ST[UFW_RULES]="$(st UFW_RULES) $r"
            tx_undo "ufw delete allow $r"
            ok "ufw: открыт порт $r"
        fi
    done
}

fw_revoke() {
    local r keep=""
    for r in $(st UFW_RULES); do
        if [[ " $* " == *" $r "* ]]; then ufw delete allow "$r" >>"$LOG" 2>&1 || true; else keep+=" $r"; fi
    done
    ST[UFW_RULES]=${keep# }
}

fw_note() {
    if fw_active; then return 0; fi
    if out_has '^-P INPUT DROP|-j (DROP|REJECT)' iptables -S INPUT; then
        warn "На сервере свой firewall (не ufw). Откройте в нём: $*"
    fi
    note "Если у провайдера есть firewall в панели, откройте там: $*"
}

# ---------- адреса метаданных ----------
# Одних правил в mita и Xray мало: имя сайта может указывать на такой адрес, а UDP mita не проверяет.
# Поэтому запрет ставит ещё и ядро, отдельно для каждой службы. Сам сервер эти адреса видит, как раньше
guard_file() { printf '/etc/systemd/system/%s.service.d/wired-vpn.conf' "$1"; }

# В некоторых облаках по закрытому адресу работает DNS. Тогда даём службам другой
dns_in_meta() { grep -Eq '^nameserver[[:space:]]+(169\.254\.|100\.100\.100\.200)' /etc/resolv.conf 2>/dev/null; }
guard_dns() { if dns_in_meta && put "$ETC/resolv.conf" 0644 root:root <<<$'nameserver 1.1.1.1\nnameserver 8.8.8.8'; then :; fi; }

render_guard() {
    echo "IPAddressDeny=$META_NETS"
    if dns_in_meta; then echo "BindReadOnlyPaths=$ETC/resolv.conf:/etc/resolv.conf"; fi
}

guard() { # служба → 0, если настройка изменилась и службу надо перезапустить
    guard_dns
    put "$(guard_file "$1")" 0644 root:root < <(printf '# Создано WIRED VPN: клиентам закрыты метаданные провайдера\n[Service]\n'; render_guard) || return 1
    run systemctl daemon-reload || die "systemd не принял настройку службы $1"
}

guard_remove() { # служба
    rm -f "$(guard_file "$1")"
    guard_clean
}

guard_clean() {
    rmdir /etc/systemd/system/{mita,warp-svc}.service.d 2>/dev/null || true
    systemctl daemon-reload
}

# Заходим в группу работающей службы и пробуем отправить пакет: ядро должно отказать
meta_closed() { # служба
    local cg
    cg=$(systemctl show -p ControlGroup --value "$1" 2>/dev/null) || return 1
    [[ -n $cg && -w /sys/fs/cgroup$cg/cgroup.procs ]] || return 1
    # shellcheck disable=SC2016
    bash -c 'echo $$ >"/sys/fs/cgroup$1/cgroup.procs" && ! echo x >/dev/udp/169.254.169.254/9' _ "$cg" 2>/dev/null
}

check_meta() { # службы...
    local s
    for s in "$@"; do
        if ! meta_closed "$s"; then
            warn "Метаданные провайдера (169.254.169.254) закрыты не полностью: ядро сервера не поддерживает фильтр для службы $s"
            return 0
        fi
    done
    ok "Метаданные провайдера (169.254.169.254) закрыты для клиентов"
}

# ---------- Xray ----------
ensure_dirs() {
    getent passwd "$RUN_USER" >/dev/null || run useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$RUN_USER"
    install -d -m 0750 -o root -g "$RUN_USER" "$ETC"
    install -d -m 0700 "$CLIENT" "$BACKUPS"
    install -d -m 0755 "$LIB" "$LIB/bin"
}

resync_xray() {
    systemctl daemon-reload
    if [[ -f $XRAY_UNIT ]]; then systemctl restart wired-xray; else systemctl stop wired-xray; fi
}

install_xray_bin() {
    XRAY_BIN=$LIB/bin/xray-$XRAY_VERSION
    [[ -x $XRAY_BIN ]] && return 0
    step "Скачиваю Xray $XRAY_VERSION"
    local sha=$XRAY_SHA_AMD64 file=Xray-linux-64.zip tmp
    [[ $ARCH == amd64 ]] || { sha=$XRAY_SHA_ARM64; file=Xray-linux-arm64-v8a.zip; }
    tmp=$(mktemp -d)
    fetch "$file" "$sha" "https://github.com/XTLS/Xray-core/releases/download/v$XRAY_VERSION/$file" "$tmp/x.zip"
    run unzip -oq "$tmp/x.zip" xray -d "$tmp"
    install -m 0755 "$tmp/xray" "$XRAY_BIN"
    rm -rf "$tmp"
}

# ---------- способ передачи VLESS ----------
# Работает один, выбранный. Порт и секрет у каждого свои и после смены остаются в state.env: вернётесь к прежнему
# способу — снова заработает прежняя ссылка
transport()    { st TRANSPORT ws; } # до 0.2.4 был только WebSocket
tr_name()      { case $1 in xhttp) echo XHTTP ;; grpc) echo gRPC ;; *) echo WebSocket ;; esac; }
tr_port_key()  { case $1 in xhttp) echo XHTTP_PORT ;; grpc) echo GRPC_PORT ;; *) echo XRAY_PORT ;; esac; }
tr_key()       { case $1 in xhttp) echo XHTTP_PATH ;; grpc) echo GRPC_SERVICE ;; *) echo WS_PATH ;; esac; }
tr_port()      { st "$(tr_port_key "$1")"; }
tr_secret()    { st "$(tr_key "$1")"; } # путь, а у gRPC — имя службы без «/»
tr_new()       { # новый секрет
    local r
    r=$(openssl rand -hex 10)
    case $1 in xhttp) echo "/xhttp-$r" ;; grpc) echo "$r" ;; *) echo "/$r" ;; esac
}

free_port() { # с какого искать → свободный и не занятый другим способом
    local p=$1
    while [[ " $(st XRAY_PORT 10000) $(st XHTTP_PORT) $(st GRPC_PORT) $(st MIERU_PORT) $(st WARP_PORT) " == *" $p "* || -n $(port_owner t "$p") ]]; do p=$((p + 1)); done
    echo "$p"
}

tr_port_default() { # способ
    local p
    p=$(tr_port "$1")
    case $1 in xhttp) p=${p:-$(free_port 10001)} ;; grpc) p=${p:-$(free_port 10002)} ;; *) p=${p:-10000} ;; esac
    echo "$p"
}

# nginx до 1.19 (в Ubuntu 22.04 — 1.18) обрывает короткие соединения gRPC: «upstream sent frame for closed stream».
# Сайты открывались бы через раз. Версия ещё неизвестна — проверим снова, когда nginx установится
grpc_fits() {
    local v
    v=$(nginx_version)
    [[ ! $v =~ ^[0-9] ]] || dpkg --compare-versions "$v" ge 1.20
}
grpc_refuse() { die "для gRPC нужен nginx от 1.20, а в этой системе $(nginx_version): он обрывает такие соединения. Возьмите --transport xhttp или ws, либо сервер с Ubuntu 24.04 или Debian 12"; }

choose_transport() { # → O_TRANSPORT
    local -a grpc=("grpc|gRPC — одно соединение HTTP/2. Сначала включите в Cloudflare: Network → gRPC")
    if ! grpc_fits; then
        [[ $O_TRANSPORT != grpc ]] || grpc_refuse
        grpc=()
    fi
    choose O_TRANSPORT "Как передавать VLESS через Cloudflare?" "$(transport)" is_transport \
        "ws|WebSocket — основной вариант для Clash и других клиентов с VLESS + WS" \
        "xhttp|XHTTP — обычные запросы к сайту. Нужен свежий клиент: Clash Verge Rev от 2.5.0 или v2rayN" "${grpc[@]}"
}

render_xray() { # порт uuid секрет sendThrough [способ домен]
    local through="" tr=${5:-ws} net guest=""
    if [[ -n ${ST[GUEST_UUID]:-} ]]; then
        printf -v guest ', { "id": "%s" }' "${ST[GUEST_UUID]}"
    fi
    [[ -z ${4:-} ]] || through=$'\n      "sendThrough": "'$4'",'
    case $tr in
        xhttp) net='"xhttpSettings": { "host": "'$6'", "path": "'$3'", "mode": "auto" }' ;;
        grpc) net='"grpcSettings": { "serviceName": "'$3'" }' ;;
        *) net='"wsSettings": { "path": "'$3'" }' ;;
    esac
    cat <<EOF
{
  "log": { "loglevel": "warning", "access": "none" },
  "inbounds": [
    {
      "tag": "vless-$tr",
      "listen": "127.0.0.1",
      "port": $1,
      "protocol": "vless",
      "settings": { "clients": [{ "id": "$2" }$guest], "decryption": "none" },
      "streamSettings": { "network": "$tr", "security": "none", $net }
    }
  ],
  "outbounds": [
    {
      "tag": "direct",
      "protocol": "freedom",$through
      "streamSettings": { "sockopt": { "domainStrategy": "ForceIPv4" } }
    },
    { "tag": "block", "protocol": "blackhole" }
  ],
  "routing": {
    "domainStrategy": "AsIs",
    "rules": [
      {
        "type": "field",
        "ip": [
          "0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16",
          "172.16.0.0/12", "192.168.0.0/16", "224.0.0.0/3", "::/0"
        ],
        "outboundTag": "block"
      }
    ]
  }
}
EOF
}

render_xray_unit() {
    cat <<EOF
[Unit]
Description=WIRED VPN: Xray VLESS (127.0.0.1)
After=network-online.target nss-lookup.target
Wants=network-online.target

[Service]
User=$RUN_USER
Group=$RUN_USER
ExecStart=$XRAY_BIN run -c $XRAY_JSON
Restart=on-failure
RestartSec=3
LimitNOFILE=65535
NoNewPrivileges=true
CapabilityBoundingSet=
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
PrivateDevices=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictSUIDSGID=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
$(render_guard)

[Install]
WantedBy=multi-user.target
EOF
}

# put ФАЙЛ ПРАВА ВЛАДЕЛЕЦ:ГРУППА <содержимое — вернёт 0, если файл изменился
put() {
    local dst=$1 tmp
    tmp=$(mktemp)
    cat >"$tmp"
    if [[ -f $dst ]] && cmp -s "$tmp" "$dst"; then rm -f "$tmp"; return 1; fi
    tx_save "$dst"
    install -D -m "$2" -o "${3%%:*}" -g "${3##*:}" "$tmp" "$dst" || die "не записался файл $dst (место на диске?)"
    rm -f "$tmp"
}

setup_xray() { # порт uuid секрет sendThrough способ домен
    install_xray_bin
    local tmp changed=0
    tmp=$(mktemp -d)
    render_xray "$@" >"$tmp/xray.json"
    run "$XRAY_BIN" run -test -c "$tmp/xray.json" || { rm -rf "$tmp"; die "Xray не принял конфиг"; }
    tx_save "$XRAY_WANTS"
    tx_undo resync_xray
    guard_dns
    if put "$XRAY_JSON" 0640 "root:$RUN_USER" <"$tmp/xray.json"; then changed=1; fi
    if render_xray_unit | put "$XRAY_UNIT" 0644 root:root; then changed=1; run systemctl daemon-reload; fi
    rm -rf "$tmp"
    run systemctl enable wired-xray
    if ((changed)) || ! systemctl is-active -q wired-xray; then run systemctl restart wired-xray; fi
    wait_port t "$1" 10 || { journalctl -u wired-xray -n 10 --no-pager >&2 || true; die "Xray не запустился"; }
    ok "Xray работает на 127.0.0.1:$1 ($(tr_name "$5"))"
    check_meta wired-xray
}

# ---------- сайт-заглушка ----------
# До 0.2.2 была только переадресация: адрес в настройках есть, а выбора ещё нет. Её и оставляем
site_mode() { st SITE "$([[ -n $(st DECOY) ]] && echo redirect || echo page)"; }
site_url()  { [[ $(site_mode) == page ]] || st DECOY; } # пусто — свой сайт

choose_site() { # → O_SITE и O_DECOY
    if [[ -n $O_DECOY ]]; then
        [[ $O_SITE != page ]] || die "--decoy — это адрес для переадресации. Уберите его или укажите --site redirect"
        O_SITE=${O_SITE:-redirect}
    fi
    [[ -n $O_SITE ]] || ((YES)) || note "Дальше — что увидит посторонний, если откроет домен в браузере. На работу VPN это не влияет"
    choose O_SITE "Чем прикрыть домен?" "$(site_mode)" is_site \
        "page|Простой сайт — установщик создаст 6-8 страниц, домен выглядит обычным сайтом" \
        "redirect|Переадресация — посетитель попадёт на другой сайт, например в Википедию"
    [[ $O_SITE == page ]] || ask O_DECOY "Куда переадресовать посторонних" "$(st DECOY https://www.wikipedia.org/)" is_url
}

rnd() { shuf -i "$1-$2" -n 1; }
any() { shift $((RANDOM % $#)); REPLY=$1; } # один из параметров → $REPLY

# Вид, цвета и тексты случайные, а не вычислены из домена: код открыт, и сайт любого домена можно было бы
# посчитать заранее и сравнить. Слов про VPN здесь быть не должно, это проверяет tests/run.sh.
# «@ » заголовок, «= » описание, «## » подзаголовок, «- » и «+ » списки, остальное — абзацы.
# {а|б} — один из вариантов, строка с «? » есть не всегда, [author] — имя хозяина сайта
site_text() { # вид — все статьи этого вида, about-вид — страница «О сайте»
    case $1 in
        blog) cat <<'EOF' ;;
@ {Rye bread, third attempt|The third loaf of rye bread|Rye bread, finally}
= {Less water, a longer rest and a much hotter oven.|What changed between a brick and a loaf.}
{The first loaf was a brick. The second was a slightly softer brick.|The first two loaves went to the birds, and even they were in no hurry.} {This weekend I tried again|On Sunday I tried once more} and changed only three things, so that I would know what helped.
## What I changed
- {Less water: 380 g for 500 g of flour|50 g less water than the recipe asks for}
- {A whole night in the fridge|A night in the fridge instead of two hours on the table}
- {Ten minutes at 250 degrees before turning the oven down|A much hotter oven for the first ten minutes}
{The dough was still sticky, but it kept its shape.|It was the first dough I could move without a scraper and some bad words.} I {baked it in an old cast iron pot|used a heavy pot with a lid}, took the lid off {after half an hour|for the last fifteen minutes} and {waited|tried not to open the oven door}.
? {The hard part is not cutting it while it is warm.|Everyone says to wait until the next day before cutting it.} {I lasted two hours.|I managed until the evening.}
{The crust is good, the middle is a little dense, and it keeps for five days.|It is not a bakery loaf, but it is bread, and there is none left.} {Next time I will add caraway.|Next time I will do exactly the same, to see if it was luck.}
@ {Sorting old photos|Eleven thousand photos|An evening with old photos}
= {How one huge folder became something I can use.|One folder per year turned out to be enough.}
{There were eleven thousand pictures in one folder called New.|All my pictures lived in one folder, and many of them were there twice.} {I had been putting this off for years.|It took a rainy weekend and a lot of tea.}
{First I tried to sort them by event. After an hour I had forty folders and no idea where to put a picture of a sandwich.|My first plan had folders by month, place and person. It lasted about an hour.} {Then I did the simplest thing|So I gave up and went simpler}: one folder per year and nothing inside it.
## {What I deleted|What went away}
- {Screenshots, almost all of them|Screenshots of maps and old tickets}
- {Seven versions of the same sunset|Every sunset except one}
- {Photos of documents I no longer need|Pictures of parking places}
? {I kept the blurry ones with people in them.|Blurry pictures of people stayed.} {A sharp photo of a wall is worth less than a bad photo of my grandmother.|They are usually the best ones.}
{About four thousand are left.|Less than half is left.} {I printed twenty and put them in a real album.|I chose twelve of them for a calendar.} {That was the best part of the whole job.|It is the only part I would happily do again.}
@ {The phone sleeps in the kitchen|A month without a phone by the bed|An alarm clock for nine euros}
= {A small change that worked better than I expected.|Notes after a month with a real alarm clock.}
{I used to read the news in bed and then wonder why I could not sleep.|Every evening ended with one more article, and then another one.} {Four weeks ago|At the start of last month} I bought {the cheapest alarm clock in the shop|a plain alarm clock with two hands} and left the phone to charge in the kitchen.
{The first week was strange. I kept reaching for something that was not there.|For the first few days I felt I was missing something. I was not.} {By the second week I was reading a book instead.|Then a book moved to the bedside table and stayed there.}
## {What I noticed|After a month}
- {I fall asleep faster, probably by half an hour|The light goes out about half an hour earlier}
- {Mornings are quieter|The first ten minutes of the day belong to me}
- {The clock ticks. It took three nights to stop hearing it|The clock ticks, and a folded towel under it helps}
? {Two people tried to call me late in the evening. Both of them wrote in the morning, and nothing was urgent.|Nobody has complained about slow answers yet.}
{I am keeping it.|The clock stays.} {The phone does not seem to mind.|The kitchen is a good place for a phone.}
@ {It was the floor|Fixing a wobbly table|The wobbly table}
= {Two evenings, four felt pads and one piece of cork.|I repaired the wrong thing first.}
{Our kitchen table has been moving since the day we bought it.|For two years we kept a folded piece of paper under one leg of the kitchen table.} {Every cup of soup was a small adventure.|Guests always noticed it before I could warn them.}
{I turned it over, tightened every screw and glued one joint that did not need glue.|I took all four legs off, cleaned the threads and put them back.} {Then I put it back in the same place, and it wobbled in exactly the same way.|It looked very solid upside down. It wobbled the moment I turned it over.}
{A spirit level explained everything.|Then I borrowed a spirit level.} {The table was fine. The floor drops by four millimetres near the window.|The legs were equal. One floor tile was not.}
## The repair
+ {Find the leg that hangs in the air|Push each corner and find the short side}
+ {Slide paper under it until the table stands still|Add sheets of paper until it stops moving}
+ {Measure the paper and cut a piece of cork of the same thickness|Cut a piece of cork as thick as the paper}
+ {Glue the cork to the leg|Fix the cork with a drop of wood glue}
{It cost nothing and has held for a month.|Total cost: one wine cork.} {I did not tell anyone about the screws.|The lesson is probably to check the floor first.}
@ {The long way home|Walking home from work|Forty minutes on foot}
= {I stopped taking the bus in the evening.|What there is to see between the office and my door.}
{The bus takes fifteen minutes. Walking takes forty.|By bus it is six stops. On foot it is a little under four kilometres.} {In spring I started walking home twice a week, and now it is most evenings.|I began because of a strike and did not go back when it was over.}
{There are three possible ways, and the longest one follows the river.|The best route goes through the park and past the old printing house.} {I like the part where the street lamps come on.|In the evening the bakery by the bridge sells what is left for half the price.}
## {Things I have learned|A few practical notes}
- {Good shoes matter more than a good coat|Leave a second pair of shoes at work}
- {A small umbrella is always in the wrong bag|Rain is only unpleasant for the first five minutes}
- {Without headphones it feels shorter|Some days need music and some days do not}
? {I also know every cat on the way now. There are five, and one of them expects a greeting.|I have started to recognise people who walk the other way at the same time. We nod.}
{I arrive a little tired and in a much better mood.|By the time I get home, work is over in my head as well.} {That is worth twenty-five minutes.|The bus cannot do that.}
@ {Tomatoes on a balcony|What the tomatoes taught me|Six tomato plants}
= {One summer, six pots and a modest harvest.|Mostly about water, and a little about patience.}
{In April six small plants stood on the windowsill and looked harmless.|I bought six seedlings because four looked lonely.} {By July I could not open the balcony door completely.|In July they were taller than me.}
{My first mistake was the pots. Five litres is not enough for anything that wants to be two metres tall.|I started with pots that were far too small and had to move everything in June.} {The second was watering a little every day instead of properly every other day.|Then I watered the leaves, which they do not like at all.}
## {For next year|Notes for next summer}
- {Three plants, not six|Fewer plants and bigger pots}
- {Sticks from the first day, not when they fall over|Tie them up before they need it}
- {Water in the morning, straight to the soil|Water the soil, never the leaves}
? {The basil next to them did well without any help at all.|The peppers I planted next to them produced exactly one pepper.}
{We picked about four kilos in the end.|The harvest was three bowls and one very good salad.} {The shop is cheaper, but the shop does not smell like that.|Nobody would call it efficient, and I am already looking at seeds.}
@ {Back to the library|A library card again|Getting a library card}
= {It took ten minutes and I should have done it years ago.|Free books, a warm room and a very patient librarian.}
{The last time I had a library card I was twelve.|I had walked past the library for four years without going in.} {Last week I went in to escape the rain and came out with three books.|Then I needed one old cookbook that no shop had, and they did.}
{Signing up took ten minutes and one document.|The form has five lines.} {The librarian asked what I liked and then found something else, which was better.|I was told that nobody has ever read the whole gardening section, and that I was welcome to try.}
## {What surprised me|Good to know}
- {You can return books in any branch|There is a box for returns outside, open all night}
- {They lend board games as well|Magazines can be taken home too, except the newest issue}
- {There is a quiet room with a view of the courtyard|The reading room is open until eight}
? {A date stamped in a book is a surprisingly good reason to finish it.|Having three weeks per book makes me read more than owning it does.}
{So far I have finished two of the three.|One of the three was dull, and I simply gave it back.} {The third is about lighthouses.|Next on the list: something short.}
EOF
        wiki) cat <<'EOF' ;;
@ {Descaling a kettle|Kettle: removing limescale|How to descale a kettle}
= {Citric acid, half an hour and two rinses.|What to do when white flakes appear in the tea.}
{Hard water leaves a white layer on the bottom of the kettle.|If the kettle got louder and slower, look at the bottom.} {It is harmless, but the kettle needs more time and power to boil.|The layer is not dangerous, it only wastes time and electricity.}
## You need
- {Citric acid, one or two tablespoons per litre of water|Two tablespoons of citric acid}
- {A soft sponge|A bottle brush or a soft sponge}
## Steps
+ {Fill the kettle halfway with water and add the acid|Add the acid to a half full kettle}
+ {Bring it to the boil and switch it off|Boil once}
+ {Leave it for 20 to 30 minutes|Wait half an hour}
+ {Pour it out and wipe the walls with the sponge|Empty the kettle and wipe it inside}
+ {Boil fresh water once and pour it away|Rinse, boil clean water and throw that water out}
? {Vinegar works too, but the kitchen will smell of it until the evening.|Do not use vinegar and citric acid together, one of them is enough.}
{With hard water, repeat every month or two.|Once every two months is enough for most kettles.} {A water filter makes the gap longer.|If the layer is thick, do it twice in a row instead of scraping it.}
@ {Bleeding a radiator|Radiator is cold at the top|Letting air out of a radiator}
= {Cold at the top and warm at the bottom means air.|A five minute job before the heating season.}
{If a radiator is warm at the bottom and cold at the top, there is air inside.|Gurgling in the pipes and a cold upper part are signs of trapped air.} {Do this once every autumn, starting with the lowest floor.|Check every room in October.}
## You need
- {A radiator key|A radiator key or a flat screwdriver, depending on the valve}
- {A cloth and a small bowl|An old towel and a cup}
## Steps
+ {Turn the heating off and wait until the radiator is cool|Switch the heating off and let everything cool down}
+ {Hold the cloth under the valve at the top corner|Put the towel under the valve}
+ {Turn the key slowly to the left, a quarter to half a turn|Open the valve a little, never all the way}
+ {Wait until the hissing stops and water comes out|Let the air out until there is a steady drop of water}
+ {Close the valve and wipe it dry|Close it gently, brass is soft}
{After that, look at the pressure on the boiler and top it up if needed.|Check the boiler pressure at the end. For most houses 1 to 1.5 bar is normal when the system is cold.} {|In a flat with central heating, ask the caretaker first.}
? {The water may be black. That is normal, but it stains, so keep the cloth close.|If the same radiator collects air every month, call a plumber.}
@ {Looking after a wooden board|Cutting boards: washing and oiling|Wooden cutting board care}
= {Never in the dishwasher, oil once a month.|How to keep a board for twenty years.}
{A good board lasts for decades if it stays out of the dishwasher.|Wood does not like two things: long baths and hot air.}
## {Every day|After each use}
- {Wash it by hand with warm water and a little soap|Warm water, a drop of soap, a quick rinse}
- {Wash both sides, or it will bend|Wet both sides, not only the dirty one}
- {Let it dry standing up|Dry it upright, not flat on the table}
## {Once a month|Oiling}
+ {Make sure the board is completely dry|Start with a dry board, best after a night in the rack}
+ {Rub in food grade mineral oil with a cloth|Spread food safe mineral oil with a paper towel}
+ {Leave it overnight and wipe off the rest|Wipe off what is left in the morning}
{Do not use olive or sunflower oil, they turn sticky and start to smell.|Cooking oil is a bad choice, because it goes rancid.} {|For onion smell, rub the board with coarse salt and half a lemon.|Salt and lemon remove most smells.}
? {Deep cuts can be sanded: first 120 grit, then 220, then oil again.|Keep a separate board for raw meat.}
@ {Backing up family photos|Photo backup, the simple way|Where our photos are kept}
= {Three copies, two kinds of storage, one of them somewhere else.|A routine that takes ten minutes a month.}
{Every disk fails one day, and it never picks a good one.|The question is not whether a disk will fail, but whether it matters when it does.} {So we keep three copies of everything that cannot be made again.|That is why the photos live in three places.}
## The three copies
+ {The computer in the living room|The laptop, where new photos arrive}
+ {An external disk in the drawer|An external disk that is plugged in once a month}
+ {A second disk at our parents' house|Another disk, kept at a relative's place}
## Once a month
- {Copy new photos from the phones to the folder of this year|Empty the phones into the folder of the current year}
- {Plug in the disk, copy the folder, unplug it again|Connect the disk, copy, disconnect}
- {Open three random pictures from the copy|Check a few files on the disk, not only the size of the folder}
{The disks change places at every family visit.|We swap the two disks at Christmas and in summer.} {|Label them with a date, or you will mix them up.|A paper label with the date saves a lot of guessing.}
? {A copy that was never opened is only a hope.|Buy the disks in different years, so that they do not get old together.}
@ {Sharpening kitchen knives|Knives: how to sharpen them|Kitchen knives and the whetstone}
= {A 1000 grit stone, a steady angle and ten quiet minutes.|How to use a whetstone without ruining a knife.}
{A dull knife is more dangerous than a sharp one, because it needs force and slips.|If a tomato is crushed instead of cut, it is time.} {Twice a year is enough for a home kitchen.|For us it is every three or four months.}
## You need
- {A whetstone, 1000 grit on one side and 3000 or more on the other|A two sided whetstone}
- {A towel, so that the stone does not move|A damp towel under the stone}
## Steps
+ {Soak the stone in water for ten minutes if its manual says so|Wet the stone}
+ {Hold the blade at about 15 to 20 degrees|Keep an angle of about 15 to 20 degrees, roughly two coins under the back of the blade}
+ {Move the whole edge over the coarse side until you feel a small burr|Work on one side until there is a fine burr on the other}
+ {Turn the knife over and do the same number of strokes|Repeat on the other side}
+ {Finish on the fine side with light pressure|A few light strokes on the fine side}
+ {Wash the knife and test it on paper|Rinse, dry and try it on a sheet of paper}
? {The angle matters less than keeping it the same.|Slow and even is better than fast.} {Serrated bread knives need another tool, leave them alone.|Do not try this with a bread knife.}
? {Knives stay sharp longer on wood than on glass or stone boards.|Never leave knives loose in the drawer, the edge suffers first.}
@ {Bicycle chain care|Cleaning a bicycle chain|Bicycle: chain and when to replace it}
= {Wipe, clean, dry, one drop per link.|A quiet chain lasts twice as long.}
{A dirty chain wears out the expensive parts first.|Most of the noise a bicycle makes comes from a dry chain.} {After rain or about every 200 kilometres it needs attention.|Do this every few weeks, and always after a wet ride.}
## Steps
+ {Wipe the chain with a dry rag while turning the pedals backwards|Hold a rag around the chain and turn the pedals}
+ {Brush on degreaser and leave it for five minutes|Clean it with degreaser and an old toothbrush}
+ {Rinse and let it dry completely|Wipe it off and wait until the chain is dry}
+ {Put one drop of oil on every link|Oil each link, one drop is enough}
+ {Wait ten minutes and wipe off everything on the outside|Wipe the outside, because oil there only collects dust}
## When to replace it
{Twelve full links of a new chain measure 304.8 mm. At about 306.5 mm it is time for a new one.|Use a chain gauge. At 0.5 percent wear, order a new chain.} {A worn chain ruins the cassette, which costs three times as much.|Waiting longer means buying the cassette as well.}
? {Do not use thick household oil.|Wet weather oil in winter, dry lubricant in summer.}
@ {Removing stains|Stains: what works|Stain list}
= {A short list for the most common accidents.|What to do in the first five minutes.}
{Rule one: blot, do not rub.|The first five minutes matter more than any product.} {Rule two: try it on a hidden spot first.|Test everything on the inside of a seam.}
## {The list|By type}
- {Coffee and tea: cool water, then a little white vinegar|Coffee: rinse with cool water from the back of the fabric}
- {Red wine: blot, cover with salt, wash later|Red wine: blot and pour on sparkling water}
- {Grease: dish soap, ten minutes, warm water|Oil and butter: a drop of dish soap before washing}
- {Blood: cold water only, never hot|Blood: soak in cold water with salt}
- {Grass: rubbing alcohol on a cotton pad|Grass: a paste of baking soda and water}
- {Candle wax: let it get hard, scrape, then iron through paper|Wax: put it in the freezer first, then scrape}
{Do not put the thing in the dryer until the stain is gone. Heat makes it permanent.|Check before drying: what survives the dryer usually stays.} {|Silk and wool go to the cleaner.|Wool and silk are not on this list on purpose.}
? {Never mix bleach with vinegar or any other cleaner.|If two products did not help, stop. The third one usually damages the fabric.}
EOF
        projects) cat <<'EOF' ;;
@ {Hallway bookshelf|A narrow bookshelf|Bookshelf for a narrow hallway}
= {Eighteen centimetres deep, made from leftover boards.|A shelf for the place where nothing fits.}
{Our hallway is just over a metre wide, so every shelf from a shop is too deep.|There was an empty wall in the hallway and no furniture that would fit.} {Paperbacks need only 12 centimetres, and most other books are fine with 18.|I measured the books first and built the shelf around them.}
## {How it is made|Construction}
- {Pine boards, 18 mm thick, left over from a bed|Leftover pine boards}
- {Grooves for the shelves, no visible screws|Shelves sit in shallow grooves with glue}
- {Two coats of hard wax oil|Oil, sanding, oil again}
{The slowest part was cutting the grooves by hand.|Everything took three weekends, and one of them was only sanding.} {The second side went twice as fast as the first.|I would use a router next time.}
? {It is fixed to the wall in two places, because it is tall and not deep.|One corner is two millimetres off. You can see it if I show you.}
## Result
{It holds about 140 books and nobody walks into it.|It has been full since the first day.} {The lowest shelf turned out to be for shoes.|There is already a request for a second one.}
@ {Kitchen timer|A timer with one knob|Wooden kitchen timer}
= {One knob, one bell and no menu.|A box that does a single thing.}
{I wanted a timer that works with wet hands.|The timer on the oven has five buttons, and I never remember which one stops it.} {So this one has a knob on the front and nothing else.|This one has a single knob: turn it, and it counts.}
## {Inside|Parts}
- {A small microcontroller board|A cheap microcontroller}
- {A rotary knob and a ring of twelve lights|A knob with clicks and twelve small lights, one for every five minutes}
- {A real bell from an old alarm clock|A small brass bell with a hammer}
- {Two AA batteries that last for about a year|Batteries, because there is no free socket near the stove}
{The first version was accurate and impossible to hear.|My first bell could be heard two floors down.} {It took four attempts to find a sound that is clear but not rude.|A piece of felt on the hammer fixed that.}
? {The case is walnut, cut from a broken drawer.|The box is made of beech and closed with four magnets.}
## {Status|Now}
{It is used every day.|It has cooked a few hundred eggs by now.} {The next version will be able to count two things at once.|I would like to make the box a little smaller.}
@ {Streets that are gone|Old city maps|A collection of city maps}
= {Marking the streets that no longer exist.|What five old maps say about one town.}
{It began with a map from a flea market, printed in the thirties.|Somebody left a box of old maps next to the bins, and I could not leave it there.} {Half of the street names on it meant nothing to me.|One street on it ran straight through the place where the station is now.}
{Now there are five maps from different decades.|The collection has grown to five sheets.} I {compare them on tracing paper|lay tracing paper over them} and mark {what disappeared|everything that has moved or vanished}.
## {Found so far|Finds}
- {Eleven streets that no longer exist|Eleven lost streets}
- {A canal that is a car park today|A canal under a car park}
- {Two bridges in places where there is no water|A tram line that ended in a field}
? {The city archive is open to everyone on Thursdays, and the people there are very kind.|Neighbours remember more than the archive does, but in a different order.}
## {Next steps|What is next}
{I want to walk every lost street and take one photo at each end.|The plan is one large sheet with all decades in different colours.} {About a third is done.|This will take another year, and that is fine.}
@ {Family recipes|The recipe book|A book of family recipes}
= {Typing up handwritten cards before the ink fades.|Sixty cards, three handwritings and many stains.}
{My grandmother kept her recipes on cards in a biscuit tin.|There is a tin with about sixty recipe cards, and the oldest ones are hard to read.} {The best cards are the ones with the most stains.|You can tell the good recipes by the butter on them.}
## {The work|How it goes}
+ {Scan both sides of every card|Photograph each card in daylight}
+ {Type the text exactly as it is written|Copy the text word for word}
+ {Cook it once and add what is missing|Cook it and write down the real amounts}
{Step three takes the longest.|The third step is the reason this takes years.} {Flour until it is enough is not a measurement, but it was the only one she used.|Many cards say bake until done and nothing more.}
? {Two recipes turned out to be the same cake with different names.|One card is only a shopping list from 1974. It stays.}
## Status
{Thirty-four cards are finished.|A little more than half is done.} {At the end it will be a small printed book, one copy for each cousin.|When it is ready, I will have a few copies printed and bound.}
@ {Balcony planters|Planters for a windy balcony|Three wooden planters}
= {Boxes that survive wind, rain and mint.|Larch, stainless screws and a lot of holes.}
{Plastic pots did not survive the second winter on our balcony.|The balcony faces west, and the wind knocks over everything that is not heavy.} {So I built three long boxes that hook onto the railing.|The answer was three low, long boxes with a wide base.}
## {Materials|Made from}
- {Larch boards, untreated|Larch, because it can stay outside without paint}
- {Stainless steel screws|Stainless screws, the ordinary ones left black marks}
- {Pond liner on the inside|A lining of pond foil}
- {Expanded clay at the bottom|Three centimetres of clay pebbles for drainage}
{I forgot the drainage holes at first and made a small swamp.|The first box had four holes. It needed twelve.} {After that everything grew.|The second and third box went together in one afternoon.}
? {Mint needs a box of its own, or in August there will be only mint.|Rosemary and thyme share a box, and mint lives alone for good reasons.}
## {After two summers|Result}
{The wood has turned silver grey and looks better than on the first day.|The boxes are grey now, straight and still tight.} {I would only make them a little deeper.|One screw had to be replaced, and that is all.}
@ {Desk lamp|An old desk lamp|Restoring a desk lamp}
= {A flea market find with a new cord and a green base.|From a box of scrap to the reading corner.}
{I found it in a box under a flea market table, without a shade and with half a cord.|The lamp cost three euros, and the seller looked relieved.} {It is probably from the fifties.|There is no label, but the switch looks like the sixties.}
## {What was done|Work}
+ {Taken apart and photographed at every step|Taken apart, with every screw in a labelled cup}
+ {Rust removed with a brush and vinegar|Old paint and rust taken off}
+ {New cord, plug and socket, checked by an electrician|New electrical parts, tested by an electrician friend}
+ {Base painted dark green|Two thin coats of dark green paint}
{The joint in the arm was the hard part, because it no longer held any weight.|The arm kept sinking, so there is a new spring washer in the joint.} {Now it stays where I put it.|It holds now, even with a heavier bulb.}
? {The shade comes from another lamp. Nobody has noticed so far.|I made the shade from thin sheet metal. It took three tries.}
{It stands next to the armchair and is on every evening.|It is my reading lamp now.} {There are two more in the cellar.|I have promised not to buy another one this year.}
@ {Bird log|Birds from the kitchen window|A year of birds}
= {A notebook, a window and seventeen kinds so far.|Counting visitors for a year.}
{There is a birch in front of the kitchen window, and something is always moving in it.|It started with one bird that I could not name.} {I began to write down what I see while the coffee is brewing.|Since then a notebook and a pencil have been lying on the windowsill.}
## Rules
- {Ten minutes every morning, not more|Only during breakfast}
- {Only what I can see from the window|The window stays closed, and nobody is chased}
- {If I am not sure, I write a question mark|No guessing: a question mark is a valid entry}
## {So far|The list}
{Seventeen kinds, and the great tit wins every month.|Seventeen kinds. Sparrows and great tits are far ahead of everyone else.} {The rarest guest was a waxwing in January. It stayed for four minutes.|Once a woodpecker came, looked at the birch and left.}
? {In June it gets quiet, because everyone is busy.|The feeder is empty in summer on purpose, there is enough food outside.}
{At the end of the year I will draw one big chart.|The plan is a poster with one line per month.} {My neighbour across the yard keeps a list too, and we compare them on Sundays.|Two pages are missing because of a coffee accident.}
EOF
        about-blog) cat <<'EOF' ;;
{I'm [author], and this is my small corner of the internet.|My name is [author]. I write here when something is worth remembering.}
{During the day I work in an office|I work at a school|I work in a small print shop}, and {in the evenings I cook, fix things and go for walks|the rest of the time I bake, repair things and walk a lot}. {Most posts are about that.|That is what most of these posts are about.}
## {How this site works|About the site}
{There is no schedule.|New posts appear when they are ready.} {Sometimes there are two in a week and then nothing for two months.|A month of silence is normal.} {These are plain pages without comments or a newsletter.|There is nothing to sign up for and nothing to buy.}
? {Everything here comes from my own experience, including the mistakes.|If something worked for me, it may not work for you. Bread is like that.}
{Thank you for reading.|Thanks for stopping by.}
EOF
        about-wiki) cat <<'EOF' ;;
{This started as a paper notebook in a kitchen drawer.|These pages began as notes on the fridge door.} {When the notebook got lost, the useful parts moved here.|At some point the door was full, so the notes moved here.}
{[author] keeps it tidy, and the rest of the family adds to it.|It is kept by [author] and whoever is at home that week.}
## {Rules|How pages are written}
- {One page, one job|Each page covers a single job}
- {Tools first, then the steps|Say what you need before the first step}
- {Mistakes are worth writing down too|Write down what went wrong as well}
{Pages change when somebody does the job again and finds a better way.|We correct a page the next time we do the job.} {If a page and the manual disagree, trust the manual.|When in doubt, the manual wins.}
? {Everything here was tried at home at least once.|These are notes, not professional advice.}
EOF
        about-projects) cat <<'EOF' ;;
{I'm [author], and I like finishing things.|My name is [author]. I make things in a small room that used to be a pantry.} {This page shows the ones that worked out.|Here are the projects that got finished, and a few that almost did.}
{I am not a professional. I learn from books, neighbours and mistakes.|None of this is my job, which is exactly why I like it.} {There is usually one project at a time, mostly at weekends.|I try to finish one thing before starting the next. I try.}
## {Tools|What I use}
- {Hand tools, most of them older than me|A few good hand tools}
- {A cordless drill and a small saw|One drill, one saw and many clamps}
- {Leftover wood from a joiner around the corner|Offcuts from the timber yard}
{Nothing here is for sale, but you are welcome to copy any idea.|I do not take orders. Feel free to build your own version.}
? {The notes are short on purpose. The photos stay in the family album.|If a project is missing, it is probably still under the table.}
EOF
    esac
}

spin() { # текст с {вариантами} → $SPUN
    local re='\{([^{}]*)\}' all one
    SPUN=$1
    while [[ $SPUN =~ $re ]]; do
        all=${BASH_REMATCH[0]}
        IFS='|' read -ra one <<<"${BASH_REMATCH[1]}"
        SPUN=${SPUN%%"$all"*}${one[RANDOM % ${#one[@]}]}${SPUN#*"$all"}
    done
}

site_body() { # строки site_text со стандартного ввода → HTML в $BODY
    local line tag list=""
    BODY=""
    while IFS= read -r line; do
        if [[ $line == '? '* ]]; then
            ((RANDOM % 5)) || continue
            line=${line#'? '}
        fi
        spin "${line//'[author]'/$author}"
        SPUN=${SPUN%" "}
        case $SPUN in '- '*) tag=ul ;; '+ '*) tag=ol ;; *) tag="" ;; esac
        if [[ $tag != "$list" ]]; then BODY+=${list:+"</$list>"$'\n'}${tag:+"<$tag>"$'\n'}; list=$tag; fi
        case $SPUN in
            '') ;;
            '## '*) BODY+="<h2>${SPUN#'## '}</h2>"$'\n' ;;
            '- '* | '+ '*) BODY+="<li>${SPUN:2}</li>"$'\n' ;;
            *) BODY+="<p>$SPUN</p>"$'\n' ;;
        esac
    done
    BODY+=${list:+"</$list>"$'\n'}
}

site_name() { # домен → $REPLY: имя для заголовков, из notes.example.com — Example
    local part name="" words word skip='^xn--|^[0-9-]+$|vpn|vless|prox|tunnel|xray|v2ray|wired|mieru|clash'
    local -a parts
    IFS=. read -ra parts <<<"${1%.*}"
    for part in "${parts[@]}"; do # самая длинная часть: www, blog и co из co.uk именем не станут
        if [[ $part =~ $skip ]]; then continue; fi
        if ((${#part} >= ${#name})); then name=$part; fi
    done
    if [[ -z $name ]]; then any larkspur millbrook halden ashcombe fernhill rowan; name=$REPLY; fi
    IFS=- read -ra words <<<"$name"
    name=""
    for word in "${words[@]}"; do name+="${name:+ }${word^}"; done
    REPLY=$name
}

site_link() { # адрес текст текущий_адрес — пункт меню
    local on=""
    [[ $1 != "$3" ]] || on=' aria-current="page"'
    printf '<a href="%s"%s>%s</a>\n' "$1" "$on" "$2"
}

site_page() { # website|article адрес заголовок описание дата; содержимое в $BODY
    local file=$out$2 head="$3 $sep $site"
    [[ $file != */ ]] || file+=index.html
    [[ $2 != / ]] || head="$site $sep $tagline"
    mkdir -p "${file%/*}"
    {
        cat <<EOF
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>$head</title>
<meta name="description" content="$4">
<meta property="og:type" content="$1">
<meta property="og:site_name" content="$site">
<meta property="og:title" content="$3">
<meta property="og:description" content="$4">
<meta property="og:url" content="https://$domain$2">
<link rel="canonical" href="https://$domain$2">
<link rel="icon" type="image/svg+xml" href="/favicon.svg">
<link rel="stylesheet" href="/style.css">
</head>
<body>
<header>
<a class="brand" href="/">$site</a>
<nav>
EOF
        site_link / Home "$2"
        site_link "$list" "$label" "$2"
        site_link "$about" About "$2"
        printf '</nav>\n</header>\n<main>\n%s</main>\n<footer>%s</footer>\n</body>\n</html>\n' "$BODY" "$foot"
    } >"$file"
    map+="<url><loc>https://$domain$2</loc><lastmod>$5</lastmod></url>"$'\n'
}

site_build() { # папка домен вид(blog|wiki|projects) — весь сайт: 6-8 страниц и ещё четыре файла
    local out=$1 domain=$2 kind=$3 site name author sep tagline home lead label section list about dir ext foot map=""
    local BODY SPUN REPLY line n=0 i k ago=0 day hue stamp format='%-d %B %Y'
    local -a title=() text=() raw=() order=() page=() iso=() when=()
    while IFS= read -r line; do
        case $line in
            '@ '*) n=${#title[@]}; spin "${line#'@ '}"; title[n]=$SPUN; raw[n]="" ;;
            '= '*) spin "${line#'= '}"; text[n]=$SPUN ;;
            *) raw[n]+=$line$'\n' ;;
        esac
    done < <(site_text "$kind")
    n=$(rnd 3 5)
    mapfile -t order < <(shuf -i "0-$((${#title[@]} - 1))" -n "$n")

    any Anna Marta Tom Peter Nina Lucas Helen Martin Eva Simon Clara Jonas Ruth Daniel; author=$REPLY
    any — '|' · -; sep=$REPLY
    site_name "$domain"; name=$REPLY
    case $kind in
        blog)
            any "$name" "$name Journal" "$name Notes" "$name Diary"; site=$REPLY
            any blog posts journal; section=$REPLY
            any Archive "All posts" Posts; label=$REPLY
            spin "{small notes about ordinary days|a personal journal|bread, walks and repairs}"; tagline=$SPUN
            spin "{Hello|Recent posts|Latest writing}"; home=$SPUN
            spin "{I'm $author. I write about small things: cooking, repairs, walks and books.|Short posts about ordinary life, newest first.|A slow journal about cooking, fixing things and walking.}"; lead=$SPUN
            stamp="" ;;
        wiki)
            any "$name Handbook" "$name Wiki" "$name Home Guide"; site=$REPLY
            any docs guide pages; section=$REPLY
            any "All pages" Contents Index; label=$REPLY
            spin "{short guides for the house|how we do things at home|a household handbook}"; tagline=$SPUN
            spin "{Welcome|Start here|Household guides}"; home=$SPUN
            spin "{Short instructions for jobs that come up a few times a year.|One page per job: what you need, the steps, and what can go wrong.|Things we kept forgetting, written down once.}"; lead=$SPUN
            stamp="Updated " ;;
        *)
            any "$name Projects" "$name Workshop" "$name Studio"; site=$REPLY
            any projects work things; section=$REPLY
            any "All projects" Projects Work; label=$REPLY
            spin "{things made at weekends|small projects, slowly finished|a home workshop}"; tagline=$SPUN
            spin "{Things I make|Selected projects|Recent work}"; home=$SPUN
            spin "{I'm $author. These are the things I build, repair and collect in my spare time.|Wood, paper, old lamps and a few electronics.|A small collection of finished and almost finished projects.}"; lead=$SPUN
            stamp="" format='%B %Y' ;;
    esac
    [[ $site != "$name $name" ]] || site=$name
    any "&copy; $(date +%Y) $site" "$site, $(date +%Y)" "$author, $(date +%Y)"; foot=$REPLY
    case $((RANDOM % 3)) in # вид адресов
        0) dir=/ ext=.html list=/$section.html about=/about.html ;;
        1) dir=/$section/ ext=.html list=/$section/ about=/about.html ;;
        *) dir=/$section/ ext=/ list=/$section/ about=/about/ ;;
    esac

    for ((i = 0; i < n; i++)); do
        k=${order[i]} ago=$((ago + $(rnd 5 55)))
        IFS='|' read -r line day < <(date -d "-$ago days" "+%F|$format")
        iso[i]=$line when[i]="$stamp<time datetime=\"$line\">$day</time>"
        line=${title[k],,}; line=${line//[^a-z0-9]/-}
        while [[ $line == *--* ]]; do line=${line//--/-}; done
        page[i]=$dir$line$ext
    done

    for ((i = 0; i < n; i++)); do
        k=${order[i]}
        site_body <<<"${raw[k]}"
        BODY="<article>"$'\n'"<h1>${title[k]}</h1>"$'\n'"<p class=\"meta\">${when[i]}</p>"$'\n'"$BODY</article>"$'\n'
        if ((i + 1 < n)); then line="Next: <a href=\"${page[i + 1]}\">${title[order[i + 1]]}</a>"
        else line="<a href=\"$list\">$label</a>"; fi
        BODY+="<p class=\"next\">$line</p>"$'\n'
        site_page article "${page[i]}" "${title[k]}" "${text[k]}" "${iso[i]}"
    done

    BODY="<h1>$label</h1>"$'\n'"<ul class=\"list\">"$'\n'
    for ((i = 0; i < n; i++)); do BODY+="<li><a href=\"${page[i]}\">${title[order[i]]}</a> <span class=\"meta\">${when[i]}</span></li>"$'\n'; done
    BODY+="</ul>"$'\n'
    site_page website "$list" "$label" "$label: $tagline." "${iso[0]}"

    site_body < <(site_text "about-$kind")
    BODY="<h1>About</h1>"$'\n'$BODY
    spin "{Who writes this and why.|A few words about this site.|About $author and these pages.}"
    site_page website "$about" About "$SPUN" "${iso[n - 1]}"

    BODY="<h1>$home</h1>"$'\n'"<p class=\"lead\">$lead</p>"$'\n'"<div class=\"$kind\">"$'\n'
    for ((i = 0; i < n; i++)); do
        if [[ $kind == blog ]] && ((i == 3)); then break; fi
        k=${order[i]}
        BODY+="<article>"$'\n'"<h2><a href=\"${page[i]}\">${title[k]}</a></h2>"$'\n'"<p class=\"meta\">${when[i]}</p>"$'\n'"<p>${text[k]}</p>"$'\n'"</article>"$'\n'
    done
    BODY+="</div>"$'\n'
    site_page website / "$site" "$lead" "${iso[0]}"

    hue=$(rnd 0 359)
    site_css "$hue" >"$out/style.css"
    site_icon "$site" "$hue" >"$out/favicon.svg"
    # Поиску сайт не нужен: по одинаковым фразам нашлись бы все такие сайты сразу
    printf 'User-agent: *\nDisallow: /\n' >"$out/robots.txt"
    printf '<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n%s</urlset>\n' "$map" >"$out/sitemap.xml"
}

site_css() { # оттенок 0-359
    local REPLY font head light dark width round line
    width=$(rnd 38 48) round=$(rnd 0 12) line=$(rnd 1 3)
    any 'Georgia, "Times New Roman", serif' 'system-ui, "Segoe UI", Roboto, sans-serif' '"Helvetica Neue", Arial, sans-serif' \
        'Charter, Cambria, serif' 'Verdana, Geneva, sans-serif' '"Trebuchet MS", "Gill Sans", sans-serif' '"Palatino Linotype", Palatino, serif'
    font=$REPLY
    any "$font" "$font" 'Georgia, serif' 'system-ui, sans-serif'; head=$REPLY
    any "--bg: hsl($1, 25%, 98%); --card: #fff" "--bg: #fff; --card: hsl($1, 30%, 97%)" "--bg: hsl($((($1 + 40) % 360)), 30%, 95%); --card: hsl($1, 30%, 99%)"
    light="$REPLY; --fg: #26282c; --mute: #62666d; --link: hsl($1, 60%, 30%); --line: hsl($1, 25%, 84%)"
    dark="--bg: hsl($1, 12%, 11%); --card: hsl($1, 12%, 15%); --fg: #d9dbde; --mute: #9a9ea5; --link: hsl($1, 50%, 74%); --line: hsl($1, 12%, 26%)"
    case $((RANDOM % 4)) in # светлый, тёмный или как в системе посетителя
        0) printf ':root { %s; }\n' "$light" ;;
        1) printf ':root { color-scheme: dark; %s; }\n' "$dark" ;;
        *) printf ':root { %s; }\n@media (prefers-color-scheme: dark) { :root { %s; } }\n' "$light" "$dark" ;;
    esac
    cat <<EOF
* { box-sizing: border-box; }
body { margin: 0; color: var(--fg); background: var(--bg); font: 1.0$(rnd 0 9)rem/1.$(rnd 55 75) $font; overflow-wrap: break-word; }
header, main, footer { padding: 1.5rem max(1.25rem, calc(50% - $((width / 2))rem)); }
h1, h2, .brand { font-family: $head; line-height: 1.25; }
h1 { margin: 0 0 .5rem; font-size: 1.$(rnd 7 9)rem; }
h2 { margin: 1.75rem 0 .25rem; font-size: 1.$(rnd 2 3)rem; }
p, ul, ol { margin: .6rem 0; }
li { margin: .25rem 0; }
a { color: var(--link); }
header { display: flex; flex-wrap: wrap; gap: .5rem 1.5rem; align-items: baseline; }
.brand { font-size: 1.2rem; font-weight: 700; color: inherit; text-decoration: none; }
nav { display: flex; flex-wrap: wrap; gap: .25rem 1.1rem; }
nav a { text-decoration: none; }
nav a:hover, nav a[aria-current] { text-decoration: underline; }
.lead { font-size: 1.1rem; color: var(--mute); }
.meta, footer { color: var(--mute); font-size: .9rem; }
.list { padding: 0; list-style: none; }
.list li { display: flex; flex-wrap: wrap; justify-content: space-between; gap: 0 1rem; margin: 0; padding: .5rem 0; border-bottom: 1px solid var(--line); }
.next { margin-top: 2.5rem; padding-top: 1rem; border-top: 1px solid var(--line); }
.wiki, .projects { display: grid; gap: 1rem; margin-top: 1.5rem; }
.wiki article, .projects article { padding: 1rem 1.2rem; background: var(--card); border: 1px solid var(--line); border-radius: ${round}px; }
.wiki h2, .projects h2 { margin-top: 0; }
.projects { grid-template-columns: repeat(auto-fit, minmax(min(100%, $(rnd 15 19)rem), 1fr)); }
EOF
    case $((RANDOM % 4)) in # расположение шапки
        0) printf 'header { justify-content: space-between; border-bottom: %spx solid var(--line); }\n' "$line" ;;
        1) printf 'header { flex-direction: column; align-items: center; text-align: center; padding-top: 2.5rem; }\nfooter { text-align: center; }\n' ;;
        2) printf 'header { justify-content: space-between; background: hsl(%s, 45%%, 28%%); }\nheader a, .brand { color: #fff; }\n' "$1" ;;
        *) cat <<EOF ;;
header { border-bottom: ${line}px solid var(--line); }
@media (min-width: 60rem) {
  body { display: grid; grid-template: "side main" 1fr "side foot" auto / 14rem minmax(0, ${width}rem); justify-content: center; min-height: 100vh; }
  header { grid-area: side; flex-direction: column; justify-content: flex-start; padding: 2.5rem 1.25rem; border-bottom: 0; border-right: ${line}px solid var(--line); }
  header nav { flex-direction: column; }
  main { grid-area: main; padding: 2.25rem 2.5rem; }
  footer { grid-area: foot; padding: 1.5rem 2.5rem; }
}
EOF
    esac
}

site_icon() { # имя сайта, оттенок
    cat <<EOF
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32"><rect width="32" height="32" rx="$(rnd 0 16)" fill="hsl($2, 45%, 38%)"/><text x="16" y="22" font-family="sans-serif" font-size="18" text-anchor="middle" fill="#fff">${1:0:1}</text></svg>
EOF
}

# /var/www тоже: при нашем umask install создал бы её закрытой для nginx. Права готовой папки не меняем
site_dirs() { [[ -d ${SITE_ROOT%/*} ]] || install -d -m 0755 "${SITE_ROOT%/*}"; install -d -m 0755 "$SITE_ROOT" "$@"; }

# Готовый сайт не трогаем: там могут быть свои файлы, и страницы не должны меняться при каждом запуске
site_create() { # домен
    local d=$SITE_ROOT/$1 tmp f REPLY
    [[ ! -f $d/index.html ]] || return 0
    tmp=$(mktemp -d)
    tx_undo "rm -rf -- $tmp"
    tx_undo "site_rmdir $1"
    any blog wiki projects
    site_build "$tmp" "$1" "$REPLY"
    site_dirs "$d" || die "не создалась папка $d (место на диске?)"
    # Вложенные папки по одной: иначе install -d даст промежуточным права по umask, и nginx в них не войдёт
    while IFS= read -r f; do site_dirs "$d/$f" || die "не создалась папка $d/$f"; done < <(find "$tmp" -mindepth 1 -type d -printf '%P\n' | sort)
    while IFS= read -r f; do
        if put "$d/$f" 0644 root:root <"$tmp/$f"; then :; fi
    done < <(find "$tmp" -mindepth 1 -type f ! -path "$tmp/index.html" -printf '%P\n'; echo index.html) # главная последней: без неё сайт не готов
    rm -rf -- "$tmp"
    ok "Сайт создан: $d, страниц: $(find "$d" -name '*.html' | wc -l)"
}

site_rmdir() { # только пустые папки
    find "$SITE_ROOT/$1" -type d -empty -delete 2>/dev/null || true
    rmdir "$SITE_ROOT" 2>/dev/null || true
}
site_back() { [[ -d $SITE_ROOT/$1 ]] || { site_dirs; cp -a -- "$2" "$SITE_ROOT/$1"; }; } # домен копия — для отката

site_remove() { # домен — только наша папка этого домена. Копия остаётся среди резервных
    local d=$SITE_ROOT/$1 copy=$TX_DIR/files$SITE_ROOT/$1
    is_domain "$1" && [[ -d $d ]] || return 0
    mkdir -p "${copy%/*}"
    cp -a -- "$d" "$copy"
    tx_undo "site_back $1 $copy"
    rm -rf -- "$d"
    site_rmdir "$1"
}

# ---------- nginx ----------
resync_nginx() { nginx -t && systemctl reload-or-restart nginx; }

# Все настройки nginx, кроме нашего файла
nginx_others() { nginx -T 2>/dev/null | awk -v ours="$NGX" '/^# configuration file /{f=$4; sub(/:$/,"",f)} f!=ours'; }

nginx_version() { # ещё не установлен — та, которую поставит apt
    if command -v nginx >/dev/null; then nginx -v 2>&1 | sed -n 's|.*nginx/\([0-9.]*\).*|\1|p'
    else apt-cache policy nginx 2>/dev/null | sed -n 's/^ *Candidate: *\([0-9.]*\).*/\1/p'; fi
}
nginx_ge() { dpkg --compare-versions "$(nginx_version)" ge "$1"; } # версия не старше
nginx_has_reject() { nginx_ge 1.19.4; }

render_nginx_http() { # домен
    cat <<EOF
# Создано WIRED VPN $WV_VERSION. Правки будут перезаписаны при повторной установке.
server {
    listen 80;
    server_name $1;
    server_tokens off;
    access_log off;

    # проверка Let's Encrypt (выпуск и продление сертификата)
    location ^~ /.well-known/acme-challenge/ {
        root $ACME_ROOT;
        default_type text/plain;
        try_files \$uri =404;
    }
    location / { return 301 https://\$host\$request_uri; }
}
EOF
}

# По два точных адреса на подписку, только GET. Токен не должен попасть ни в один журнал nginx
render_nginx_sub() { # токен
    local f extra
    for f in clash.yaml vless.txt; do
        extra=""
        # По этим заголовкам Clash сам обновляет профиль раз в 12 часов и знает его имя
        [[ $f != clash.yaml ]] || extra=$'\n        add_header Profile-Update-Interval 12 always;\n        add_header Content-Disposition "attachment; filename=wired-vpn.yaml" always;'
        if [[ ${2:-} == guest ]]; then extra=${extra/wired-vpn.yaml/wired-vpn-guest.yaml}; fi
        cat <<EOF
    location = /sub/$1/$f {
        if (\$request_method != GET) { return 405; }
        alias $SUB_ROOT/$1/$f;
        autoindex off;
        access_log off;
        error_log /dev/null crit;
        types { }
        default_type "text/plain; charset=utf-8";
        add_header Cache-Control "no-store" always;
        add_header X-Robots-Tag "noindex, nofollow" always;$extra
    }
EOF
    done
}

# Дорога к Xray. Кто пришёл не как клиент VPN, получает ровно тот же ответ, что и на любой неизвестный адрес
render_nginx_vless() { # способ секрет порт ответ_посторонним
    case $1 in
        xhttp) cat <<EOF ;;
    # Клиент добавляет к пути номер сессии и куска: $2/<сессия>/<номер>. Поэтому путь здесь — начало адреса.
    # Каждый запрос клиента несёт служебную добавку x_padding, без неё — заглушка. Ошибки Xray тоже наружу не идут
    location = $2 { $4 }
    location ^~ $2/ {
        set \$wired_mark \$http_referer\$args;
        if (\$wired_mark !~ "x_padding=") { $4 }
        proxy_pass http://127.0.0.1:$3;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header Connection "";
        proxy_intercept_errors on;
        error_page 400 403 404 405 409 413 500 = @wired_other;
        proxy_buffering off;
        proxy_request_buffering off;
        client_max_body_size 0;
        client_body_timeout 1h;
        proxy_connect_timeout 10s;
        proxy_read_timeout 1h;
        proxy_send_timeout 1h;
    }
    location @wired_other { $4 }
EOF
        grpc) cat <<EOF ;;
    # только два точных адреса службы и только запросы gRPC — остальным заглушка
    location ~ ^/$2/Tun(Multi)?\$ {
        if (\$content_type !~ "^application/grpc") { $4 }
        grpc_pass grpc://127.0.0.1:$3;
        grpc_set_header Host \$host;
        grpc_intercept_errors on;
        error_page 400 403 404 405 415 500 = @wired_other;
        client_max_body_size 0;
        client_body_timeout 1h;
        grpc_connect_timeout 10s;
        grpc_read_timeout 1h;
        grpc_send_timeout 1h;
    }
    location @wired_other { $4 }
EOF
        *) cat <<EOF ;;
    # только точный путь и только WebSocket — остальным заглушка
    location = $2 {
        if (\$http_upgrade !~* "^websocket\$") { $4 }
        proxy_pass http://127.0.0.1:$3;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_buffering off;
        proxy_connect_timeout 10s;
        proxy_read_timeout 1h;
        proxy_send_timeout 1h;
    }
EOF
    esac
}

render_nginx_https() { # домен секрет порт адрес_переадресации чужие(none|reject|dummy) [токен подписки] [способ]. Нет адреса — свой сайт
    local other="return 302 $4;" folder="" rest="return 302 $4;" tr=${7:-ws} tls="listen 443 ssl;"
    if [[ $tr == grpc || $tr == xhttp ]]; then # gRPC требует h2, у XHTTP в ссылке и в Mihomo задан alpn=h2
        # В старых nginx HTTP/2 включается сразу для всех сайтов порта 443. Им это не мешает: кто умеет только
        # HTTP/1.1, тот о нём и договорится
        if nginx_ge 1.25.1; then tls+=$'\n    http2 on;'; else tls="listen 443 ssl http2;"; fi
    fi
    if [[ -z $4 ]]; then # неизвестный адрес и секретный путь, открытый не клиентом VPN, отвечают одинаково: 404
        other="return 404;"
        folder=$'\n'"    root $SITE_ROOT/$1;"$'\n    index index.html;\n'
        # shellcheck disable=SC2016 # это переменные nginx
        rest='try_files $uri $uri/ =404;'
    fi
    if [[ $5 == dummy ]]; then
        cat <<EOF

# Кто пришёл по IP или с чужим именем — видит пустой сертификат, а не наш домен
server {
    listen 443 ssl default_server;
    server_name _;
    ssl_certificate     $ETC/dummy.crt;
    ssl_certificate_key $ETC/dummy.key;
    return 444;
}
EOF
    elif [[ $5 == reject ]]; then
        cat <<'EOF'

# Кто пришёл по IP или с чужим именем — не видит наш сертификат и домен
server {
    listen 443 ssl default_server;
    server_name _;
    ssl_reject_handshake on;
}
EOF
    fi
    cat <<EOF

server {
    $tls
    server_name $1;
    server_tokens off;
    access_log off;

    ssl_certificate     /etc/letsencrypt/live/$1/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/$1/privkey.pem;
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_session_cache   shared:wiredvpn:5m;
    ssl_session_timeout 1d;
    ssl_session_tickets off;
$folder
EOF
    render_nginx_vless "$tr" "$2" "$3" "$other"
    [[ -z ${6:-} ]] || render_nginx_sub "$6"
    [[ -z ${ST[GUEST_TOKEN]:-} ]] || render_nginx_sub "${ST[GUEST_TOKEN]}" guest
    cat <<EOF
    location / { $rest }
}
EOF
}

apply_nginx() { # читает новый конфиг из stdin
    local mode=0644
    [[ -z $(st SUB_TOKEN)$(st GUEST_TOKEN) ]] || mode=0600 # внутри токен подписки
    if put "$NGX" "$mode" root:root; then
        run nginx -t || die "nginx не принял конфиг"
        run systemctl reload-or-restart nginx
        sleep 0.5
    elif ! systemctl is-active -q nginx; then
        run systemctl start nginx
    fi
    systemctl is-active -q nginx || die "nginx не запустился"
    if ! systemctl is-enabled -q nginx 2>/dev/null; then
        tx_undo "systemctl disable nginx"
        run systemctl enable nginx
    fi
}

preflight_nginx() { # домен — до любых изменений
    local own p f
    for p in 80 443; do
        own=$(port_owner t "$p")
        [[ -z $own || $own == nginx ]] || die "порт $p занят программой «$own». Освободите его или возьмите другой сервер."
    done
    command -v nginx >/dev/null || return 0
    nginx -t >>"$LOG" 2>&1 || die "nginx уже установлен, но его конфиг с ошибкой. Сначала исправьте: nginx -t"
    f=$(nginx -T 2>/dev/null | awk -v ours="$NGX" -v d="$1" '
        /^# configuration file /{f=$4; sub(/:$/,"",f)}
        f!=ours && $1=="server_name"{for(i=2;i<=NF;i++){n=$i; sub(/;$/,"",n); if(n==d){print f; exit}}}')
    [[ -z $f ]] || die "домен $1 уже занят другим сайтом: $f. Возьмите другой поддомен."
}

# ---------- сертификат ----------
cert_ok() { [[ -f /etc/letsencrypt/live/$1/fullchain.pem ]] && openssl x509 -checkend $((30 * 86400)) -noout -in "/etc/letsencrypt/live/$1/fullchain.pem" >/dev/null 2>&1; }

setup_cert() { # домен почта способ
    local d=$1 mail=(--register-unsafely-without-email) args=() token probe got
    render_nginx_http "$d" >"$ETC/nginx-http.tmp"
    [[ $2 == "-" ]] || mail=(--email "$2" --no-eff-email)
    install -d -m 0755 "$ACME_ROOT" "$ACME_ROOT/.well-known" "$ACME_ROOT/.well-known/acme-challenge"
    if put "$LE_HOOK" 0755 root:root <<EOF
#!/bin/sh
# WIRED VPN: после продления сертификата перечитать конфиг nginx
case " \$RENEWED_DOMAINS " in *" $d "*) nginx -t && systemctl reload nginx ;; esac
EOF
    then :; fi
    if cert_ok "$d"; then
        ok "Сертификат уже есть, действует до $(openssl x509 -enddate -noout -in "/etc/letsencrypt/live/$d/fullchain.pem" | cut -d= -f2)"
        rm -f "$ETC/nginx-http.tmp"
        return 0
    fi
    step "Получаю сертификат Let's Encrypt для $d"
    if [[ $3 == http ]]; then
        # Не ломаем уже рабочий 443: на время выпуска нужен только блок порта 80
        if [[ ! -f $NGX ]]; then apply_nginx <"$ETC/nginx-http.tmp"
        # Меняется домен: прежний пока работает, а новому добавляем порт 80 рядом
        elif ! grep -qxF "    server_name $d;" "$NGX"; then apply_nginx < <(cat "$NGX" "$ETC/nginx-http.tmp"); fi
        token=$(openssl rand -hex 12)
        probe=$ACME_ROOT/.well-known/acme-challenge/wired-$token
        printf '%s' "$token" >"$probe"
        chmod 644 "$probe"
        got=$(curl -fsSL -m 20 "http://$d/.well-known/acme-challenge/wired-$token" 2>>"$LOG" || true)
        rm -f "$probe"
        if [[ $got != "$token" ]]; then
            rm -f "$ETC/nginx-http.tmp"
            say "  Домен $d не открывается с этого сервера по http. Проверьте:"
            say "   1) в Cloudflare есть A-запись $d → IP этого сервера;"
            say "   2) порт 80 открыт (ufw и панель провайдера);"
            say "   3) в Cloudflare выключено «Always Use HTTPS» (SSL/TLS → Edge Certificates) на время выпуска."
            say "  Или выберите способ «dns» — ему порт 80 не нужен."
            die "Let's Encrypt не сможет проверить домен"
        fi
        args=(--webroot -w "$ACME_ROOT")
    else
        apt_install python3-certbot-dns-cloudflare
        if [[ -z ${WIRED_CF_TOKEN:-} && ! -f $CF_INI ]]; then
            say "  Нужен API-токен Cloudflare с правом «Zone → DNS → Edit» только для вашего домена."
            printf '  Токен (не показывается при вводе): ' >&2
            IFS= read -rs WIRED_CF_TOKEN <&3 || die "ввод прерван"
            say ""
        fi
        if [[ -n ${WIRED_CF_TOKEN:-} ]]; then
            [[ $WIRED_CF_TOKEN =~ ^[A-Za-z0-9_-]{20,}$ ]] || die "это не похоже на токен Cloudflare"
            if printf 'dns_cloudflare_api_token = %s\n' "$WIRED_CF_TOKEN" | put "$CF_INI" 0600 root:root; then :; fi
        fi
        args=(--dns-cloudflare --dns-cloudflare-credentials "$CF_INI" --dns-cloudflare-propagation-seconds 30)
    fi
    [[ -z ${WIRED_ACME_SERVER:-} ]] || args+=(--server "$WIRED_ACME_SERVER")
    rm -f "$ETC/nginx-http.tmp"
    run certbot certonly --non-interactive --agree-tos --keep-until-expiring --cert-name "$d" -d "$d" "${mail[@]}" "${args[@]}" ||
        die "сертификат не выдан. Частые причины — в журнале выше."
    ok "Сертификат получен, продлевается сам"
}

# Проверять сертификат по имени и при --resolve на loopback. Не брать прокси и настройки из .curlrc.
probe_https() { curl -q -s --noproxy '*' "$@" 2>/dev/null; }

ws_code() { # домен путь [--resolve ...] → код ответа на WebSocket-запрос
    local d=$1 p=$2
    shift 2
    # После 101 curl ждёт данные до таймаута, код переключения уже известен.
    probe_https --http1.1 -m 4 -o /dev/null -w '%{http_code}' "$@" -H 'Connection: Upgrade' -H 'Upgrade: websocket' \
        -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: d2lyZWQtdnBuLWNoZWNrIQ==' "https://$d$p" || true
}

xhttp_code() { # домен путь [параметры curl...] → пустой кусок в новую сессию. Добавку x_padding требует Xray
    local d=$1 p=$2 c
    shift 2
    c=$(probe_https -m 8 -o /dev/null -w '%{http_code}' "$@" -H "Referer: https://$d/?x_padding=$(printf 'X%.0s' {1..200})" \
        --data-binary '' "https://$d$p/$(</proc/sys/kernel/random/uuid)/0") || c=000
    echo "$c"
}

grpc_code() { # домен имя_службы [параметры curl...] → код. На чужое имя gRPC отвечает кодом 200 и статусом 12
    local d=$1 s=$2 h
    shift 2
    h=$(probe_https --http2 -m 8 -o /dev/null -D - "$@" -H 'Content-Type: application/grpc' -H 'TE: trailers' \
        --data-binary '' "https://$d/$s/Tun") || { echo 000; return; }
    # Учитываем последний ответ после 1xx и статус в заголовках или трейлерах.
    tr -d '\r' <<<"$h" | awk '
        /^HTTP\// { proto = $1; c = $2; mime = s = ""; next }
        tolower($1) == "content-type:" { mime = tolower($2) }
        tolower($1) == "grpc-status:" { s = $2 }
        END {
            if (c != 200) print (c == "" ? "000" : c)
            else if (proto != "HTTP/2" || mime !~ /^application\/grpc([+;]|$)/) print "200 без gRPC"
            else if (s == "") print "200 без grpc-status"
            else if (s !~ /^[0-9]+$/) print "неверный grpc-status"
            else if (s != "0") print "gRPC " s
            else print "200"
        }'
}

vless_code() { "$1_code" "${@:2}"; }                           # способ домен секрет [параметры curl...]
vless_want() { if [[ $1 == ws ]]; then echo 101; else echo 200; fi; } # код, когда всё в порядке

site_code() { if [[ $1 == page ]]; then echo 200; else echo 302; fi; } # чем отвечает заглушка: page|redirect

check_vless_local() { # домен секрет page|redirect способ
    local r=(--resolve "$1:443:127.0.0.1") c want name ok_code
    name=$(tr_name "$4") ok_code=$(vless_want "$4")
    want=$(site_code "$3")
    c=$(probe_https -m 8 -o /dev/null -w '%{http_code}' "${r[@]}" "https://$1/") || c=000
    [[ $c == "$want" ]] || { bad "Заглушка отвечает «$c», а должна $want$([[ $3 == redirect ]] || echo ". Файлы сайта: $SITE_ROOT/$1")"; return 1; }
    c=$(vless_code "$4" "$1" "$2" "${r[@]}")
    [[ $c == "$ok_code" ]] || { bad "$name отвечает «$c», а должен $ok_code"; return 1; }
    ok "Локальные проверки nginx и Xray прошли (заглушка $want, $name $ok_code)"
}

check_vless_public() { # домен секрет page|redirect способ — подсказки, не ошибка
    local h code c want name hint
    want=$(site_code "$3") name=$(tr_name "$4")
    PUBLIC_OK=0
    h=$(probe_https -m 15 -o /dev/null -D - "https://$1/" | tr -d '\r') || h=""
    code=$(awk '/^HTTP\// { c = $2 } END { print c }' <<<"$h")
    if [[ -z $code ]]; then warn "https://$1 пока не открывается. Проверьте DNS, доступность сети и сертификат."; return 0; fi
    if ! grep -qi '^cf-ray:' <<<"$h"; then warn "Домен отвечает мимо Cloudflare. Включите оранжевое облако (Proxied) у A-записи."; return 0; fi
    case $code in
        "$want") ;;
        521 | 522 | 523) warn "Cloudflare не достучался до сервера (ошибка $code): откройте порт 443, проверьте IP в A-записи."; return 0 ;;
        525 | 526) warn "Cloudflare не принял сертификат сервера (ошибка $code). Режим SSL должен быть Full (strict)."; return 0 ;;
        *) warn "Через Cloudflare пришёл ответ $code, а ожидался $want."; return 0 ;;
    esac
    c=$(vless_code "$4" "$1" "$2")
    if [[ $c == "$(vless_want "$4")" ]]; then
        PUBLIC_OK=1
        ok "С сервера через Cloudflare отвечают заглушка и $name. Передача данных VLESS с клиента не проверялась."
        return 0
    fi
    case $4 in
        grpc) hint="Проверьте Network → gRPC, HTTP/2 на сервере и имя службы." ;;
        xhttp) hint="Проверьте путь XHTTP и события защиты Cloudflare." ;;
        *) hint="Проверьте путь и Network → WebSockets в Cloudflare." ;;
    esac
    warn "Сайт через Cloudflare открывается, а $name — нет (код $c). $hint"
}

# ---------- второй IP ----------
netplan_id() { # интерфейс → имя секции в netplan
    netplan get 2>/dev/null | python3 -c '
import sys, yaml, fnmatch
iface, mac = sys.argv[1], sys.argv[2].lower()
net = (yaml.safe_load(sys.stdin) or {}).get("network") or {}
for nid, c in (net.get("ethernets") or {}).items():
    c = c or {}
    m = c.get("match") or {}
    if c.get("set-name") == iface or (not m and nid == iface) \
       or str(m.get("macaddress", "")).lower() == mac \
       or (m.get("name") and fnmatch.fnmatch(iface, m["name"])):
        print(nid); break
else:
    sys.exit(1)
' "$1" "$(cat "/sys/class/net/$1/address")"
}

render_netplan() { # секция entry_ip entry_gw exit_ip exit_gw
    cat <<EOF
# Создано WIRED VPN. Добавляет второй IP и маршруты, остальные файлы netplan не меняет.
# Смысл тот же, что в инструкции mieru, шаг 10:
#   ответы с главного адреса (SSH, клиенты) идут через его шлюз — таблица $ROUTE_TABLE;
#   всё остальное исходящее идёт со второго адреса.
# Два маршрута /1 вместо «default» нужны, чтобы не трогать маршрут по умолчанию.
network:
  version: 2
  ethernets:
    $1:
      addresses:
        - "$4/32"
      routes:
        - to: "0.0.0.0/1"
          via: "$5"
          from: "$4"
          on-link: true
        - to: "128.0.0.0/1"
          via: "$5"
          from: "$4"
          on-link: true
        - to: "0.0.0.0/0"
          via: "$3"
          table: $ROUTE_TABLE
          on-link: true
      routing-policy:
        - from: "$2"
          to: "10.0.0.0/8"
          table: 254
          priority: 90
        - from: "$2"
          to: "172.16.0.0/12"
          table: 254
          priority: 90
        - from: "$2"
          to: "192.168.0.0/16"
          table: 254
          priority: 90
        - from: "$2"
          table: $ROUTE_TABLE
          priority: 100
EOF
}

# Скрипт возврата сети: убрать пробу и применить то, что лежит в /etc/netplan
write_net_restore() { # entry_ip
    cat >"$LIB/net-restore.sh" <<EOF
#!/bin/sh
rm -f $NETPLAN_TRY
netplan apply
sleep 1
if [ ! -f $NETPLAN ]; then
    for p in 90 90 90 100; do ip -4 rule del from $1 priority \$p 2>/dev/null; done
    ip -4 route flush table $ROUTE_TABLE 2>/dev/null
    ip -4 route del 0.0.0.0/1 2>/dev/null
    ip -4 route del 128.0.0.0/1 2>/dev/null
fi
exit 0
EOF
    chmod 700 "$LIB/net-restore.sh"
}

# Таймер возврата сети. Его держит systemd, поэтому он сработает, даже если установку убили,
# оборвался SSH или закончился cloud-init
netguard_start() {
    netguard_stop
    systemctl reset-failed wired-vpn-netguard.service 2>/dev/null || true
    run systemd-run --quiet --unit=wired-vpn-netguard --on-active="${WIRED_NETGUARD:-180}" --timer-property=AccuracySec=1s "$LIB/net-restore.sh" || return 1
    systemctl is-active -q wired-vpn-netguard.timer
}
netguard_stop() { systemctl stop wired-vpn-netguard.timer wired-vpn-netguard.service 2>/dev/null || true; }

resync_net() { # для отката
    netguard_stop
    [[ -x $LIB/net-restore.sh ]] && "$LIB/net-restore.sh"
}

# Сеть уже настроена именно так, менять ничего не придётся
dual_ip_ready() { # entry_ip exit_ip exit_gw
    [[ $(route_src) == "$2" ]] || return 1
    [[ ! -f $NETPLAN || "$1 $3" == "$(st ENTRY_LOCAL) $(st EXIT_GW)" ]]
}

setup_dual_ip() { # entry_ip exit_ip exit_gw → сайты видят exit_ip
    local entry=$1 exit_ip=$2 exit_gw=$3 dev id gw i pub1 pub2 good=0 cfg
    if [[ $(route_src) == "$exit_ip" && ! -f $NETPLAN ]]; then
        ok "Второй IP уже настроен на сервере и используется для выхода — сеть не меняю"
        return 0
    fi
    dev=$(ip -4 -o addr show | awk -v a="$entry" '{split($4,x,"/"); if (x[1]==a) {print $2; exit}}')
    [[ -n $dev ]] || die "адрес $entry не найден на сервере"
    command -v netplan >/dev/null || die "на сервере нет netplan. Настройте второй IP вручную по документации провайдера и запустите установку снова — она увидит готовую сеть."
    systemctl is-active -q systemd-networkd || die "сетью управляет не systemd-networkd — автоматически второй IP не настрою"
    id=$(netplan_id "$dev") || die "не нашёл интерфейс $dev в файлах netplan"
    gw=$(ip -4 route show default dev "$dev" | sed -n 's/.* via \([0-9.]*\).*/\1/p' | head -n1)
    [[ -n $gw ]] || gw=$(st ENTRY_GW)
    [[ -n $gw ]] || die "не нашёл шлюз главного адреса (ip route)"

    step "Настраиваю второй IP $exit_ip (вход остаётся на $entry)"
    if [[ $(route_src) != "$exit_ip" ]] && has_addr "$exit_ip"; then
        warn "Адрес $exit_ip уже есть на сервере — добавлю только маршруты"
    fi
    cfg=$(render_netplan "$id" "$entry" "$gw" "$exit_ip" "$exit_gw")
    if [[ -f $NETPLAN && $(<"$NETPLAN") == "$cfg" && $(route_src) == "$exit_ip" ]]; then ok "Второй IP уже настроен"; return 0; fi

    write_net_restore "$entry"
    tx_save "$NETPLAN"
    tx_undo resync_net
    # Сначала проба в /run. Если сервер перезагрузят до подтверждения, он поднимется с прежней сетью
    install -d -m 0755 "${NETPLAN_TRY%/*}"
    printf '%s\n' "$cfg" >"$NETPLAN_TRY"
    run netplan generate || die "netplan не принял настройки"
    netguard_start || die "не запустился таймер возврата сети — сеть не меняю"
    run netplan apply
    for ((i = 0; i < 20; i++)); do
        if [[ $(route_src) == "$exit_ip" ]] && out_has "via ${gw//./\\.} " ip -4 route get 1.1.1.1 from "$entry"; then good=1; break; fi
        sleep 1
    done
    ((good)) || die "маршруты не применились"
    pub1=$(public_ip_wait "$entry") || die "с главного адреса $entry нет выхода в интернет"
    pub2=$(public_ip_wait) || die "со второго адреса $exit_ip нет выхода в интернет. Проверьте адрес и шлюз в панели провайдера."
    [[ $pub1 != "$pub2" ]] || die "сайты видят один и тот же адрес $pub1 — второй IP не работает"
    ok "Вход: $pub1, сайты видят: $pub2"
    if ((!YES)); then
        say "  Откройте НОВОЕ окно и проверьте, что SSH к $pub1 работает."
        say "  Если не подтвердить за 90 секунд, сеть вернётся сама."
        printf '  SSH работает? Нажмите Enter: ' >&2
        read -r -t 90 _ <&3 || die "подтверждения нет"
    fi
    netguard_stop
    [[ -f $NETPLAN_TRY ]] || die "время вышло, таймер уже вернул прежнюю сеть. Запустите установку ещё раз."
    if put "$NETPLAN" 0600 root:root <"$NETPLAN_TRY"; then :; fi
    rm -f "$NETPLAN_TRY"
    ST[ENTRY_GW]=$gw
    ST[DUAL_IP]=1
    ST[EXIT_LOCAL]=$exit_ip
    ST[EXIT_GW]=$exit_gw
}

remove_dual_ip() {
    [[ -f $NETPLAN ]] || return 0
    step "Убираю второй IP из сети"
    tx_save "$NETPLAN"
    [[ -z $(st ENTRY_LOCAL) ]] || write_net_restore "$(st ENTRY_LOCAL)"
    rm -f "$NETPLAN"
    "$LIB/net-restore.sh" >>"$LOG" 2>&1 || true
    unset 'ST[DUAL_IP]' 'ST[EXIT_LOCAL]' 'ST[EXIT_GW]'
    ok "Сервер снова выходит с главного адреса"
}

ask_dual_ip() { # заполняет O_ENTRY_IP O_EXIT_IP O_EXIT_GW
    local def_exit def_gw
    ask O_ENTRY_IP "Главный IP сервера (к нему подключаются SSH и клиенты)" "$(default_entry_ip)" is_ipv4
    def_exit=$(st EXIT_LOCAL)
    [[ -n $def_exit ]] || def_exit=$(ip -4 -o addr show scope global | awk -v a="$O_ENTRY_IP" '{split($4,x,"/"); if (x[1]!=a && x[1] !~ /^(10|172|192\.168)\./) {print x[1]; exit}}')
    ask O_EXIT_IP "Второй IP (его увидят сайты)" "$def_exit" is_ipv4
    [[ $O_EXIT_IP != "$O_ENTRY_IP" ]] || die "второй IP должен отличаться от главного"
    def_gw=$(st EXIT_GW)
    [[ -n $def_gw ]] || def_gw=$(ip -4 route show default | sed -n 's/.* via \([0-9.]*\).*/\1/p' | head -n1)
    ask O_EXIT_GW "Шлюз второго IP (из панели провайдера)" "$def_gw" is_ipv4
    if ((YES && !O_NET_OK)) && ! dual_ip_ready "$O_ENTRY_IP" "$O_EXIT_IP" "$O_EXIT_GW"; then
        die "выход ip2 меняет сеть сервера, а в режиме --yes некому проверить, что SSH работает. Если согласны, добавьте --accept-net-change"
    fi
}

# ---------- WARP ----------
warp() { warp-cli --accept-tos "$@"; }

warp_trace() { curl -fsS -m 10 --socks5-hostname "127.0.0.1:$1" "$TRACE_URL" 2>/dev/null; }

warp_wait() { # порт → ответ Cloudflare, когда трафик пошёл через WARP
    local i t
    for ((i = 0; i < 40; i++)); do
        t=$(warp_trace "$1" || true)
        if grep -Eq '^warp=(on|plus)' <<<"$t"; then printf '%s' "$t"; return 0; fi
        sleep 1
    done
    return 1
}

# Отключить WARP и убедиться, что его порт ничего не выпускает. Иначе при сбое WARP сайты увидели бы IP сервера
warp_shut_when_off() { # порт
    local i t
    run warp disconnect
    for ((i = 0; i < 10; i++)); do
        sleep 1
        t=$(warp_trace "$1" || true)
        [[ -n $t ]] || return 0
        ! grep -q '^warp=off' <<<"$t" || return 1
    done
    warn "WARP не отключился, поэтому не проверил, что будет при его сбое"
}

# Выход mieru идёт через WARP, и другого пути у mita нет: если WARP упадёт, сайты не откроются
check_mieru_warp() { # порт IP_сервера
    local t ip cfg
    cfg=$(mita describe config 2>/dev/null || true)
    if [[ $cfg != *'"PROXY"'* || $cfg == *'"DIRECT"'* ]]; then bad "mita настроена мимо WARP: сайты увидят IP сервера. Запустите установку mieru ещё раз"; return 1; fi
    t=$(warp_trace "$1" || true)
    ip=$(sed -n 's/^ip=//p' <<<"$t")
    if ! grep -Eq '^warp=(on|plus)' <<<"$t"; then bad "WARP не отвечает: warp-cli status. Сайты через mieru сейчас не открываются, IP сервера им не виден"; return 1; fi
    if [[ $ip == "$2" ]]; then bad "Через WARP сайты видят IP сервера $ip"; return 1; fi
    ok "WARP: сайты видят $ip"
}

# Убрать WARP целиком: регистрацию, пакет, репозиторий, данные. Только если ставили его мы
warp_purge() {
    local i
    WARP_REG_LEFT=0
    if command -v warp-cli >/dev/null; then
        systemctl start warp-svc # без службы регистрацию не удалить
        for ((i = 0; i < 10; i++)); do warp status && break; sleep 0.5; done
        warp disconnect
        if warp registration show; then warp registration delete || WARP_REG_LEFT=1; fi
    fi
    DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 purge -y cloudflare-warp
    guard_remove warp-svc
    rm -f "$WARP_LIST" "$WARP_KEY" /var/lib/apt/lists/pkg.cloudflareclient.com_*
    rm -rf /var/lib/cloudflare-warp /var/log/cloudflare-warp
    ! pkg_installed cloudflare-warp
}

setup_warp() { # порт
    local port=$1 own i t tmp fpr
    own=$(port_owner t "$port")
    [[ -z $own || $own == warp-svc ]] || die "порт $port занят программой «$own»"
    if ! command -v warp-cli >/dev/null; then
        command -v gpg >/dev/null || apt_install gpg
        step "Ставлю Cloudflare WARP"
        tmp=$(mktemp -d)
        run curl -fsSL --proto '=https' --retry 3 -o "$tmp/key" https://pkg.cloudflareclient.com/pubkey.gpg
        fpr=$(gpg --homedir "$tmp" --batch --with-colons --show-keys "$tmp/key" 2>/dev/null | awk -F: '$1=="fpr"{print $10; exit}')
        [[ $fpr == "$WARP_KEY_FPR" ]] || { rm -rf "$tmp"; die "ключ репозитория Cloudflare не совпал с известным ($fpr)"; }
        tx_save "$WARP_LIST" "$WARP_KEY"
        gpg --homedir "$tmp" --batch --yes --dearmor -o "$tmp/key.gpg" "$tmp/key" 2>>"$LOG"
        install -m 0644 "$tmp/key.gpg" "$WARP_KEY"
        rm -rf "$tmp"
        printf 'deb [arch=%s signed-by=%s] https://pkg.cloudflareclient.com/ %s main\n' "$ARCH" "$WARP_KEY" "$OS_CODENAME" >"$WARP_LIST"
        chmod 644 "$WARP_LIST"
        tx_undo warp_purge
        apt_install cloudflare-warp || die "WARP не установился. Возможно, у Cloudflare нет пакета для «$OS_CODENAME»"
        ST[WARP_OURS]=1
    elif [[ $(st WARP_OURS) != 1 ]]; then
        # Чужой WARP: в обычном режиме он управляет всей сетью сервера — не трогаем без спроса
        if ! out_has 'mode: *(warp)?proxy' warp settings; then
            confirm "На сервере уже есть WARP в другом режиме. Перевести его в режим proxy?" n || die "WARP не изменён"
        fi
    fi
    if [[ $(st WARP_OURS) == 1 ]] && guard warp-svc; then run systemctl restart warp-svc; fi
    run systemctl enable --now warp-svc
    for ((i = 0; i < 30; i++)); do warp status >/dev/null 2>&1 && break; sleep 1; done
    warp registration show >/dev/null 2>&1 || run warp registration new || die "Cloudflare не зарегистрировал WARP"
    # Порядок важен: сначала proxy, потом connect. Иначе WARP заберёт всю сеть и SSH.
    run warp mode proxy
    run warp proxy port "$port"
    out_has 'mode: *(warp)?proxy' warp settings || die "WARP не перешёл в режим proxy — не подключаю, чтобы не потерять SSH"
    run warp connect
    t=$(warp_wait "$port") || die "WARP не подключился за 40 секунд"
    # Чужой WARP и тот, через который уже работает mieru, ради проверки не отключаем
    if [[ $(st WARP_OURS) == 1 && $(st MIERU_EXIT) != warp ]]; then
        warp_shut_when_off "$port" || die "при отключённом WARP его порт выпускает трафик с IP сервера — так оставлять нельзя"
        run warp connect
        t=$(warp_wait "$port") || die "WARP не подключился после проверки"
    fi
    ST[WARP_PORT]=$port
    ok "WARP работает, сайты видят $(sed -n 's/^ip=//p' <<<"$t")"
}

# ---------- mita ----------
render_mita() { # порт имя пароль выход entry_ip warp_port
    local deny="[\"${META_NETS// /\", \"}\"]"
    printf '{\n'
    # Два IP: ответы клиентам должны уходить с того же адреса, куда они подключились
    if [[ $4 == ip2 || $(st DUAL_IP) == 1 ]]; then printf '  "listenIPAddress": "%s",\n' "$5"; fi
    cat <<EOF
  "portBindings": [
    { "port": $1, "protocol": "TCP" },
    { "port": $1, "protocol": "UDP" }
  ],
  "users": [{ "name": "$2", "password": "$3" }],
  "loggingLevel": "INFO",
  "mtu": 1400,
  "dns": { "dualStack": "ONLY_IPv4" },
  "trafficPattern": {
    "lowEntropy": {
      "mode": "LOW_ENTROPY_MODE_56",
      "maskRotation": "LOW_ENTROPY_MASK_ROTATE_RIGHT_7"
    }
  },
  "egress": {
EOF
    if [[ $4 == warp ]]; then
        cat <<EOF
    "proxies": [{
      "name": "warp",
      "protocol": "SOCKS5_PROXY_PROTOCOL",
      "host": "127.0.0.1",
      "port": $6
    }],
    "rules": [
      { "ipRanges": $deny, "action": "REJECT" },
      { "ipRanges": ["*"], "domainNames": ["*"], "action": "PROXY", "proxyNames": ["warp"] }
    ]
  }
}
EOF
    else
        cat <<EOF
    "rules": [{ "ipRanges": $deny, "action": "REJECT" }]
  }
}
EOF
    fi
}

mita_running() { out_has RUNNING mita status; }

resync_mita() {
    guard_clean
    systemctl restart mita
    sleep 1
    [[ ${MITA_WAS_RUNNING:-0} == 1 ]] && mita start
    return 0
}

setup_mita_pkg() {
    local have="" tmp sha=$MITA_SHA_AMD64 file
    have=$(dpkg-query -W -f='${Version}' mita 2>/dev/null || true)
    if [[ -n $have ]] && dpkg --compare-versions "$have" ge "$MITA_VERSION"; then
        [[ $have == "$MITA_VERSION" ]] || warn "Установлена mita $have (новее проверенной $MITA_VERSION) — оставляю её"
        return 0
    fi
    step "Ставлю mita $MITA_VERSION"
    [[ $ARCH == amd64 ]] || sha=$MITA_SHA_ARM64
    file=mita_${MITA_VERSION}_$ARCH.deb
    tmp=$(mktemp -d)
    fetch "$file" "$sha" "https://github.com/enfein/mieru/releases/download/v$MITA_VERSION/$file" "$tmp/mita.deb"
    chmod 755 "$tmp"; chmod 644 "$tmp/mita.deb"
    # apt, а не dpkg: он умеет ждать, пока закончится автообновление
    run env DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get -o DPkg::Lock::Timeout=300 install -y --no-install-recommends "$tmp/mita.deb"
    rm -rf "$tmp"
    [[ -n $have ]] || ST[MITA_OURS]=1
}

# ---------- файлы для клиентов ----------
simple_ws() { [[ ${ST[TRANSPORT]:-ws} == ws && ${ST[WS_PROFILE]:-extended} == simple ]]; }

clash_rules() {
    cat <<'EOF'
rules:
  - IP-CIDR,127.0.0.0/8,DIRECT,no-resolve
  - IP-CIDR,10.0.0.0/8,DIRECT,no-resolve
  - IP-CIDR,172.16.0.0/12,DIRECT,no-resolve
  - IP-CIDR,192.168.0.0/16,DIRECT,no-resolve
EOF
    if [[ ${1:-} == simple ]]; then
        echo '  - IP-CIDR,169.254.0.0/16,DIRECT,no-resolve'
        echo '  - MATCH,WIRED'
        return
    fi
    cat <<'EOF'

  - GEOSITE,category-ru,DIRECT
  - DOMAIN-SUFFIX,ru,DIRECT
  - DOMAIN-SUFFIX,su,DIRECT
  - DOMAIN-SUFFIX,xn--p1ai,DIRECT

  - DOMAIN-SUFFIX,vk.com,DIRECT
  - DOMAIN-SUFFIX,yandex.com,DIRECT
  - DOMAIN-SUFFIX,habr.com,DIRECT

  # проверка IP: видит домашний адрес, а не VPN
  - DOMAIN-SUFFIX,ifconfig.me,DIRECT
  - DOMAIN-SUFFIX,ipinfo.io,DIRECT
  - DOMAIN-SUFFIX,ipify.org,DIRECT
  - DOMAIN-SUFFIX,ip.sb,DIRECT
  - DOMAIN-SUFFIX,whoer.net,DIRECT
  - DOMAIN-SUFFIX,icanhazip.com,DIRECT
  - DOMAIN-SUFFIX,checkip.amazonaws.com,DIRECT

  - GEOIP,RU,DIRECT
  - MATCH,WIRED
EOF
}

is_cf_ip() { # адрес из сетей Cloudflare?
    is_ipv4 "$1" || return 1
    local a b c d len ip net
    IFS=. read -r a b c d <<<"$1"
    ip=$((10#$a << 24 | 10#$b << 16 | 10#$c << 8 | 10#$d))
    for net in $CF_NETS; do
        IFS=./ read -r a b c d len <<<"$net"
        (((ip ^ (a << 24 | b << 16 | c << 8 | d)) >> (32 - len))) || return 0
    done
    return 1
}

doh_a() { # адрес_DoH домен [параметры curl...] — IPv4 домена
    local url=$1 d=$2
    shift 2
    curl -fsS -m 6 "$@" -H 'accept: application/dns-json' "$url?name=$d&type=A" 2>/dev/null |
        grep -oE '"data":[[:space:]]*"[0-9.]+"' | grep -oE '[0-9.]+' || true
}

zone_a() { # домен — то же у DNS-серверов самой зоны. Только если на сервере есть dig
    command -v dig >/dev/null || return 0
    local z=$1 ns="" s
    while [[ $z == *.* && -z $ns ]]; do
        ns=$(dig +short +time=2 +tries=1 NS "$z" @1.1.1.1 2>/dev/null | grep -iE '^[a-z0-9.-]+\.cloudflare\.com\.$' | sed 2q || true)
        z=${z#*.}
    done
    for s in $ns; do dig +short +time=2 +tries=1 A "$1" "@$s" 2>/dev/null | grep -E '^[0-9.]+$' || true; done
}

# Спрашиваем мимо DNS самого сервера: у него в кэше может быть старая запись
domain_ips() { # домен — все его IPv4 без повторов, порядок всегда один
    {
        doh_a https://1.1.1.1/dns-query "$1" &
        doh_a https://dns.google/resolve "$1" --resolve dns.google:443:8.8.8.8 &
        zone_a "$1" &
        wait
    } | sort -uV
}

# Адреса Cloudflare, на которые указывает домен. Всё остальное отбрасываем: без оранжевого облака домен
# указывает на сам сервер, а его адреса в профиле VLESS быть не должно
cf_refresh() {
    local d ip got="" all=()
    d=$(st DOMAIN)
    mapfile -t all < <(domain_ips "$d")
    for ip in "${all[@]}"; do if is_cf_ip "$ip"; then got+="${got:+ }$ip"; fi; done
    if ((${#all[@]} == 0)); then
        if [[ -n $(st CF_IPS) ]]; then
            warn "DNS не вернул IPv4. В профиле Clash остались прежние адреса домена."
        else
            warn "DNS не вернул IPv4. В vless-cf-* только общие адреса Cloudflare. Проверьте узел по имени домена из сети клиента."
        fi
        return 0
    fi
    ST[CF_IPS]=$got
    if [[ -n $got ]]; then
        got=$(cf_pool)
        ok "Адреса Cloudflare в профиле Clash: ${got// /, }"
    else warn "Среди IPv4 домена $d нет адресов Cloudflare. Проверьте DNS и режим Proxied. При прямом подключении виден IP сервера."; fi
}

# Адреса для профиля Clash без повторов: свои у домена (до шести), потом общие. Это только кандидаты,
# рабочий выбирает клиент из своей сети
cf_pool() {
    local ip pool=()
    read -ra pool <<<"$(st CF_IPS)"
    pool=("${pool[@]:0:6}")
    for ip in $CF_KNOWN; do [[ " ${pool[*]} " == *" $ip "* ]] || pool+=("$ip"); done
    echo "${pool[*]}"
}

clash_vless() { # имя адрес
    local tr
    tr=$(transport)
    cat <<EOF
  - name: $1
    type: vless
    server: $2
    port: 443
    uuid: $(st VLESS_UUID)
    network: $tr
    tls: true
    udp: true
    servername: $(st DOMAIN)
EOF
    simple_ws || echo '    client-fingerprint: chrome'
    echo '    skip-cert-verify: false'
    case $tr in
        xhttp) cat <<EOF ;; # mihomo понимает XHTTP с версии 1.19.22, это Clash Verge Rev 2.5.0
    alpn: [h2]
    xhttp-opts:
      path: $(st XHTTP_PATH)
      host: $(st DOMAIN)
      mode: auto
EOF
        grpc) cat <<EOF ;;
    grpc-opts:
      grpc-service-name: "$(st GRPC_SERVICE)"
EOF
        *) cat <<EOF ;;
    ws-opts:
      path: $(st WS_PATH)
      headers:
        Host: $(st DOMAIN)
EOF
    esac
}

list() { local s; printf -v s '%s, ' "$@"; printf '%s' "${s%, }"; } # a b c → a, b, c

clash_mieru() {
    cat <<EOF
  - name: mieru
    type: mieru
    server: $(st SERVER_PUBLIC)
    port: $(st MIERU_PORT)
    transport: TCP
    udp: true
    username: $(st MIERU_USER)
    password: $(st MIERU_PASS)
    multiplexing: MULTIPLEXING_LOW
    traffic-pattern: $TRAFFIC_PATTERN
EOF
}

clash_fallback() {
    # Берётся первый доступный узел. При выборе по скорости mieru мог бы забрать весь трафик.
    # DIRECT здесь быть не должно: Clash Verge помнит выбор из старых профилей.
    cat <<EOF

proxy-groups:
  - name: WIRED
    type: fallback
    proxies: [$(list "$@")]
    url: https://www.gstatic.com/generate_204
    interval: 120
    lazy: false
    tolerance: 50

EOF
}

render_simple_ws() { # mieru(0|1)
    cat <<'EOF'
# WIRED VPN. Внутри ключ доступа — не публикуйте этот файл.
mixed-port: 17893
allow-lan: false
mode: rule
ipv6: false
log-level: info
tun:
  enable: false

proxies:
EOF
    clash_vless "WIRED WS" "$(st DOMAIN)"
    if (($1)); then
        clash_mieru
        clash_fallback "WIRED WS" mieru
    else
        cat <<'EOF'

proxy-groups:
  - name: WIRED
    type: select
    proxies: [WIRED WS]

EOF
    fi
    clash_rules simple
}

render_clash() { # vless(0|1) mieru(0|1)
    if (($1)) && simple_ws; then
        render_simple_ws "$2"
        return
    fi
    local main=() ip
    # Напрямую, мимо VPN. Первым отвечает DoH или обычный DNS: если провайдер закрыл одно, работает другое
    local dns='["https://1.1.1.1/dns-query", "https://8.8.8.8/dns-query", 1.1.1.1, 8.8.8.8]'
    cat <<EOF
# Clash Verge Rev (ядро mihomo). Создано WIRED VPN. Внутри пароль — никому не показывайте.
ipv6: false

# Узел, выбранный вручную, после перезапуска не запоминается
profile:
  store-selected: false

# Без этого блока имена сайтов уходят в DNS провайдера
dns:
  enable: true
  ipv6: false
  enhanced-mode: fake-ip
  fake-ip-filter: ["*.lan", "*.local", "+.ru", "+.su", "+.xn--p1ai", "+.ntp.org", "time.windows.com"]
  default-nameserver: [1.1.1.1, 8.8.8.8]
  proxy-server-nameserver: $dns
  direct-nameserver: $dns
  nameserver: ["https://1.1.1.1/dns-query#WIRED", "https://8.8.8.8/dns-query#WIRED"]
  nameserver-policy:
    "geosite:category-ru": $dns
    "+.ru,+.su,+.xn--p1ai": $dns

proxies:
EOF
    if (($1)); then
        # Один и тот же сервер через разные адреса Cloudflare. DNS для них не нужен
        for ip in $(cf_pool); do
            main+=("vless-cf-$((${#main[@]} + 1))")
            clash_vless "${main[-1]}" "$ip"
        done
    fi
    if (($2)); then
        main+=(mieru)
        clash_mieru
    fi
    if (($1)); then
        main+=("vless-$(transport)")
        clash_vless "${main[-1]}" "$(st DOMAIN)"
    fi
    clash_fallback "${main[@]}"
    clash_rules
}

vless_link() {
    local d s net fp='&fp=chrome'
    if simple_ws; then fp=""; fi
    d=$(st DOMAIN) s=$(tr_secret "$(transport)")
    case $(transport) in
        xhttp) net="alpn=h2&type=xhttp&host=$d&path=%2F${s#/}&mode=auto" ;;
        grpc) net="alpn=h2&type=grpc&host=$d&serviceName=$s" ;;
        *) net="alpn=http%2F1.1&type=ws&host=$d&path=%2F${s#/}" ;;
    esac
    printf 'vless://%s@%s:443?encryption=none&security=tls&sni=%s%s&%s#wired-vless\n' "$(st VLESS_UUID)" "$d" "$d" "$fp" "$net"
}

mieru_link() {
    printf 'mierus://%s:%s@%s?handshake-mode=HANDSHAKE_STANDARD&mtu=1400&multiplexing=MULTIPLEXING_LOW&port=%s&profile=wired&protocol=TCP&traffic-pattern=%s\n' \
        "$(st MIERU_USER)" "$(st MIERU_PASS)" "$(st SERVER_PUBLIC)" "$(st MIERU_PORT)" "$TRAFFIC_PATTERN"
}

render_mieru_client() {
    cat <<EOF
{
  "profiles": [{
    "profileName": "wired",
    "user": { "name": "$(st MIERU_USER)", "password": "$(st MIERU_PASS)" },
    "servers": [{
      "ipAddress": "$(st SERVER_PUBLIC)",
      "portBindings": [{ "port": $(st MIERU_PORT), "protocol": "TCP" }]
    }],
    "mtu": 1400,
    "multiplexing": { "level": "MULTIPLEXING_LOW" },
    "handshakeMode": "HANDSHAKE_STANDARD",
    "trafficPattern": {
      "lowEntropy": {
        "mode": "LOW_ENTROPY_MODE_56",
        "maskRotation": "LOW_ENTROPY_MASK_ROTATE_RIGHT_7"
      }
    }
  }],
  "activeProfile": "wired",
  "rpcPort": 8964,
  "socks5Port": 1080,
  "loggingLevel": "INFO"
}
EOF
}

render_guest() (
    # Подстановка UUID действует только здесь. Секреты mieru принадлежат владельцу.
    ST[VLESS_UUID]=${ST[GUEST_UUID]}
    ST[WS_PROFILE]=simple
    case $1 in
        clash.yaml) render_clash 1 0 ;;
        vless.txt) vless_link ;;
    esac
)

write_guest_files() {
    tx_save "$CLIENT/guest-vless.txt" "$CLIENT/guest-clash.yaml"
    if [[ $(st VLESS) != 1 || -z $(st GUEST_UUID) ]]; then
        rm -f "$CLIENT/guest-vless.txt" "$CLIENT/guest-clash.yaml"
        return
    fi
    render_guest vless.txt >"$CLIENT/guest-vless.txt"
    render_guest clash.yaml >"$CLIENT/guest-clash.yaml"
}

write_client_files() {
    local v=0 m=0 f
    if [[ $(st VLESS) == 1 ]] && ! simple_ws; then cf_refresh; fi
    for f in vless.txt mieru.txt mieru-client.json clash.yaml; do tx_save "$CLIENT/$f"; done
    rm -f "$CLIENT"/{vless.txt,mieru.txt,mieru-client.json,clash.yaml}
    [[ $(st VLESS) != 1 ]] || { v=1; vless_link >"$CLIENT/vless.txt"; }
    [[ $(st MIERU) != 1 ]] || { m=1; mieru_link >"$CLIENT/mieru.txt"; render_mieru_client >"$CLIENT/mieru-client.json"; }
    ((v + m == 0)) || render_clash "$v" "$m" >"$CLIENT/clash.yaml"
    write_guest_files
    [[ -z $(st SUB_TOKEN)$(st GUEST_TOKEN) ]] || tx_undo sub_resync
    sub_sync || die "не записались файлы подписки в $SUB_ROOT (место на диске?)"
}

# ---------- подписка ----------
# Клиент сам скачивает свежий профиль по секретному адресу на домене VLESS. Токен = доступ к VPN, поэтому его
# нет в нашем журнале, в журналах nginx и в списке процессов
is_token() { [[ $1 =~ ^[0-9a-f]{48}$ ]]; }
sub_url()  { printf 'https://%s/sub/%s/%s' "$(st DOMAIN)" "${2:-$(st SUB_TOKEN)}" "$1"; } # файл [токен]
sub_link() { # ссылка, которая сразу открывает Clash
    local u
    u=$(sub_url clash.yaml)
    u=${u//:/%3A}
    printf 'clash://install-config?url=%s' "${u//\//%2F}"
}

nginx_group() { # группа, от которой работает nginx
    local u="" g=""
    read -r u g < <(nginx -T 2>/dev/null | sed -nE 's/^[[:space:]]*user[[:space:]]+([^;]+);.*/\1/p') || true
    u=${u:-www-data}
    printf '%s' "${g:-$(id -gn "$u" 2>/dev/null || echo www-data)}"
}

sub_install() { # токен, группа nginx, префикс файлов
    local t=$1 g=$2 prefix=$3 f
    is_token "$t" || return 1
    # nginx может открыть файл по адресу, но список папок не прочитает никто, кроме root
    install -d -m 0710 -o root -g "$g" "$SUB_ROOT" "$SUB_ROOT/$t" 2>/dev/null || return 1
    for f in clash.yaml vless.txt; do
        install -m 0640 -o root -g "$g" "$CLIENT/$prefix$f" "$SUB_ROOT/$t/$f.new" 2>/dev/null || return 1
        mv -f "$SUB_ROOT/$t/$f.new" "$SUB_ROOT/$t/$f" 2>/dev/null || return 1
    done
}

# Отдельная папка на каждый действующий токен. Устаревшие адреса удаляем после записи обоих профилей.
sub_sync() {
    local owner guest g
    owner=$(st SUB_TOKEN) guest=$(st GUEST_TOKEN)
    if [[ $(st VLESS) != 1 || -z $owner$guest ]]; then rm -rf -- "$SUB_ROOT"; return 0; fi
    if [[ -n $guest ]]; then
        [[ -n $(st GUEST_UUID) && $guest != "$owner" ]] || return 1
    fi
    g=$(nginx_group)
    if [[ -n $owner ]]; then sub_install "$owner" "$g" "" || return 1; fi
    if [[ -n $guest ]]; then sub_install "$guest" "$g" guest- || return 1; fi
    find "$SUB_ROOT" -mindepth 1 -maxdepth 1 ! -name "$owner" ! -name "$guest" -exec rm -rf -- {} + 2>/dev/null
}
sub_resync() { state_load; sub_sync; } # для отката: состояние и файлы клиентов уже вернулись

sub_get() { # файл токен [параметры curl...] — адрес идёт через stdin, иначе токен виден в списке процессов
    local u
    u=$(sub_url "$1" "$2")
    shift 2
    probe_https "$@" -K - <<<"url = \"$u\"" || true
}

check_sub_local() { # [токен префикс]
    local token=${1:-$(st SUB_TOKEN)} prefix=${2:-}
    local r=(-m 8 --resolve "$(st DOMAIN):443:127.0.0.1") f i good
    for f in clash.yaml vless.txt; do
        good=0
        for ((i = 0; i < 10; i++)); do # nginx перечитывает настройки не мгновенно
            if cmp -s "$CLIENT/$prefix$f" <(sub_get "$f" "$token" "${r[@]}"); then good=1; break; fi
            sleep 0.3
        done
        ((good)) || { bad "nginx не отдаёт файл подписки $f"; return 1; }
    done
    if [[ $prefix == guest- ]]; then ok "Подписка второго пользователя работает"
    else ok "Подписка владельца работает"; fi
}

check_sub_public() { # [токен] подсказки, не ошибка
    local c
    c=$(sub_get clash.yaml "${1:-$(st SUB_TOKEN)}" -m 15 -o /dev/null -w '%{http_code}')
    case $c in
        200) ok "Подписка открывается через Cloudflare" ;;
        403 | 429 | 503) warn "Cloudflare не пропустил запрос к подписке (код $c). Clash тоже не скачает: отключите для домена Bot Fight Mode и режим Under Attack." ;;
        *) warn "Подписка пока не открывается через Cloudflare (код ${c:-нет}). Что не так: wired-vpn status" ;;
    esac
}

show_subscription() {
    title "Подписка владельца для Clash / Mihomo — импортируйте ссылку в «Профили»"
    sub_url clash.yaml; echo
    note "Для клиентов с подпиской VLESS"
    sub_url vless.txt; echo
    note "добавить в Clash одним нажатием: вставьте в адресную строку браузера"
    sub_link; echo
    warn "Кто знает эти адреса, тот пользуется вашим VPN. Сменить: wired-vpn subscription --rotate"
}

# Оставить копию скрипта, чтобы потом работала команда wired-vpn
persist_self() {
    install -d -m 0755 "$LIB"
    if [[ $SELF != "$LIB/server.sh" ]]; then
        install -m 0755 "$SELF" "$LIB/server.sh"
        [[ ! -f ${SELF%/*}/success.txt ]] || install -m 0644 "${SELF%/*}/success.txt" "$LIB/success.txt"
    fi
    ln -sfn "$LIB/server.sh" /usr/local/sbin/wired-vpn
}

# ---------- команды ----------
cmd_install_vless() {
    local domain email cert decoy tr xport uuid secret through="" exit_mode strangers=none was was_tr="" ws_profile
    preflight
    say ""
    title "VLESS через Cloudflare"
    say "До установки в Cloudflare должно быть:"
    note "A-запись поддомена → IP этого сервера, облако оранжевое (Proxied)"
    note "SSL/TLS → режим Full (strict)"
    note "Network → WebSockets включены. Если выберете gRPC, то и gRPC"
    say ""
    say "Enter — согласиться со значением в [скобках]. В вопросах с вариантами введите цифру."
    say ""
    O_DOMAIN=${O_DOMAIN,,}
    ask O_DOMAIN "Домен для VLESS (например, test.example.com)" "$(st DOMAIN)" is_domain
    domain=$O_DOMAIN
    was=$(st DOMAIN)
    preflight_nginx "$domain"
    ask O_EMAIL "Email для Let's Encrypt (Enter или - — без почты)" "$(st LE_EMAIL -)" is_email
    email=$O_EMAIL
    if cert_ok "$domain"; then cert=$(st CERT_METHOD http); else
        choose O_CERT "Как подтвердить домен для Let's Encrypt?" "$(st CERT_METHOD http)" is_cert_method \
            "http|HTTP-01 — через порт 80 (проще; Always Use HTTPS выключить)" \
            "dns|DNS-01 — через Cloudflare API-токен (порт 80 не нужен)"
        cert=$O_CERT
        if [[ $cert == dns && ! -f $CF_INI && -z ${WIRED_CF_TOKEN:-} ]] && ((YES)); then die "для --cert dns нужна переменная окружения WIRED_CF_TOKEN"; fi
    fi
    choose_site
    decoy=$O_DECOY
    [[ $(st VLESS) != 1 ]] || was_tr=$(transport)
    choose_transport
    tr=$O_TRANSPORT
    # До появления WS_PROFILE все профили были расширенными. Не меняем их при обновлении.
    if [[ -n $O_WS_PROFILE ]]; then
        [[ $tr == ws ]] || die "--ws-profile применим только к WebSocket (--transport ws)"
        ws_profile=$O_WS_PROFILE
    elif [[ -n $was_tr ]]; then
        ws_profile=$(st WS_PROFILE extended)
    else
        ws_profile=simple
    fi
    ask O_XRAY_PORT "Внутренний порт Xray" "$(tr_port_default "$tr")" is_port
    xport=$O_XRAY_PORT
    choose O_EXIT "Куда выходить в интернет?" "$(st VLESS_EXIT direct)" is_exit_vless \
        "direct|Обычный выход — IP этого сервера" \
        "ip2|Второй IP — сайты видят второй IP (меняет сеть сервера)"
    exit_mode=$O_EXIT
    [[ $exit_mode != ip2 ]] || ask_dual_ip
    local own
    own=$(port_owner t "$xport")
    if [[ -n $own ]] && ! { [[ $own == xray* && $xport == "$(tr_port "$(transport)")" ]] && systemctl is-active -q wired-xray; }; then
        die "порт $xport занят программой «$own». Укажите другой: --xray-port"
    fi

    say ""
    fact "Домен" "$domain"
    fact "Способ" "$(tr_name "$tr")"
    fact "Выход" "$exit_mode"
    fact "Заглушка" "$([[ $O_SITE == page ]] && echo "простой сайт" || echo "переадресация на $decoy")"
    say ""
    confirm "Начать установку?" y || { say "Отменено, ничего не изменено."; return 0; }

    ensure_dirs
    tx_begin vless
    apt_install ca-certificates curl openssl unzip nginx certbot iproute2
    [[ $tr != grpc ]] || grpc_fits || grpc_refuse
    uuid=$(st VLESS_UUID)
    # Новые ключи — значит, новые секреты у всех способов: у невыбранных появятся, когда их выберут
    if [[ -z $uuid || $O_ROTATE == 1 ]]; then uuid=$(</proc/sys/kernel/random/uuid); unset 'ST[WS_PATH]' 'ST[XHTTP_PATH]' 'ST[GRPC_SERVICE]'; fi
    secret=$(tr_secret "$tr")
    secret=${secret:-$(tr_new "$tr")}

    if [[ $exit_mode == ip2 ]]; then
        setup_dual_ip "$O_ENTRY_IP" "$O_EXIT_IP" "$O_EXIT_GW"
        through=$O_EXIT_IP
        ST[ENTRY_LOCAL]=$O_ENTRY_IP
    elif [[ $(st DUAL_IP) == 1 ]]; then
        through=$(st ENTRY_LOCAL) # сеть сервера уже выходит со второго IP, а здесь просили главный
    fi

    fw_allow 80/tcp 443/tcp
    tx_undo resync_nginx
    setup_cert "$domain" "$email" "$cert"
    setup_xray "$xport" "$uuid" "$secret" "$through" "$tr" "$domain"

    step "Настраиваю nginx"
    # Блок «чужое имя» добавляем, только если на 443 нет других сайтов — иначе сломаем их
    if ! out_has '^[[:space:]]*listen[[:space:]]+([^;]*:)?443[[:space:];]' nginx_others; then
        if nginx_has_reject; then strangers=reject
        else # nginx в Ubuntu 22.04 старый и отказывать не умеет
            strangers=dummy
            [[ -f $ETC/dummy.crt ]] || run openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=localhost" -keyout "$ETC/dummy.key" -out "$ETC/dummy.crt"
        fi
    fi
    [[ $O_SITE != page ]] || site_create "$domain"
    { render_nginx_http "$domain"; render_nginx_https "$domain" "$secret" "$xport" "$decoy" "$strangers" "$(st SUB_TOKEN)" "$tr"; } >"$ETC/nginx.tmp"
    apply_nginx <"$ETC/nginx.tmp"
    rm -f "$ETC/nginx.tmp"
    check_vless_local "$domain" "$secret" "$O_SITE" "$tr" || die "проверка на сервере не прошла"

    [[ $was == "$domain" ]] || unset 'ST[CF_IPS]' # адреса были от другого домена
    ST[VLESS]=1 ST[DOMAIN]=$domain ST[LE_EMAIL]=$email ST[CERT_METHOD]=$cert ST[SITE]=$O_SITE
    ST[TRANSPORT]=$tr ST[WS_PROFILE]=$ws_profile ST[$(tr_port_key "$tr")]=$xport ST[$(tr_key "$tr")]=$secret ST[VLESS_UUID]=$uuid ST[VLESS_EXIT]=$exit_mode
    if [[ $O_SITE == redirect ]]; then ST[DECOY]=$decoy
    # Прежние сайты не забываем: удалять их надо вместе с VLESS
    elif [[ " $(st SITES) " != *" $domain "* ]]; then ST[SITES]="$(st SITES)${ST[SITES]:+ }$domain"; fi
    write_client_files
    state_save
    persist_self
    tx_commit
    check_vless_public "$domain" "$secret" "$O_SITE" "$tr"
    # Пока домен не открывается снаружи, радоваться рано: пусть на экране останется подсказка
    ((!PUBLIC_OK)) || celebrate
    fw_note "443/tcp и 80/tcp"
    say ""
    ok "VLESS установлен"
    if [[ -n $(st GUEST_UUID) ]]; then
        if [[ $was != "$domain" ]]; then
            note "У второго пользователя тоже сменился адрес подписки. Его ссылки доступны в пункте 7."
        elif [[ $was_tr != "$tr" || $O_ROTATE == 1 ]]; then
            note "Второму пользователю тоже нужно обновить профиль. Его ключ сохранён."
        fi
    fi
    if [[ -n $was && $was != "$domain" ]]; then
        warn "Домен сменился. Ссылки и адрес подписки с $was больше не работают, добавьте в клиенты новые"
        note "Сертификат $was оставлен (удалить: certbot delete --cert-name $was)"
        [[ " $(st SITES) " != *" $was "* ]] || note "Файлы сайта $was оставлены, удалятся вместе с VLESS"
    fi
    if [[ -n $was_tr && $was_tr != "$tr" ]]; then
        warn "Способ передачи сменился: $(tr_name "$was_tr") → $(tr_name "$tr"). Прежняя ссылка vless:// не работает, добавьте в клиенты новую"
        [[ -z $(st SUB_TOKEN) ]] || note "Адрес подписки прежний. Нажмите в Clash «обновить профиль», иначе он обновится сам в течение 12 часов"
        ((O_ROTATE)) || note "Ключи прежние: вернёте $(tr_name "$was_tr") — заработает и прежняя ссылка"
    fi
    [[ $tr != xhttp ]] || note "XHTTP понимают Clash Verge Rev от 2.5.0, v2rayN и другие клиенты на свежем Xray. Старый клиент обновите"
    [[ $O_SITE != page ]] || note "Файлы сайта можно заменить своими: $SITE_ROOT/$domain"
    if [[ -n $(st SUB_TOKEN) ]] && ((O_ROTATE)); then
        note "Адрес подписки прежний. Клиенты сами получат новые ключи. Сменить и адрес можно через wired-vpn subscription --rotate"
    fi
    show_after_install
}

apply_subscription_nginx() {
    local tr strangers=none
    tr=$(transport)
    # Сохраняем обработку чужих доменов, другие сайты могли появиться уже после установки.
    case $(cat "$NGX" 2>/dev/null) in *ssl_reject_handshake*) strangers=reject ;; *"$ETC/dummy.crt"*) strangers=dummy ;; esac
    { render_nginx_http "$(st DOMAIN)"
      render_nginx_https "$(st DOMAIN)" "$(tr_secret "$tr")" "$(tr_port "$tr")" "$(site_url)" "$strangers" "$(st SUB_TOKEN)" "$tr"; } >"$ETC/nginx.tmp"
    apply_nginx <"$ETC/nginx.tmp"
    rm -f "$ETC/nginx.tmp"
}

check_subscriptions() {
    if [[ -n $(st SUB_TOKEN) ]]; then
        check_sub_local || return 1
    fi
    if [[ -n $(st GUEST_TOKEN) ]]; then
        check_sub_local "$(st GUEST_TOKEN)" guest- || return 1
    fi
}

cmd_subscription() { # создать или обновить подписку, --rotate — новый адрес
    local token old backup
    [[ $(st VLESS) == 1 ]] || die "подписка работает через домен VLESS. Сначала установите его: wired-vpn install-vless"
    nginx -t >>"$LOG" 2>&1 || die "в настройках nginx ошибка. Сначала исправьте: nginx -t"
    old=$(st SUB_TOKEN)
    token=$old
    tx_begin subscription
    if ((O_ROTATE)) || ! is_token "$token"; then token=$(openssl rand -hex 24); fi
    is_token "$token" || die "не получилось создать токен"
    ST[SUB_TOKEN]=$token
    step "$( ((O_ROTATE)) && echo "Меняю адрес подписки" || echo "Обновляю подписку")"
    write_client_files
    tx_undo resync_nginx
    apply_subscription_nginx
    check_subscriptions || die "проверка подписки на сервере не прошла"
    if [[ -n $old && $old != "$token" ]]; then
        [[ $(sub_get clash.yaml "$old" -m 8 --resolve "$(st DOMAIN):443:127.0.0.1" -o /dev/null -w '%{http_code}') != 200 ]] || die "старый адрес всё ещё открывается"
        ok "Старый адрес больше не работает"
    fi
    state_save
    persist_self
    # Копия нужна была только для отката: внутри неё старый токен
    backup=$TX_DIR TX_DIR=""
    rm -rf -- "${backup:?}"
    tx_commit
    check_sub_public
    say ""
    show_subscription
}

# ---------- второй пользователь VLESS ----------
show_guest() {
    [[ -n $(st GUEST_UUID) && -n $(st GUEST_TOKEN) ]] || die "Сначала добавьте второго пользователя в пункте 7 меню wired-vpn"
    title "Второй пользователь VLESS — $(tr_name "$(transport)")"
    note "Clash / Mihomo — импортируйте эту ссылку и выберите профиль в разделе «Профили»"
    sub_url clash.yaml "$(st GUEST_TOKEN)"; echo
    note "Ссылка для импорта одного узла VLESS"
    cat "$CLIENT/guest-vless.txt"
    note "Файл на сервере — $CLIENT/guest-clash.yaml"
    warn "Передайте эти данные только второму пользователю. Они дают доступ к VPN."
}

cmd_guest() {
    local action=$1 old tr port secret through="" question
    [[ $(st VLESS) == 1 ]] || die "Сначала установите VLESS в пункте 1 меню wired-vpn"
    old=$(st GUEST_TOKEN)
    case $action in
        show) show_guest; return ;;
        add)
            if [[ -n $(st GUEST_UUID) ]]; then
                say "Второй пользователь уже добавлен. Ключ сохранён."
                if ((HAS_TTY)); then show_guest; fi
                return 0
            fi
            question="Создать отдельный ключ VLESS и подписку для второго пользователя?" ;;
        rotate)
            [[ -n $(st GUEST_UUID) ]] || die "Второй пользователь ещё не добавлен"
            question="Заменить ключ и ссылку второго пользователя? Старый профиль перестанет работать." ;;
        remove)
            if [[ -z $(st GUEST_UUID) ]]; then say "Второго пользователя нет."; return 0; fi
            question="Отключить второго пользователя и удалить его подписку?" ;;
        *) die "Выберите guest add, show, rotate или remove" ;;
    esac
    note "Xray перезапустится. Подключения могут ненадолго прерваться."
    if ((!YES)) && ! confirm "$question" n; then say "Отменено."; return 0; fi
    preflight
    nginx -t >>"$LOG" 2>&1 || die "в настройках nginx ошибка. Сначала исправьте: nginx -t"
    tr=$(transport) port=$(tr_port "$tr") secret=$(tr_secret "$tr")
    if [[ $(st VLESS_EXIT) == ip2 ]]; then through=$(st EXIT_LOCAL)
    elif [[ $(st DUAL_IP) == 1 ]]; then through=$(st ENTRY_LOCAL); fi
    tx_begin "guest-$action"
    if [[ $action == remove ]]; then
        unset 'ST[GUEST_UUID]' 'ST[GUEST_TOKEN]'
    else
        ST[GUEST_UUID]=$(</proc/sys/kernel/random/uuid)
        ST[GUEST_TOKEN]=$(openssl rand -hex 24)
        [[ -n ${ST[GUEST_UUID]} && ${ST[GUEST_UUID]} != "$(st VLESS_UUID)" ]] || die "не создан отдельный ключ"
        is_token "${ST[GUEST_TOKEN]}" || die "не создан адрес подписки"
    fi
    tx_undo resync_nginx
    setup_xray "$port" "$(st VLESS_UUID)" "$secret" "$through" "$tr" "$(st DOMAIN)"
    write_guest_files
    tx_undo sub_resync
    sub_sync || die "не записались файлы подписки"
    apply_subscription_nginx
    check_vless_local "$(st DOMAIN)" "$secret" "$(site_mode)" "$tr" || die "проверка VLESS не прошла"
    check_subscriptions || die "проверка подписок не прошла"
    if [[ -n $old && -d $SUB_ROOT/$old ]]; then die "не удалена прежняя подписка"; fi
    state_save
    persist_self
    tx_commit
    if [[ $action == remove ]]; then ok "Доступ второго пользователя отключён"; return 0; fi
    ok "Второй пользователь настроен"
    check_sub_public "$(st GUEST_TOKEN)"
    if ((HAS_TTY)); then show_guest; else note "Посмотреть ссылку на сервере — sudo wired-vpn guest show"; fi
}

variant_name() { case $1 in warp) echo "с WARP" ;; ip2) echo "с двумя IP" ;; *) echo "обычная" ;; esac; }

choose_variant() { # три варианта установки mieru → O_EXIT
    local pick="" now=1
    if [[ -z $O_EXIT ]] && ((!YES)); then
        case $(st MIERU_EXIT) in warp) now=2 ;; ip2) now=3 ;; esac
        item 1 "Обычная установка — сайты видят IP сервера"
        item 2 "С WARP — сайты видят адрес Cloudflare"
        item 3 "С двумя IP — клиенты подключаются к первому, сайты видят второй"
        ask pick "Выберите цифру" "$now" is_variant
        case $pick in 1) O_EXIT=direct ;; 2) O_EXIT=warp ;; 3) O_EXIT=ip2 ;; esac
    fi
    ask O_EXIT "Вариант установки (direct / warp / ip2)" "$(st MIERU_EXIT direct)" is_exit_mieru
}

cmd_install_mieru() {
    local port exit_mode pub user pass own warp_port foreign=0 src p
    preflight
    say ""
    title "mieru (сервер mita)"
    if command -v mita >/dev/null && [[ $(st MIERU) != 1 ]]; then
        foreign=1
        warn "На сервере уже есть mita, настроенная не этим установщиком."
        note "Её пользователи и порты будут заменены. Копия останется, при удалении всё вернётся."
        ((O_REPLACE_MITA)) || confirm "Заменить настройки mita?" n || { ((YES)) && die "добавьте --replace-mita, если согласны заменить"; say "Отменено."; return 0; }
    fi
    choose_variant
    exit_mode=$O_EXIT
    ask O_PORT "Порт mieru (TCP и UDP)" "$(st MIERU_PORT 30443)" is_port
    port=$O_PORT
    for p in t u; do
        own=$(port_owner "$p" "$port")
        [[ -z $own || $own == mita ]] || die "порт $port занят программой «$own»"
    done
    warp_port=$(st WARP_PORT $WARP_PORT_DEFAULT)
    if [[ $exit_mode == ip2 ]]; then
        ask_dual_ip
    elif [[ $exit_mode == warp ]] && ((!O_WARP_TOS)); then
        ((!YES)) || die "для WARP в режиме --yes нужен параметр --accept-warp-tos"
        say "  Условия Cloudflare: https://www.cloudflare.com/application/terms/"
        confirm "Вы принимаете условия Cloudflare WARP?" n || die "без согласия с условиями WARP не ставлю"
    fi
    src=${O_ENTRY_IP:-$(default_entry_ip)}
    is_ipv4 "$src" || die "не определил IPv4 сервера"
    if [[ -z $O_SERVER_IP ]]; then
        pub=$(st SERVER_PUBLIC)
        [[ -n $pub ]] || { if is_private_ip "$src"; then pub=$(public_ip "$src" || true); else pub=$src; fi; }
        ask O_SERVER_IP "IP сервера для клиентов" "$pub" is_ipv4
    fi
    is_ipv4 "$O_SERVER_IP" || die "неправильный --server-ip"

    say ""
    fact "Сервер" "$O_SERVER_IP:$port"
    fact "Вариант" "$(variant_name "$exit_mode")"
    say ""
    confirm "Начать установку?" y || { say "Отменено, ничего не изменено."; return 0; }

    ensure_dirs
    tx_begin mieru
    apt_install ca-certificates curl openssl iproute2
    MITA_WAS_RUNNING=0
    if command -v mita >/dev/null; then
        ! mita_running || MITA_WAS_RUNNING=1
        tx_save "$MITA_PB"
        tx_undo resync_mita
        if ((foreign)) && [[ -f $MITA_PB && ! -f $MITA_ORIG ]]; then
            install -m 0600 "$MITA_PB" "$MITA_ORIG"
            ST[MITA_ORIG_RUNNING]=$MITA_WAS_RUNNING
        fi
    else
        tx_undo mita_purge
    fi
    setup_mita_pkg
    sync_time

    # Сначала выход, потом mita: если WARP или второй IP не заработали, старые настройки останутся
    if [[ $exit_mode == ip2 ]]; then setup_dual_ip "$src" "$O_EXIT_IP" "$O_EXIT_GW"
    elif [[ -f $NETPLAN && $(st VLESS_EXIT) != ip2 ]]; then tx_undo resync_net; remove_dual_ip; fi
    if [[ $exit_mode == warp ]]; then setup_warp "$warp_port"; fi
    if [[ $exit_mode == direct && $(st DUAL_IP) == 1 ]]; then warn "Второй IP оставлен для VLESS, поэтому и mieru выходит с него"; fi
    ST[ENTRY_LOCAL]=$src

    user=$(st MIERU_USER)
    pass=$(st MIERU_PASS)
    if [[ -z $user || $O_ROTATE == 1 ]]; then user=u$(openssl rand -hex 4); pass=$(openssl rand -hex 16); fi
    step "Настраиваю mita"
    local changed=0
    if render_mita "$port" "$user" "$pass" "$exit_mode" "$src" "$warp_port" | put "$MITA_JSON" 0600 root:root; then changed=1; fi
    if guard mita; then run systemctl restart mita; fi
    systemctl is-active -q mita || run systemctl start mita
    for ((p = 0; p < 25; p++)); do mita status >/dev/null 2>&1 && break; sleep 0.2; done
    if ((changed || foreign)) || ! mita_running; then
        run mita replace config "$MITA_JSON" || die "mita не приняла конфиг"
        mita stop >>"$LOG" 2>&1 || true
        run mita start || die "mita не запустилась"
    fi
    if ! { wait_port t "$port" 10 && wait_port u "$port" 5 && mita_running; }; then die "mita не слушает порт $port"; fi
    ok "mita работает на порту $port (TCP и UDP)"
    # shellcheck disable=SC2046
    check_meta $(meta_services)
    if [[ $exit_mode == warp ]]; then check_mieru_warp "$warp_port" "$O_SERVER_IP" || die "проверка выхода через WARP не прошла"; fi
    fw_allow "$port/tcp" "$port/udp"
    # Порт сменили — старое правило больше не нужно
    if [[ -n $(st MIERU_PORT) && $(st MIERU_PORT) != "$port" ]]; then fw_revoke "$(st MIERU_PORT)/tcp" "$(st MIERU_PORT)/udp"; fi

    ST[MIERU]=1 ST[MIERU_PORT]=$port ST[MIERU_EXIT]=$exit_mode ST[MIERU_USER]=$user ST[MIERU_PASS]=$pass
    ST[SERVER_PUBLIC]=$O_SERVER_IP
    write_client_files
    state_save
    persist_self
    tx_commit
    if [[ $exit_mode != warp && $(st WARP_OURS) == 1 ]]; then warp disconnect >>"$LOG" 2>&1 || true; fi
    celebrate
    fw_note "$port/tcp и $port/udp"
    say ""
    ok "mieru установлен"
    show_after_install
}

# Через какие службы идёт трафик клиентов mieru. Чужой WARP не настраиваем, поэтому и не проверяем
meta_services() { if [[ ${1:-$O_EXIT} == warp && $(st WARP_OURS) == 1 ]]; then echo mita warp-svc; else echo mita; fi; }

# Без терминала вывод попадает в журналы cloud-init и панели, а в ссылках пароли
show_after_install() {
    if ((HAS_TTY)); then cmd_show; return 0; fi
    say "Ссылки сюда не печатаю: в них пароли, а этот вывод может сохраниться в журнале."
    say "Посмотреть их на сервере: sudo wired-vpn show"
}

cmd_show() {
    local shown=0
    say ""
    if [[ -f $CLIENT/vless.txt ]]; then
        shown=1
        title "Владелец — VLESS через $(tr_name "$(transport)")"
        cat "$CLIENT/vless.txt"
        say ""
    fi
    if [[ -f $CLIENT/mieru.txt ]]; then
        shown=1
        title "mieru — ссылка для клиентов:"
        cat "$CLIENT/mieru.txt"
        say ""
    fi
    if ((!shown)); then say "Пока ничего не установлено."; return 0; fi
    if [[ $(st VLESS) == 1 && -n $(st SUB_TOKEN) ]]; then show_subscription; say ""; fi
    title "Файлы на сервере (внутри пароли — не публикуйте):"
    note "$CLIENT/clash.yaml          профиль Clash / Mihomo"
    if [[ $(st VLESS) == 1 && -z $(st SUB_TOKEN) ]]; then
        note "Для Clash выберите пункт 6 «Подписка» в меню wired-vpn и импортируйте первую ссылку HTTPS."
    fi
    [[ ! -f $CLIENT/mieru-client.json ]] || note "$CLIENT/mieru-client.json   конфиг mieru.exe / mieru"
}

cmd_status() {
    local d days fails=0 t port tr
    say ""
    title "Состояние WIRED VPN $WV_VERSION"
    if [[ $(st VLESS) == 1 ]]; then
        d=$(st DOMAIN) tr=$(transport)
        note "VLESS ($d, способ: $(tr_name "$tr"))"
        if systemctl is-active -q wired-xray; then ok "Xray работает"; else bad "Xray не работает: journalctl -u wired-xray -n 50"; fails=1; fi
        if systemctl is-active -q nginx; then ok "nginx работает"; else bad "nginx не работает: journalctl -u nginx -n 50"; fails=1; fi
        if [[ -f /etc/letsencrypt/live/$d/fullchain.pem ]]; then
            days=$((($(date -d "$(openssl x509 -enddate -noout -in "/etc/letsencrypt/live/$d/fullchain.pem" | cut -d= -f2)" +%s) - $(date +%s)) / 86400))
            if ((days > 14)); then ok "Сертификат: ещё $days дн."; else bad "Сертификат: осталось $days дн. Проверьте: certbot renew --dry-run"; fails=1; fi
        else bad "Нет сертификата"; fails=1; fi
        check_vless_local "$d" "$(tr_secret "$tr")" "$(site_mode)" "$tr" || fails=1
        check_vless_public "$d" "$(tr_secret "$tr")" "$(site_mode)" "$tr"
        if [[ -n $(st GUEST_UUID) ]]; then note "Второй пользователь VLESS добавлен"; fi
        check_subscriptions || fails=1
        check_meta wired-xray
    fi
    if [[ $(st MIERU) == 1 ]]; then
        port=$(st MIERU_PORT)
        note "mieru (порт $port, установка: $(variant_name "$(st MIERU_EXIT)"))"
        if mita_running; then ok "mita работает"; else bad "mita не работает: journalctl -u mita -n 50"; fails=1; fi
        if wait_port t "$port" 1 && wait_port u "$port" 1; then ok "Порт $port слушается (TCP и UDP)"; else bad "Порт $port не слушается"; fails=1; fi
        if [[ $(timedatectl show -p NTPSynchronized --value 2>/dev/null) == yes ]]; then ok "Часы синхронизированы"; else warn "Часы не синхронизированы (timedatectl)"; fi
        case $(st MIERU_EXIT) in
            warp) check_mieru_warp "$(st WARP_PORT $WARP_PORT_DEFAULT)" "$(st SERVER_PUBLIC)" || fails=1 ;;
            *) if t=$(public_ip); then ok "Сайты видят $t"; else warn "Не удалось узнать внешний адрес"; fi ;;
        esac
        # shellcheck disable=SC2046
        check_meta $(meta_services "$(st MIERU_EXIT)")
    fi
    [[ $(st VLESS)$(st MIERU) == *1* ]] || say "Пока ничего не установлено."
    say "Журнал: $LOG    Резервные копии: $BACKUPS"
    return "$fails"
}

mita_purge() {
    systemctl stop mita
    DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 purge -y mita
    rm -rf /etc/mita
    guard_remove mita
}

# Откат этого не вернёт, поэтому удаляем в самом конце, когда всё остальное уже получилось
purge_vless() { # домен
    rm -rf "$LIB"/bin/xray-* "$ACME_ROOT"
    if ((O_PURGE)); then
        certbot delete --non-interactive --cert-name "$1" >>"$LOG" 2>&1 || true
        rm -f "$CF_INI"
        ok "Сертификат $1 удалён"
    else
        say "  Сертификат $1 оставлен (удалить: certbot delete --cert-name $1)"
    fi
}

remove_vless() {
    [[ $(st VLESS) == 1 ]] || return 0
    local s
    step "Удаляю VLESS"
    tx_save "$NGX" "$XRAY_UNIT" "$XRAY_WANTS" "$XRAY_JSON" "$LE_HOOK" "$ETC/dummy.crt" "$ETC/dummy.key"
    tx_undo resync_nginx
    tx_undo resync_xray
    tx_undo sub_resync
    systemctl disable --now wired-xray >>"$LOG" 2>&1 || true
    rm -rf -- "$SUB_ROOT"
    rm -f "$NGX" "$XRAY_UNIT" "$XRAY_JSON" "$LE_HOOK" "$ETC"/dummy.{crt,key}
    run systemctl daemon-reload
    if nginx -t >>"$LOG" 2>&1; then run systemctl reload-or-restart nginx; else warn "В чужих настройках nginx ошибка, не перезапускаю: nginx -t"; fi
    for s in $(st SITES); do site_remove "$s"; done
    fw_revoke 80/tcp 443/tcp
    unset 'ST[VLESS]' 'ST[DOMAIN]' 'ST[LE_EMAIL]' 'ST[CERT_METHOD]' 'ST[SITE]' 'ST[SITES]' 'ST[DECOY]' 'ST[XRAY_PORT]' 'ST[VLESS_UUID]' 'ST[WS_PATH]' 'ST[VLESS_EXIT]' 'ST[SUB_TOKEN]' 'ST[CF_IPS]' \
        'ST[TRANSPORT]' 'ST[WS_PROFILE]' 'ST[XHTTP_PATH]' 'ST[XHTTP_PORT]' 'ST[GRPC_SERVICE]' 'ST[GRPC_PORT]' \
        'ST[GUEST_UUID]' 'ST[GUEST_TOKEN]'
    ok "VLESS удалён. Пакеты nginx и certbot оставлены: ими могут пользоваться другие сайты."
}

remove_mieru() {
    [[ $(st MIERU) == 1 ]] || return 0
    step "Удаляю mieru"
    guard_remove mita
    if [[ -f $MITA_ORIG ]]; then
        mita stop >>"$LOG" 2>&1 || true
        run systemctl stop mita
        install -m 0644 -o mita -g mita "$MITA_ORIG" "$MITA_PB"
        run systemctl start mita
        sleep 1
        [[ $(st MITA_ORIG_RUNNING) != 1 ]] || run mita start
        rm -f "$MITA_ORIG"
        ok "Вернул прежние настройки mita"
    elif [[ $(st MITA_OURS) == 1 ]]; then
        mita_purge >>"$LOG" 2>&1 || true
        if pkg_installed mita; then bad "mita не удалилась. Выполните: apt-get purge mita"; LEFTOVERS=1; else ok "mita удалена"; fi
    else
        mita stop >>"$LOG" 2>&1 || true
        warn "mita была установлена до нас — остановил её, но пакет оставил"
    fi
    if [[ $(st WARP_OURS) == 1 ]]; then
        if warp_purge >>"$LOG" 2>&1; then ok "WARP удалён: регистрация, пакет, репозиторий и данные"
        else bad "WARP не удалился. Выполните: apt-get purge cloudflare-warp"; LEFTOVERS=1; fi
        ((!WARP_REG_LEFT)) || warn "Cloudflare не ответил на удаление регистрации. Ключ на сервере стёрт, пользоваться ей нельзя"
    fi
    fw_revoke "$(st MIERU_PORT)/tcp" "$(st MIERU_PORT)/udp"
    rm -f "$MITA_JSON"
    unset 'ST[MIERU]' 'ST[MIERU_PORT]' 'ST[MIERU_EXIT]' 'ST[MIERU_USER]' 'ST[MIERU_PASS]' 'ST[MITA_OURS]' 'ST[MITA_ORIG_RUNNING]' 'ST[WARP_OURS]' 'ST[WARP_PORT]' 'ST[SERVER_PUBLIC]'
}

cmd_uninstall() { # vless|mieru|all
    local what=${1:-all} gone=""
    case $what in vless | mieru | all) ;; *) die "что удалить: vless, mieru или all" ;; esac
    if [[ $(st VLESS)$(st MIERU) != *1* ]]; then
        say "Удалять нечего."
        remove_own_dirs # остатки прерванной установки
        return 0
    fi
    confirm "Удалить ($what)? Ссылки клиентов перестанут работать." "$( ((YES)) && echo y || echo n)" || { say "Отменено."; return 0; }
    [[ $what == mieru || $(st VLESS) != 1 ]] || gone=$(st DOMAIN)
    tx_begin "uninstall-$what"
    [[ $what == mieru ]] || remove_vless
    [[ $what == vless ]] || remove_mieru
    # Второй IP нужен, только пока им кто-то пользуется
    if [[ -f $NETPLAN && $(st VLESS_EXIT) != ip2 && $(st MIERU_EXIT) != ip2 ]]; then remove_dual_ip; fi
    write_client_files
    state_save
    tx_commit
    [[ -z $gone ]] || purge_vless "$gone"
    if [[ $(st VLESS)$(st MIERU) != *1* ]]; then
        remove_own_dirs
        ((LEFTOVERS)) || printf ' [%s  OK  %s] WIRED VPN удалён полностью\n' "$C_G" "$C_0" >&2
    fi
    if ((LEFTOVERS)); then err "удалено не всё, смотрите сообщения выше"; exit 1; fi
}

remove_own_dirs() {
    rm -rf "$ETC" "$LIB" "$SUB_ROOT"
    rm -f /usr/local/sbin/wired-vpn
    userdel "$RUN_USER" >>"$LOG" 2>&1 || true
    if ((O_PURGE)); then rm -rf "$BACKUPS" "$LOG"
    elif [[ -d $BACKUPS ]]; then say "  Резервные копии остались в $BACKUPS (в них есть ключи; удалить всё: --purge)"; fi
}

preflight() {
    detect_os
    command -v ss >/dev/null || apt_install iproute2
    command -v curl >/dev/null || apt_install curl ca-certificates
}

pause() { printf '\n%s::%s Enter — назад в меню ' "$C_B$C_A" "$C_0" >&2; read -r _ <&3 || exit 0; }

client_menu() {
    local pick
    if [[ $(st VLESS) != 1 ]]; then note "Сначала установите VLESS в пункте 1"; pause; return; fi
    title "Клиенты VLESS — $(tr_name "$(transport)")"
    item 1 "Владелец — показать ссылки и файлы"
    if [[ -n $(st GUEST_UUID) ]]; then
        item 2 "Второй пользователь — показать его профиль и ссылку"
        item 3 "Сменить ключ и ссылку второго пользователя"
        item 4 "Отключить второго пользователя"
    else
        item 2 "Добавить второго пользователя с отдельным ключом и подпиской"
    fi
    item 0 "Назад"
    printf '\n%s::%s Выберите пункт: ' "$C_B$C_A" "$C_0" >&2
    IFS= read -r pick <&3 || return 0
    case $pick in
        1) cmd_show ;;
        2)
            if [[ -n $(st GUEST_UUID) ]]; then bash "$SELF" guest show <&3 || true
            else bash "$SELF" guest add <&3 || true; fi ;;
        3) [[ -z $(st GUEST_UUID) ]] || bash "$SELF" guest rotate <&3 || true ;;
        4) [[ -z $(st GUEST_UUID) ]] || bash "$SELF" guest remove <&3 || true ;;
        *) return 0 ;;
    esac
    pause
}

cmd_menu() {
    local c
    while :; do
        state_load
        banner
        title "Установка"
        item 1 "VLESS через Cloudflare: установить или изменить"
        item 2 "mieru: установить или изменить (обычная, с WARP, с двумя IP)"
        title "Управление"
        item 3 "Показать ссылки и файлы владельца"
        item 4 "Проверить, всё ли работает"
        item 5 "Удалить"
        item 6 "Подписка владельца для Clash"
        item 7 "Клиенты VLESS — управление доступом"
        item 0 "Выход"
        printf '\n%s::%s Выберите пункт: ' "$C_B$C_A" "$C_0" >&2
        IFS= read -r c <&3 || return 0
        # Каждое действие — отдельный процесс: ошибка возвращает в меню, а не закрывает его
        case $c in
            1) bash "$SELF" install-vless <&3 || true; pause ;;
            2) bash "$SELF" install-mieru <&3 || true; pause ;;
            3) cmd_show; pause ;;
            4) bash "$SELF" status <&3 || true; pause ;;
            5)
                printf '%s::%s Что удалить: 1) VLESS  2) mieru  3) всё  0) назад: ' "$C_B$C_A" "$C_0" >&2
                IFS= read -r c <&3 || return 0
                case $c in 1) c=vless ;; 2) c=mieru ;; 3) c=all ;; *) continue ;; esac
                bash "$SELF" uninstall "$c" <&3 || true
                [[ -f $SELF ]] || return 0
                pause
                ;;
            6)
                c=1
                if [[ -n $(st SUB_TOKEN) ]]; then
                    printf '%s::%s Подписка: 1) показать и обновить  2) сменить адрес  0) назад: ' "$C_B$C_A" "$C_0" >&2
                    IFS= read -r c <&3 || return 0
                fi
                case $c in
                    1) bash "$SELF" subscription <&3 || true; pause ;;
                    2) bash "$SELF" subscription --rotate <&3 || true; pause ;;
                esac
                ;;
            7) client_menu ;;
            0 | q) return 0 ;;
            *) warn "Нет такого пункта" ;;
        esac
    done
}

cmd_help() {
    cat <<'EOF'
wired-vpn                        меню
wired-vpn install-vless [...]    VLESS через Cloudflare: WebSocket, XHTTP или gRPC
wired-vpn install-mieru [...]    mieru (mita), три варианта:
    --exit direct                  обычная установка, сайты видят IP сервера
    --exit warp                    с WARP, сайты видят адрес Cloudflare
    --exit ip2                     с двумя IP, сайты видят второй
wired-vpn show                   ссылки и файлы для клиентов
wired-vpn subscription           подписка для Clash: создать, обновить, показать адреса (нужен VLESS)
    --rotate                       новый адрес, старый перестанет работать
wired-vpn guest add              добавить второго пользователя VLESS с отдельным ключом и подпиской
wired-vpn guest show             показать только его ссылки
wired-vpn guest rotate           заменить его ключ и адрес подписки
wired-vpn guest remove           отключить его доступ
wired-vpn status                проверка
wired-vpn preview                показать финальную анимацию в терминале
wired-vpn uninstall [vless|mieru|all] [--purge]

Общие параметры:
  --yes                 не задавать вопросов
  --rotate              создать новые ключи (старые ссылки перестанут работать)
  --entry-ip IP  --exit-ip IP  --exit-gw IP     первый IP, второй IP и его шлюз (для --exit ip2)
  --accept-net-change   разрешить менять сеть сервера вместе с --yes (для --exit ip2)

VLESS:
  --exit direct|ip2
  --domain ДОМЕН  --email ПОЧТА  --cert http|dns  --xray-port 10000
  --transport ws        WebSocket (по умолчанию), нужен клиент с поддержкой VLESS + WS
  --transport xhttp     XHTTP, нужен свежий клиент: Clash Verge Rev от 2.5.0 или v2rayN
  --transport grpc      gRPC, сначала включите его в Cloudflare: Network → gRPC. Не для Ubuntu 22.04
                        При смене способа ключи не меняются. Без параметра остаётся прежний способ
  --ws-profile simple   WebSocket по домену без заданного отпечатка TLS (новые установки)
  --ws-profile extended WebSocket с несколькими адресами Cloudflare и прежними правилами
  --site page           посторонние видят простой сайт, установщик создаст его сам (так по умолчанию)
  --site redirect  --decoy URL      посторонние попадают на другой сайт
  Токен Cloudflare для --cert dns: переменная окружения WIRED_CF_TOKEN

mieru:
  --port 30443  --server-ip IP  --accept-warp-tos  --replace-mita

Без терминала (cloud-init, панель) --yes обязателен. Код выхода: 0 — готово, другой — ошибка,
изменения отменены. Журнал: /var/log/wired-vpn.log
EOF
}

parse_flags() {
    ARGS=()
    while (($#)); do
        case $1 in
            --yes | -y) YES=1 ;;
            --rotate) O_ROTATE=1 ;;
            --purge) O_PURGE=1 ;;
            --replace-mita) O_REPLACE_MITA=1 ;;
            --accept-warp-tos) O_WARP_TOS=1 ;;
            --accept-net-change) O_NET_OK=1 ;;
            --domain | --email | --cert | --transport | --ws-profile | --site | --decoy | --xray-port | --exit | --port | --server-ip | --entry-ip | --exit-ip | --exit-gw)
                (($# >= 2)) || die "у параметра $1 нет значения"
                case $1 in
                    --ws-profile)
                        [[ $2 == simple || $2 == extended ]] || die "для --ws-profile укажите simple или extended"
                        O_WS_PROFILE=$2 ;;
                    --domain) O_DOMAIN=$2 ;; --email) O_EMAIL=$2 ;; --cert) O_CERT=$2 ;; --site) O_SITE=$2 ;; --decoy) O_DECOY=$2 ;;
                    --transport) O_TRANSPORT=$2 ;; --xray-port) O_XRAY_PORT=$2 ;; --exit) O_EXIT=$2 ;; --port) O_PORT=$2 ;; --server-ip) O_SERVER_IP=$2 ;;
                    --entry-ip) O_ENTRY_IP=$2 ;; --exit-ip) O_EXIT_IP=$2 ;; --exit-gw) O_EXIT_GW=$2 ;;
                esac
                shift
                ;;
            -*) die "неизвестный параметр $1. Справка: wired-vpn help" ;;
            *) ARGS+=("$1") ;;
        esac
        shift
    done
}

main() {
    parse_flags "$@"
    local cmd=${ARGS[0]:-menu}
    [[ -z $O_WS_PROFILE || $cmd == install-vless ]] || die "--ws-profile применим только к install-vless"
    if [[ $cmd == guest ]]; then
        ((${#ARGS[@]} == 2 && !O_ROTATE)) || die "Выберите guest add, show, rotate или remove"
    fi
    case $cmd in help | --help | -h) cmd_help; return 0 ;; version) echo "$WV_VERSION"; return 0 ;; esac
    if [[ $cmd == preview ]]; then open_tty; celebrate; return 0; fi
    need_root
    trap 'on_err $? $LINENO' ERR
    trap on_signal INT TERM HUP
    touch "$LOG"
    chmod 600 "$LOG"
    open_tty
    case $cmd in
        menu) ((HAS_TTY)) || die "меню работает только в терминале. Без вопросов: install-mieru --yes или install-vless --domain ДОМЕН --yes" ;;
        install-vless | install-mieru | uninstall | subscription | guest)
            CMD=$cmd
            trap on_exit EXIT
            log "=== $CMD: начало, версия $WV_VERSION$( ((HAS_TTY)) || echo ", без терминала")"
            # subscription вопросов не задаёт, поэтому работает и без --yes
            [[ $CMD == subscription || ( $CMD == guest && ${ARGS[1]:-} == show ) ]] || ((HAS_TTY || YES)) || die "нет терминала, отвечать на вопросы некому. Добавьте --yes и нужные параметры (список: help)"
            exec 9>/run/wired-vpn.lock
            flock -n 9 || die "установщик уже запущен в другом окне"
            ;;
    esac
    state_load
    case $cmd in
        menu) cmd_menu ;;
        install-vless) cmd_install_vless ;;
        install-mieru) cmd_install_mieru ;;
        show) cmd_show ;;
        subscription) cmd_subscription ;;
        guest) cmd_guest "${ARGS[1]}" ;;
        status) trap - ERR; cmd_status ;;
        uninstall) cmd_uninstall "${ARGS[1]:-all}" ;;
        *) die "неизвестная команда «$cmd». Справка: wired-vpn help" ;;
    esac
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
