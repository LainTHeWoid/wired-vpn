#!/usr/bin/env bash
# WIRED VPN 0.1.0 — установка на сервер (Ubuntu 22.04+ / Debian 12+)
#
#   Схема 1: клиент → Cloudflare → nginx:443 (TLS) → Xray VLESS+WS 127.0.0.1:10000 → сайт
#   Схема 2: клиент → mita (mieru, TCP+UDP 30443)  → IP сервера | WARP | второй IP → сайт
#
# Меню:            wired-vpn
# Без вопросов:    wired-vpn install-vless --domain vpn.example.com --yes
#                  wired-vpn install-mieru --exit direct --yes
# Все команды:     wired-vpn help
#
# Секретов в этом файле нет: ключи и пароли создаются при установке
# и лежат на сервере в /etc/wired-vpn (доступ только у root).

set -Eeuo pipefail
umask 077
export LC_ALL=C.UTF-8
export HOME=${HOME:-/root} # cloud-init запускает команды без HOME

# ---------- версии и контрольные суммы ----------
readonly WV_VERSION="0.1.0"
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
O_DOMAIN="" O_EMAIL="" O_CERT="" O_DECOY="" O_XRAY_PORT=""
O_EXIT="" O_PORT="" O_SERVER_IP="" O_ENTRY_IP="" O_EXIT_IP="" O_EXIT_GW=""
O_REPLACE_MITA=0 O_WARP_TOS=0 O_NET_OK=0 O_ROTATE=0 O_PURGE=0
HAS_TTY=0   # есть ли кому отвечать на вопросы
LEFTOVERS=0 # при удалении что-то осталось
CMD=""

SELF=$(readlink -f "${BASH_SOURCE[0]}")
declare -A ST=()
TX_DIR=""
TX_PATHS=()
TX_UNDO=()

