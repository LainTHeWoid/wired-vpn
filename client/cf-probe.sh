#!/bin/sh
# WIRED VPN 0.2.5 — какие адреса Cloudflare открываются из вашей сети (Linux, macOS; для Windows — cf-probe.ps1)
#
#   sh cf-probe.sh --domain notes.example.com --path /секретный-путь
#   sh cf-probe.sh --write-clash clash.yaml       домен и путь возьмёт из профиля
#
# Для XHTTP и gRPC путь не нужен: проверяется, открывается ли через этот адрес сайт домена.
#
# Запускайте на своём компьютере с выключенным VPN. Сервер эту проверку не заменит: он в другой сети,
# а провайдеры закрывают разные адреса. Ничего, кроме файла из --write-clash, скрипт не меняет.
set -u
LC_ALL=C
export LC_ALL

# Те же списки, что в server.sh. Сети: https://www.cloudflare.com/ips-v4
SEEDS="104.21.29.85 172.67.148.165 188.114.96.0 188.114.97.0 104.21.32.1 172.67.160.1"
NETS="173.245.48.0/20 103.21.244.0/22 103.22.200.0/22 103.31.4.0/22 141.101.64.0/18 108.162.192.0/18 190.93.240.0/20 188.114.96.0/20 197.234.240.0/22 198.41.128.0/17 162.158.0.0/15 104.16.0.0/13 104.24.0.0/14 172.64.0.0/13 131.0.72.0/22"
TIMEOUT=3 # секунд на один адрес
JOBS=32   # проверок одновременно
KEEP=8    # столько адресов попадёт в профиль

note() { printf '%s\n' "$*" >&2; }
die() { note "Ошибка: $*"; exit 2; }
usage() {
    cat <<'EOF'
Проверяет ответ сайта или Upgrade WebSocket через Cloudflare. Передачу данных VLESS не проверяет.
Запускайте с выключенным VPN.

  --domain ДОМЕН        домен VLESS
  --path /ПУТЬ          секретный путь WebSocket: в ссылке vless:// это path (%2F — это /).
                        Для XHTTP и gRPC не нужен: без него проверяется, открывается ли сайт домена
  --write-clash ФАЙЛ    оставить в профиле Clash только рабочие адреса, прежний файл сохранить как ФАЙЛ.bak.
                        --domain и --path тогда не нужны, они есть в профиле
  --force               менять профиль, даже если похоже, что VPN включён

Печатает рабочие адреса и задержку, быстрые сверху. Код выхода: 0 — есть рабочие, 1 — нет, 2 — ошибка.
EOF
}

# ---------- откуда берутся адреса ----------
net_curl() { curl -q -s --noproxy '*' "$@" 2>/dev/null; } # без .curlrc и системного прокси

doh() { # адрес_сервиса — IPv4 домена
    net_curl -m 4 -H 'accept: application/dns-json' "$1?name=$domain&type=A" |
        grep -oE '"data": *"[0-9.]+"' | grep -oE '[0-9.]+'
}

doh_quad9() { # 9.9.9.9 понимает только HTTP/2 и двоичный DNS
    q=$({
        printf '\0\0\1\0\0\1\0\0\0\0\0\0'
        for label in $(printf '%s' "$domain" | tr . ' '); do
            # shellcheck disable=SC2059 # первый байт — длина имени
            printf "\\$(printf %03o "${#label}")"
            printf '%s' "$label"
        done
        printf '\0\0\1\0\1'
    } | base64 | tr -d '\n=' | tr '+/' '-_')
    # Ответ типа A: тип 1, класс 1, срок, длина 4 и сам адрес
    net_curl -m 4 --http2 -H 'accept: application/dns-message' "https://9.9.9.9/dns-query?dns=$q" |
        od -An -v -tu1 | tr -s ' \n' ' ' | grep -oE ' 0 1 0 1( [0-9]+){4} 0 4( [0-9]+){4}' |
        awk '{ print $(NF - 3) "." $(NF - 2) "." $(NF - 1) "." $NF }'
}

zone_dns() { # DNS-серверы самой зоны, если есть dig
    command -v dig >/dev/null 2>&1 || return 0
    z=$domain ns=''
    while [ -z "$ns" ]; do
        case $z in *.*) ;; *) return 0 ;; esac
        ns=$(dig +short +time=2 +tries=1 NS "$z" @1.1.1.1 2>/dev/null | grep -iE '^[a-z0-9.-]+\.cloudflare\.com\.$' | head -n 2)
        z=${z#*.}
    done
    for s in $ns; do dig +short +time=2 +tries=1 A "$domain" "@$s" 2>/dev/null; done
}