# ---------- вывод ----------
if [[ -t 2 ]]; then C_R=$'\e[31m' C_G=$'\e[32m' C_Y=$'\e[33m' C_B=$'\e[1m' C_0=$'\e[0m'; else C_R="" C_G="" C_Y="" C_B="" C_0=""; fi
log()  { [[ -w $LOG || -w ${LOG%/*} ]] && printf '%s %s\n' "$(date '+%F %T')" "$*" >>"$LOG" 2>/dev/null; return 0; }
say()  { printf '%s\n' "$*" >&2; }
step() { printf '%s==>%s %s\n' "$C_B" "$C_0" "$*" >&2; log "== $*"; }
ok()   { printf '  %s✔%s %s\n' "$C_G" "$C_0" "$*" >&2; log "ok $*"; }
warn() { printf '  %s!%s %s\n' "$C_Y" "$C_0" "$*" >&2; log "warn $*"; }
bad()  { printf '  %s✘%s %s\n' "$C_R" "$C_0" "$*" >&2; log "bad $*"; }
err()  { printf '%sОшибка:%s %s\n' "$C_R" "$C_0" "$*" >&2; log "ERROR $*"; }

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
    "$@" >>"$LOG" 2>&1 || rc=$?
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
        printf '%s%s: ' "$_ask_q" "${_ask_def:+ [$_ask_def]}" >&2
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
    printf '%s [%s]: ' "$1" "$([[ $def == y ]] && echo 'Y/n' || echo 'y/N')" >&2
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
    printf '%s\n' "$_ch_q" >&2
    for _ch_i in "${!_ch_vals[@]}"; do
        printf '  %s) %s\n' "$((_ch_i + 1))" "${_ch_labels[$_ch_i]}" >&2
    done
    while :; do
        printf 'Выберите цифру [%s]: ' "$_ch_defnum" >&2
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
        if out=$(apt-get -o APT::Update::Error-Mode=any update 2>&1); then log "ok apt-get update"; return 0; fi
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
    say "    Если у провайдера есть firewall в панели, откройте там: $*"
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

render_xray() { # порт uuid путь sendThrough
    local through=""
    [[ -z ${4:-} ]] || through=$'\n      "sendThrough": "'$4'",'
    cat <<EOF
{
  "log": { "loglevel": "warning", "access": "none" },
  "inbounds": [
    {
      "tag": "vless-ws",
      "listen": "127.0.0.1",
      "port": $1,
      "protocol": "vless",
      "settings": { "clients": [{ "id": "$2" }], "decryption": "none" },
      "streamSettings": { "network": "ws", "security": "none", "wsSettings": { "path": "$3" } }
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
Description=WIRED VPN: Xray VLESS+WebSocket (127.0.0.1)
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

setup_xray() { # порт uuid путь sendThrough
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
    ok "Xray работает на 127.0.0.1:$1"
    check_meta wired-xray
}

# ---------- nginx ----------
resync_nginx() { nginx -t && systemctl reload-or-restart nginx; }

# Все настройки nginx, кроме нашего файла
nginx_others() { nginx -T 2>/dev/null | awk -v ours="$NGX" '/^# configuration file /{f=$4; sub(/:$/,"",f)} f!=ours'; }

nginx_has_reject() { dpkg --compare-versions "$(nginx -v 2>&1 | sed -n 's|.*nginx/\([0-9.]*\).*|\1|p')" ge 1.19.4; }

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

render_nginx_https() { # домен путь порт заглушка чужие(none|reject|dummy)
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
    listen 443 ssl;
    server_name $1;
    server_tokens off;
    access_log off;

    ssl_certificate     /etc/letsencrypt/live/$1/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/$1/privkey.pem;
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_session_cache   shared:wiredvpn:5m;
    ssl_session_timeout 1d;
    ssl_session_tickets off;

    # только точный путь и только WebSocket — остальным заглушка
    location = $2 {
        if (\$http_upgrade !~* "^websocket\$") { return 302 $4; }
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
    location / { return 302 $4; }
}
EOF
}

apply_nginx() { # читает новый конфиг из stdin
    if put "$NGX" 0644 root:root; then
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
        [[ -f $NGX ]] || apply_nginx <"$ETC/nginx-http.tmp"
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

ws_code() { # домен путь [--resolve ...] → код ответа на WebSocket-запрос
    local d=$1 p=$2
    shift 2
    curl -sk --http1.1 -m 4 -o /dev/null -w '%{http_code}' "$@" -H 'Connection: Upgrade' -H 'Upgrade: websocket' \
        -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: d2lyZWQtdnBuLWNoZWNrIQ==' "https://$d$p" 2>/dev/null || true
}

check_vless_local() { # домен путь
    local r=(--resolve "$1:443:127.0.0.1") c
    c=$(curl -sk -m 8 -o /dev/null -w '%{http_code}' "${r[@]}" "https://$1/" 2>/dev/null || true)
    [[ $c == 302 ]] || { bad "Заглушка отвечает «$c», а должна 302"; return 1; }
    c=$(ws_code "$1" "$2" "${r[@]}")
    [[ $c == 101 ]] || { bad "WebSocket отвечает «$c», а должен 101"; return 1; }
    ok "nginx и Xray отвечают правильно (заглушка 302, WebSocket 101)"
}

check_vless_public() { # домен путь — подсказки, не ошибка
    local h code c
    h=$(curl -s -m 15 -o /dev/null -D - "https://$1/" 2>/dev/null | tr -d '\r' || true)
    code=$(sed -n '1s/^HTTP[^ ]* \([0-9]*\).*/\1/p' <<<"$h")
    if [[ -z $code ]]; then warn "https://$1 пока не открывается. Проверьте A-запись в Cloudflare (обновление DNS — до нескольких минут)."; return 0; fi
    if ! grep -qi '^cf-ray:' <<<"$h"; then warn "Домен отвечает мимо Cloudflare. Включите оранжевое облако (Proxied) у A-записи."; return 0; fi
    case $code in
        302) ;;
        521 | 522 | 523) warn "Cloudflare не достучался до сервера (ошибка $code): откройте порт 443, проверьте IP в A-записи."; return 0 ;;
        525 | 526) warn "Cloudflare не принял сертификат сервера (ошибка $code). Режим SSL должен быть Full (strict)."; return 0 ;;
        *) warn "Через Cloudflare пришёл ответ $code, а ожидался 302."; return 0 ;;
    esac
    c=$(ws_code "$1" "$2")
    if [[ $c == 101 ]]; then ok "Через Cloudflare всё работает (заглушка и WebSocket)"
    else warn "Сайт через Cloudflare открывается, а WebSocket — нет (код $c). Включите Network → WebSockets в Cloudflare."; fi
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
clash_rules() {
    cat <<'EOF'
rules:
  - IP-CIDR,127.0.0.0/8,DIRECT,no-resolve
  - IP-CIDR,10.0.0.0/8,DIRECT,no-resolve
  - IP-CIDR,172.16.0.0/12,DIRECT,no-resolve
  - IP-CIDR,192.168.0.0/16,DIRECT,no-resolve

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
  - MATCH,PROXY
EOF
}

render_clash() { # vless(0|1) mieru(0|1)
    local names=()
    cat <<'EOF'
# Clash Verge Rev (ядро mihomo). Создано WIRED VPN. Внутри пароль — никому не показывайте.
ipv6: false

# Без этого блока имена сайтов уходят в DNS провайдера
dns:
  enable: true
  ipv6: false
  enhanced-mode: fake-ip
  fake-ip-filter: ["*.lan", "*.local", "+.ru", "+.su", "+.xn--p1ai", "+.ntp.org", "time.windows.com"]
  default-nameserver: [77.88.8.8, 1.1.1.1]
  proxy-server-nameserver: [77.88.8.8, 1.1.1.1]
  direct-nameserver: [77.88.8.8, 77.88.8.1]
  nameserver: ["https://1.1.1.1/dns-query#PROXY", "https://8.8.8.8/dns-query#PROXY"]
  nameserver-policy:
    "geosite:category-ru": [77.88.8.8, 77.88.8.1]
    "+.ru,+.su,+.xn--p1ai": [77.88.8.8, 77.88.8.1]

proxies:
EOF
    if (($1)); then
        names+=(vless-ws)
        cat <<EOF
  - name: vless-ws
    type: vless
    server: $(st DOMAIN)
    port: 443
    uuid: $(st VLESS_UUID)
    network: ws
    tls: true
    udp: true
    servername: $(st DOMAIN)
    client-fingerprint: chrome
    skip-cert-verify: false
    ws-opts:
      path: $(st WS_PATH)
      headers:
        Host: $(st DOMAIN)
EOF
    fi
    if (($2)); then
        names+=(mieru)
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
    fi
    printf '\nproxy-groups:\n  - name: PROXY\n'
    if ((${#names[@]} == 2)); then
        printf '    type: fallback\n    proxies: [vless-ws, mieru]\n    url: https://www.gstatic.com/generate_204\n    interval: 60\n\n'
    else
        printf '    type: select\n    proxies: [%s, DIRECT]\n\n' "${names[0]}"
    fi
    clash_rules
}

vless_link() {
    local d
    d=$(st DOMAIN)
    printf 'vless://%s@%s:443?encryption=none&security=tls&sni=%s&fp=chrome&alpn=http%%2F1.1&type=ws&host=%s&path=%%2F%s#wired-vless\n' \
        "$(st VLESS_UUID)" "$d" "$d" "$d" "${ST[WS_PATH]#/}"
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

write_client_files() {
    local v=0 m=0 f
    for f in vless.txt mieru.txt mieru-client.json clash.yaml; do tx_save "$CLIENT/$f"; done
    rm -f "$CLIENT"/{vless.txt,mieru.txt,mieru-client.json,clash.yaml}
    [[ $(st VLESS) != 1 ]] || { v=1; vless_link >"$CLIENT/vless.txt"; }
    [[ $(st MIERU) != 1 ]] || { m=1; mieru_link >"$CLIENT/mieru.txt"; render_mieru_client >"$CLIENT/mieru-client.json"; }
    ((v + m == 0)) || render_clash "$v" "$m" >"$CLIENT/clash.yaml"
}

# Оставить копию скрипта, чтобы потом работала команда wired-vpn
persist_self() {
    install -d -m 0755 "$LIB"
    [[ $SELF == "$LIB/server.sh" ]] || install -m 0755 "$SELF" "$LIB/server.sh"
    ln -sfn "$LIB/server.sh" /usr/local/sbin/wired-vpn
}

# ---------- команды ----------
cmd_install_vless() {
    local domain email cert decoy xport uuid path through="" exit_mode strangers=none
    preflight
    say ""
    say "${C_B}VLESS + WebSocket + TLS через Cloudflare${C_0}"
    say "До установки в Cloudflare должно быть:"
    say "  • A-запись поддомена → IP этого сервера, облако оранжевое (Proxied)"
    say "  • SSL/TLS → режим Full (strict)"
    say "  • Network → WebSockets включены"
    say ""
    say "Enter — согласиться со значением в [скобках]. В вопросах с вариантами введите цифру."
    say ""
    O_DOMAIN=${O_DOMAIN,,}
    ask O_DOMAIN "Домен для VLESS (например, test.example.com)" "$(st DOMAIN)" is_domain
    domain=$O_DOMAIN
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
    ask O_DECOY "URL-заглушка для посторонних запросов" "$(st DECOY https://www.wikipedia.org/)" is_url
    decoy=$O_DECOY
    ask O_XRAY_PORT "Внутренний порт Xray" "$(st XRAY_PORT 10000)" is_port
    xport=$O_XRAY_PORT
    choose O_EXIT "Куда выходить в интернет?" "$(st VLESS_EXIT direct)" is_exit_vless \
        "direct|Обычный выход — IP этого сервера" \
        "ip2|Второй IP — сайты видят второй IP (меняет сеть сервера)"
    exit_mode=$O_EXIT
    [[ $exit_mode != ip2 ]] || ask_dual_ip
    local own
    own=$(port_owner t "$xport")
    if [[ -n $own ]] && ! { [[ $own == xray* && $xport == "$(st XRAY_PORT)" ]] && systemctl is-active -q wired-xray; }; then
        die "порт $xport занят программой «$own». Укажите другой: --xray-port"
    fi

    say ""
    say "Домен: $domain   Выход: $exit_mode   Заглушка: $decoy"
    confirm "Начать установку?" y || { say "Отменено, ничего не изменено."; return 0; }

    ensure_dirs
    tx_begin vless
    apt_install ca-certificates curl openssl unzip nginx certbot iproute2
    uuid=$(st VLESS_UUID)
    path=$(st WS_PATH)
    if [[ -z $uuid || $O_ROTATE == 1 ]]; then uuid=$(</proc/sys/kernel/random/uuid); path=/$(openssl rand -hex 10); fi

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
    setup_xray "$xport" "$uuid" "$path" "$through"

    step "Настраиваю nginx"
    # Блок «чужое имя» добавляем, только если на 443 нет других сайтов — иначе сломаем их
    if ! out_has '^[[:space:]]*listen[[:space:]]+([^;]*:)?443[[:space:];]' nginx_others; then
        if nginx_has_reject; then strangers=reject
        else # nginx в Ubuntu 22.04 старый и отказывать не умеет
            strangers=dummy
            [[ -f $ETC/dummy.crt ]] || run openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj "/CN=localhost" -keyout "$ETC/dummy.key" -out "$ETC/dummy.crt"
        fi
    fi
    { render_nginx_http "$domain"; render_nginx_https "$domain" "$path" "$xport" "$decoy" "$strangers"; } >"$ETC/nginx.tmp"
    apply_nginx <"$ETC/nginx.tmp"
    rm -f "$ETC/nginx.tmp"
    check_vless_local "$domain" "$path" || die "проверка на сервере не прошла"

    ST[VLESS]=1 ST[DOMAIN]=$domain ST[LE_EMAIL]=$email ST[CERT_METHOD]=$cert ST[DECOY]=$decoy
    ST[XRAY_PORT]=$xport ST[VLESS_UUID]=$uuid ST[WS_PATH]=$path ST[VLESS_EXIT]=$exit_mode
    write_client_files
    state_save
    persist_self
    tx_commit
    check_vless_public "$domain" "$path"
    fw_note "443/tcp и 80/tcp"
    say ""
    ok "${C_B}VLESS установлен${C_0}"
    show_after_install
}

variant_name() { case $1 in warp) echo "с WARP" ;; ip2) echo "с двумя IP" ;; *) echo "обычная" ;; esac; }

choose_variant() { # три варианта установки mieru → O_EXIT
    local pick="" now=1
    if [[ -z $O_EXIT ]] && ((!YES)); then
        case $(st MIERU_EXIT) in warp) now=2 ;; ip2) now=3 ;; esac
        say "  1) Обычная установка — сайты видят IP сервера"
        say "  2) С WARP — сайты видят адрес Cloudflare"
        say "  3) С двумя IP — клиенты подключаются к первому, сайты видят второй"
        ask pick "Выберите цифру" "$now" is_variant
        case $pick in 1) O_EXIT=direct ;; 2) O_EXIT=warp ;; 3) O_EXIT=ip2 ;; esac
    fi
    ask O_EXIT "Вариант установки (direct / warp / ip2)" "$(st MIERU_EXIT direct)" is_exit_mieru
}