sample() { # случайные адреса из сетей Cloudflare: больше из тех, где чаще отвечают сайты клиентов
    printf '%s\n' "$NETS" | tr ' ' '\n' | awk -v seed="$(($(date +%s) + $$))" '
        BEGIN { srand(seed) }
        {
            split($0, a, /[.\/]/)
            n = /^(104|172)/ ? 12 : /^(103\.21|162|188|190|198)/ ? 5 : 1
            while (n-- > 0) {
                v = ((a[1] * 256 + a[2]) * 256 + a[3]) * 256 + a[4] + int(rand() * 2 ^ (32 - a[5]))
                printf "%d.%d.%d.%d\n", v / 16777216, int(v / 65536) % 256, int(v / 256) % 256, v % 256
            }
        }'
}

# Только сети Cloudflare и без повторов. Без оранжевого облака домен указывает на сам сервер, а его IP здесь не нужен
only_cf() {
    awk -v nets="$NETS" '
        function num(s, a) { split(s, a, "."); return ((a[1] * 256 + a[2]) * 256 + a[3]) * 256 + a[4] }
        BEGIN { n = split(nets, net, " ") }
        /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && !seen[$0]++ {
            for (i = 1; i <= n; i++) {
                split(net[i], p, "/")
                size = 2 ^ (32 - p[2])
                if (int(num($0) / size) == int(num(p[1]) / size)) { print; next }
            }
        }'
}

candidates() {
    {
        doh https://1.1.1.1/dns-query &
        doh https://8.8.8.8/resolve &
        doh_quad9 &
        zone_dns &
        wait
        [ -z "$profile" ] || sed -nE 's/^ +server: *["'\'']?([0-9.]+)["'\'']? *\r?$/\1/p' "$profile" # что уже в профиле
        printf '%s\n' "$SEEDS" | tr ' ' '\n'
        sample
    } | only_cf
}

# ---------- проверка ----------
probe() { # адрес → «адрес код секунды». 101 — открылись и TLS с нашим доменом, и WebSocket. Путь «/» — просто сайт
    ip=$1
    set --
    [ "$path" = / ] || set -- -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' \
        -H 'Sec-WebSocket-Key: d2lyZWQtdnBuLWNoZWNrIQ=='
    # После 101 соединение остаётся открытым, и curl ждёт до конца срока. Поэтому время — до первого байта ответа
    net_curl -o /dev/null -m "$TIMEOUT" --http1.1 --resolve "$domain:443:$ip" "$@" \
        -w "$ip %{http_code} %{time_starttransfer}\n" "https://$domain$path"
}

probe_all() { # адреса из файла $1
    i=0
    while read -r ip; do
        probe "$ip" >>"$tmp/results" &
        i=$((i + 1))
        [ $((i % JOBS)) != 0 ] || wait
    done <"$1"
    wait
}

best() { # из файла $1 до $KEEP быстрых. Сначала не больше двух из одной сети: провайдер закрывает сетями
    awk -v keep="$KEEP" '
        { ip[NR] = $1; split($1, a, "."); if (++net[a[1] "." a[2]] <= 2 && kept < keep) { ok[NR] = 1; kept++ } }
        END { for (i = 1; i <= NR; i++) { if (!ok[i] && kept < keep) { ok[i] = 1; kept++ } if (ok[i]) print ip[i] } }' "$1"
}

tunnel() { # чем занят путь к Cloudflare, если это VPN. Иначе пусто
    dev=$({ ip route get 104.21.32.1 || route -n get 104.21.32.1; } 2>/dev/null |
        sed -nE 's/.* dev ([^ ]+).*/\1/p; s/^ *interface: ([^ ]+).*/\1/p' | head -n 1)
    case $dev in tun* | utun* | tap* | wg* | tailscale* | [Mm]eta* | [Mm]ihomo* | *WARP*) echo "$dev"; return 0 ;; esac
    # Clash и sing-box подставляют вместо настоящих адресов 198.18.0.0/15
    if curl -q -sv -m 2 --noproxy '*' -o /dev/null "https://$domain/" 2>&1 | grep -qE 'Trying 198\.1[89]\.'; then echo "fake-ip"; fi
}