cmd_install_mieru() {
    local port exit_mode pub user pass own warp_port foreign=0 src p
    preflight
    say ""
    say "${C_B}mieru (сервер mita)${C_0}"
    if command -v mita >/dev/null && [[ $(st MIERU) != 1 ]]; then
        foreign=1
        warn "На сервере уже есть mita, настроенная не этим установщиком."
        say "    Её пользователи и порты будут заменены. Копия останется, при удалении всё вернётся."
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
    say "Сервер: $O_SERVER_IP:$port   Вариант: $(variant_name "$exit_mode")"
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
    fw_note "$port/tcp и $port/udp"
    say ""
    ok "${C_B}mieru установлен${C_0}"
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
        say "${C_B}VLESS — ссылка для телефона и Clash:${C_0}"
        cat "$CLIENT/vless.txt"
        say ""
    fi
    if [[ -f $CLIENT/mieru.txt ]]; then
        shown=1
        say "${C_B}mieru — ссылка для клиентов:${C_0}"
        cat "$CLIENT/mieru.txt"
        say ""
    fi
    if ((!shown)); then say "Пока ничего не установлено."; return 0; fi
    say "Файлы на сервере (внутри пароли — не публикуйте):"
    say "  $CLIENT/clash.yaml          профиль Clash Verge Rev"
    [[ ! -f $CLIENT/mieru-client.json ]] || say "  $CLIENT/mieru-client.json   конфиг mieru.exe / mieru"
}

cmd_status() {
    local d days fails=0 t port
    say ""
    say "${C_B}Состояние WIRED VPN $WV_VERSION${C_0}"
    if [[ $(st VLESS) == 1 ]]; then
        d=$(st DOMAIN)
        say "VLESS ($d)"
        if systemctl is-active -q wired-xray; then ok "Xray работает"; else bad "Xray не работает: journalctl -u wired-xray -n 50"; fails=1; fi
        if systemctl is-active -q nginx; then ok "nginx работает"; else bad "nginx не работает: journalctl -u nginx -n 50"; fails=1; fi
        if [[ -f /etc/letsencrypt/live/$d/fullchain.pem ]]; then
            days=$((($(date -d "$(openssl x509 -enddate -noout -in "/etc/letsencrypt/live/$d/fullchain.pem" | cut -d= -f2)" +%s) - $(date +%s)) / 86400))
            if ((days > 14)); then ok "Сертификат: ещё $days дн."; else bad "Сертификат: осталось $days дн. Проверьте: certbot renew --dry-run"; fails=1; fi
        else bad "Нет сертификата"; fails=1; fi
        check_vless_local "$d" "$(st WS_PATH)" || fails=1
        check_vless_public "$d" "$(st WS_PATH)"
        check_meta wired-xray
    fi
    if [[ $(st MIERU) == 1 ]]; then
        port=$(st MIERU_PORT)
        say "mieru (порт $port, установка: $(variant_name "$(st MIERU_EXIT)"))"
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

remove_vless() {
    [[ $(st VLESS) == 1 ]] || return 0
    local d
    d=$(st DOMAIN)
    step "Удаляю VLESS"
    tx_save "$NGX" "$XRAY_UNIT" "$XRAY_WANTS" "$XRAY_JSON" "$LE_HOOK"
    tx_undo resync_nginx
    tx_undo resync_xray
    systemctl disable --now wired-xray >>"$LOG" 2>&1 || true
    rm -f "$NGX" "$XRAY_UNIT" "$XRAY_JSON" "$LE_HOOK" "$ETC"/dummy.{crt,key}
    run systemctl daemon-reload
    if nginx -t >>"$LOG" 2>&1; then run systemctl reload-or-restart nginx; else warn "В чужих настройках nginx ошибка, не перезапускаю: nginx -t"; fi
    rm -rf "$LIB"/bin/xray-* "$ACME_ROOT"
    if ((O_PURGE)); then
        certbot delete --non-interactive --cert-name "$d" >>"$LOG" 2>&1 || true
        rm -f "$CF_INI"
        ok "Сертификат $d удалён"
    else
        say "  Сертификат $d оставлен (удалить: certbot delete --cert-name $d)"
    fi
    fw_revoke 80/tcp 443/tcp
    unset 'ST[VLESS]' 'ST[DOMAIN]' 'ST[LE_EMAIL]' 'ST[CERT_METHOD]' 'ST[DECOY]' 'ST[XRAY_PORT]' 'ST[VLESS_UUID]' 'ST[WS_PATH]' 'ST[VLESS_EXIT]'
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
    local what=${1:-all}
    case $what in vless | mieru | all) ;; *) die "что удалить: vless, mieru или all" ;; esac
    if [[ $(st VLESS)$(st MIERU) != *1* ]]; then
        say "Удалять нечего."
        remove_own_dirs # остатки прерванной установки
        return 0
    fi
    confirm "Удалить ($what)? Ссылки клиентов перестанут работать." "$( ((YES)) && echo y || echo n)" || { say "Отменено."; return 0; }
    tx_begin "uninstall-$what"
    [[ $what == mieru ]] || remove_vless
    [[ $what == vless ]] || remove_mieru
    # Второй IP нужен, только пока им кто-то пользуется
    if [[ -f $NETPLAN && $(st VLESS_EXIT) != ip2 && $(st MIERU_EXIT) != ip2 ]]; then remove_dual_ip; fi
    write_client_files
    state_save
    tx_commit
    if [[ $(st VLESS)$(st MIERU) != *1* ]]; then
        remove_own_dirs
        ((LEFTOVERS)) || printf '  %s✔%s WIRED VPN удалён полностью\n' "$C_G" "$C_0" >&2
    fi
    if ((LEFTOVERS)); then err "удалено не всё, смотрите сообщения выше"; exit 1; fi
}