# ---------- профиль Clash ----------
in_profile() { # servername|network|path — значение у первого узла vless-cf-*
    awk -v key="$1:" '
        { sub(/\r$/, "") }
        /^ *- name:/ { if (on) exit; on = /^ *- name: *["'\'']?vless-cf-[0-9]+["'\'']? *$/; next }
        on && $1 == key { v = $2; gsub(/["'\'']/, "", v); print v; exit }' "$profile"
}

# Копировать первый узел можно только в однородном профиле. Сравниваем все поля, кроме имени и адреса.
uniform_nodes() {
    awk '
        { sub(/\r$/, ""); match($0, /^ */); indent = RLENGTH }
        node && (NF == 0 || indent <= depth) { node = 0 }
        /^ *- name: *["'\'']?vless-cf-[0-9]+["'\'']? *$/ { node = ++n; depth = indent; next }
        node && !/^ +server:/ { body[node] = body[node] $0 "\n" }
        END { for (i = 2; i <= n; i++) if (body[i] != body[1]) exit 1 }' "$profile"
}

# Узлы vless-cf-* заменяем копиями первого из них, меняются только имя и адрес. Так же списки в группах
rewrite() { # адреса — новый профиль
    awk -v ips="$*" '
        BEGIN { n = split(ips, ip, " "); cf = "[\"'\'']?vless-cf-[0-9]+[\"'\'']?" }
        function flush(  i, j, s) {
            if (!len || done) { len = 0; return }
            for (i = 1; i <= n; i++) for (j = 1; j <= len; j++) {
                s = tpl[j]
                if (j == 1) sub(/name:.*/, "name: vless-cf-" i, s)
                else if (s ~ /^ +server:/) sub(/server:.*/, "server: " ip[i], s)
                print s cr
            }
            done = 1; len = 0
        }
        function names(sep,  i, s) { for (i = 1; i <= n; i++) s = s (i > 1 ? sep : "") "vless-cf-" i; return s }
        { cr = sub(/\r$/, "") ? "\r" : "" }
        # Узел кончается там, где отступ не больше, чем у его «- name»
        node { match($0, /^ */); if ($0 ~ /^ *$/ || RLENGTH <= depth) { node = 0; flush() } else { if (!done) tpl[++len] = $0; next } }
        $0 ~ "^ *- name: *" cf " *$" { match($0, /^ */); depth = RLENGTH; node = 1; if (!done) { len = 1; tpl[1] = $0 }; next }
        $0 ~ "^ *- *" cf " *$" { if (!listed) { s = $0; sub(/-.*/, "- ", s); for (i = 1; i <= n; i++) print s "vless-cf-" i cr; listed = 1 } next }
        { listed = 0 }
        /^ *proxies: *\[/ && $0 ~ cf {
            s = $0; sub(/\[.*/, "[", s); rest = $0; sub(/^[^[]*\[/, "", rest); sub(/\].*/, "", rest)
            m = split(rest, item, / *, */); out = ""; put = 0
            for (i = 1; i <= m; i++) {
                gsub(/^ +| +$/, "", item[i])
                if (item[i] ~ "^" cf "$") { if (put++) continue; item[i] = names(", ") }
                out = out (out == "" ? "" : ", ") item[i]
            }
            print s out "]" cr; next
        }
        { print $0 cr }
        END { if (node) flush() }' "$profile"
}

# ---------- запуск ----------
main() {
    domain='' path='' profile='' force=0
    while [ $# -gt 0 ]; do
        case $1 in
            --domain | --path | --write-clash)
                [ $# -ge 2 ] || die "после $1 нужно значение"
                case $1 in --domain) domain=$2 ;; --path) path=$2 ;; *) profile=$2 ;; esac
                shift 2 ;;
            --force) force=1; shift ;;
            -h | --help) usage; exit 0 ;;
            *) die "неизвестный параметр «$1». Справка: --help" ;;
        esac
    done
    command -v curl >/dev/null 2>&1 || die "нужен curl"
    if [ -n "$profile" ]; then
        if [ ! -f "$profile" ] || [ ! -r "$profile" ]; then die "нет файла $profile"; fi
        d=$(in_profile servername) p=$(in_profile path)
        case $(in_profile network) in xhttp | grpc) p=/ ;; esac
        if [ -z "$d" ] || [ -z "$p" ]; then die "в $profile нет узлов vless-cf-1, vless-cf-2… Возьмите свежий clash.yaml с сервера"; fi
        uniform_nodes || die "профиль не изменён: настройки узлов vless-cf-* различаются. Для проверки без записи используйте --domain"
        domain=${domain:-$d} path=${path:-$p}
    fi
    [ -n "$domain" ] || die "нужен --domain или --write-clash. Справка: --help"
    domain=$(printf '%s' "$domain" | tr '[:upper:]' '[:lower:]')
    path=/${path#/}
    printf '%s\n' "$domain" | grep -qE '^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z0-9-]*[a-z0-9]$' || die "это не домен: $domain"
    printf '%s\n' "$path" | grep -qE '^/[A-Za-z0-9/._~%-]*$' || die "неправильный путь: $path"
    # Какой код значит «работает». Сайт домена — это страница или переадресация
    if [ "$path" = / ]; then good='200|302' want=200 check="сайт домена, не сам VPN"; else good=101 want=101 check="WebSocket"; fi
    if [ -n "$profile" ] && { [ "$d" != "$domain" ] || [ "$p" != "$path" ]; }; then
        die "в $profile другой домен или путь. Уберите --domain и --path, они есть в профиле"
    fi

    tmp=$(mktemp -d) || exit 2
    trap 'rm -rf "$tmp"' EXIT
    trap 'exit 130' INT TERM

    vpn=$(tunnel)
    if [ -n "$vpn" ]; then
        note "Похоже, включён VPN ($vpn). Тогда проверяется сеть VPN, а не вашего провайдера. Выключите его и повторите."
        [ -z "$profile" ] || [ "$force" = 1 ] || die "профиль не изменён. Если это не VPN, добавьте --force"
    fi

    note "Собираю адреса для $domain"
    candidates >"$tmp/list"
    : >"$tmp/results"
    note "Проверяю адреса ($(($(wc -l <"$tmp/list")))), это около 10 секунд. Что проверяется: $check"
    probe_all "$tmp/list"
    awk -v good="^($good)\$" '$2 ~ good { printf "%s %d\n", $1, $3 * 1000 }' "$tmp/results" | sort -k2,2n >"$tmp/alive"

    if [ ! -s "$tmp/alive" ]; then
        # Ответ есть, но не тот — дело не в провайдере
        code=$(awk '$2 != 0 { print $2 }' "$tmp/results" | sort | uniq -c | sort -rn | awk 'NR == 1 { print $2 }')
        if [ -n "$code" ]; then note "Cloudflare отвечает, но кодом $code вместо $want. Проверьте --domain и --path, а на сервере: wired-vpn status"
        else note "Ни один адрес не ответил. Запустите ещё раз: часть адресов каждый раз случайная. Если не поможет, нужен mieru"; fi
        [ -z "$profile" ] || note "Профиль не изменён"
        exit 1
    fi
    note "Ответили ($(($(wc -l <"$tmp/alive")))). Передача данных VLESS не проверялась."
    awk '{ printf "%-15s %5d мс\n", $1, $2 }' "$tmp/alive"
    [ -n "$profile" ] || exit 0

    # shellcheck disable=SC2046 # адреса через пробел
    set -- $(best "$tmp/alive")
    rewrite "$@" >"$tmp/new" || die "профиль не изменён: не получилось его прочитать"
    if [ "$(grep -cE '^ *- name: vless-cf-[0-9]+.?$' "$tmp/new")" != $# ] || ! grep -qE "^ *(proxies: \[.*|- )vless-cf-$#([^0-9]|\$)" "$tmp/new"; then
        die "профиль не изменён: не узнаю его формат. Возьмите свежий clash.yaml с сервера"
    fi
    cp -p -- "$profile" "$profile.bak" || die "профиль не изменён: не записалась копия $profile.bak"
    cat "$tmp/new" >"$profile" || die "не записался $profile. Прежний файл: $profile.bak"
    note "Адреса в профиле ($#): $*"
    note "Прежний файл: $profile.bak. Внутри пароли, никому не показывайте"
}

main "$@"