remove_own_dirs() {
    rm -rf "$ETC" "$LIB"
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

pause() { printf '\nEnter — назад в меню ' >&2; read -r _ <&3 || exit 0; }

cmd_menu() {
    local c
    while :; do
        state_load
        say ""
        say "${C_B}┌──────────────────────────────────────────────┐${C_0}"
        say "${C_B}│  WIRED VPN $WV_VERSION                             │${C_0}"
        say "${C_B}└──────────────────────────────────────────────┘${C_0}"
        say "  VLESS: $([[ $(st VLESS) == 1 ]] && echo "установлен ($(st DOMAIN))" || echo "нет")    mieru: $([[ $(st MIERU) == 1 ]] && echo "установлен ($(variant_name "$(st MIERU_EXIT)"))" || echo "нет")"
        say ""
        say "  1) VLESS через Cloudflare: установить или изменить"
        say "  2) mieru: установить или изменить (обычная, с WARP, с двумя IP)"
        say "  3) Показать ссылки и файлы для клиентов"
        say "  4) Проверить, всё ли работает"
        say "  5) Удалить"
        say "  0) Выход"
        printf 'Выберите пункт: ' >&2
        IFS= read -r c <&3 || return 0
        # Каждое действие — отдельный процесс: ошибка возвращает в меню, а не закрывает его
        case $c in
            1) bash "$SELF" install-vless <&3 || true; pause ;;
            2) bash "$SELF" install-mieru <&3 || true; pause ;;
            3) cmd_show; pause ;;
            4) bash "$SELF" status <&3 || true; pause ;;
            5)
                printf 'Что удалить: 1) VLESS  2) mieru  3) всё  0) назад: ' >&2
                IFS= read -r c <&3 || return 0
                case $c in 1) c=vless ;; 2) c=mieru ;; 3) c=all ;; *) continue ;; esac
                bash "$SELF" uninstall "$c" <&3 || true
                [[ -f $SELF ]] || return 0
                pause
                ;;
            0 | q) return 0 ;;
            *) warn "Нет такого пункта" ;;
        esac
    done
}

cmd_help() {
    cat <<'EOF'
wired-vpn                        меню
wired-vpn install-vless [...]    VLESS + WebSocket + TLS через Cloudflare
wired-vpn install-mieru [...]    mieru (mita), три варианта:
    --exit direct                  обычная установка, сайты видят IP сервера
    --exit warp                    с WARP, сайты видят адрес Cloudflare
    --exit ip2                     с двумя IP, сайты видят второй
wired-vpn show                   ссылки и файлы для клиентов
wired-vpn status                 проверка
wired-vpn uninstall [vless|mieru|all] [--purge]

Общие параметры:
  --yes                 не задавать вопросов
  --rotate              создать новые ключи (старые ссылки перестанут работать)
  --entry-ip IP  --exit-ip IP  --exit-gw IP     первый IP, второй IP и его шлюз (для --exit ip2)
  --accept-net-change   разрешить менять сеть сервера вместе с --yes (для --exit ip2)

VLESS:
  --exit direct|ip2
  --domain ДОМЕН  --email ПОЧТА  --cert http|dns  --decoy URL  --xray-port 10000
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
            --domain | --email | --cert | --decoy | --xray-port | --exit | --port | --server-ip | --entry-ip | --exit-ip | --exit-gw)
                (($# >= 2)) || die "у параметра $1 нет значения"
                case $1 in
                    --domain) O_DOMAIN=$2 ;; --email) O_EMAIL=$2 ;; --cert) O_CERT=$2 ;; --decoy) O_DECOY=$2 ;;
                    --xray-port) O_XRAY_PORT=$2 ;; --exit) O_EXIT=$2 ;; --port) O_PORT=$2 ;; --server-ip) O_SERVER_IP=$2 ;;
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
    case $cmd in help | --help | -h) cmd_help; return 0 ;; version) echo "$WV_VERSION"; return 0 ;; esac
    need_root
    trap 'on_err $? $LINENO' ERR
    trap on_signal INT TERM HUP
    touch "$LOG"
    chmod 600 "$LOG"
    open_tty
    case $cmd in
        menu) ((HAS_TTY)) || die "меню работает только в терминале. Без вопросов: install-mieru --yes или install-vless --domain ДОМЕН --yes" ;;
        install-vless | install-mieru | uninstall)
            CMD=$cmd
            trap on_exit EXIT
            log "=== $CMD: начало, версия $WV_VERSION$( ((HAS_TTY)) || echo ", без терминала")"
            ((HAS_TTY || YES)) || die "нет терминала, отвечать на вопросы некому. Добавьте --yes и нужные параметры (список: help)"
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
        status) trap - ERR; cmd_status ;;
        uninstall) cmd_uninstall "${ARGS[1]:-all}" ;;
        *) die "неизвестная команда «$cmd». Справка: wired-vpn help" ;;
    esac
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
