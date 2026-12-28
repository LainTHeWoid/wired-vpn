#!/usr/bin/env bash
# Быстрые проверки без серверов и без root:  bash tests/run.sh
# После правки скриптов обновить суммы:       bash tests/run.sh sums
# shellcheck disable=SC2016  # код в одинарных кавычках раскроет srv, а не этот файл
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1
PATH=$PATH:/usr/sbin # здесь nginx, а у обычного пользователя этой папки в PATH может не быть

SCRIPTS=(install.sh server.sh uninstall.sh client/cf-probe.sh)
PS1=client/cf-probe.ps1
if [[ ${1:-} == sums ]]; then
    sha256sum "${SCRIPTS[@]}" $PS1 success.txt >SHA256SUMS
    echo "SHA256SUMS обновлён"
    exit 0
fi

n_ok=0 n_fail=0 n_skip=0
t() { # название команда...
    local name=$1 out
    shift
    if out=$("$@" 2>&1); then n_ok=$((n_ok + 1)); echo "  ok    $name"
    else n_fail=$((n_fail + 1)); echo "  FAIL  $name"; [[ -z $out ]] || head -n 15 <<<"        ${out//$'\n'/$'\n'        }"; fi
}
no() { n_skip=$((n_skip + 1)); echo "  --    $1"; }
same() { [[ $1 == "$2" ]] || { echo "ждали: $2"; echo "есть:  $1"; return 1; }; }
not() { ! "$@"; }

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

echo "Синтаксис"
if command -v dash >/dev/null; then SH=dash; else SH="sh"; fi
t "server.sh" bash -n server.sh
for f in install.sh uninstall.sh client/cf-probe.sh; do t "$f" $SH -n $f; done
t "нет Windows-переносов строк" not grep -l $'\r' "${SCRIPTS[@]}" $PS1 tests/run.sh success.txt
t "SHA256SUMS совпадает (иначе: bash tests/run.sh sums)" sha256sum -c --quiet SHA256SUMS
t "в SHA256SUMS есть все скачиваемые файлы" same "$(sed 's/.* [ *]//' SHA256SUMS | LC_ALL=C sort | tr '\n' ' ')" "$PS1 client/cf-probe.sh install.sh server.sh success.txt uninstall.sh "
if command -v shellcheck >/dev/null; then t "shellcheck" shellcheck -x "${SCRIPTS[@]}" tests/run.sh tests/guest.sh; else no "shellcheck не установлен — пропуск"; fi

echo "Адрес проекта и справка"
address() {
    local v bases
    v=$(sed -n 's/^readonly WV_VERSION="\(.*\)"$/\1/p' server.sh)
    ! grep -n 'YOUR[_]' "${SCRIPTS[@]}" README.md || return 1
    bases=$(grep -ohE 'https://raw\.githubusercontent\.com/[^/]+/[^/]+/v[0-9.]+[0-9]' install.sh README.md | sort -u)
    if [[ $(wc -l <<<"$bases") != 1 || $bases != */v$v ]]; then echo "адреса: $bases, версия: $v"; return 1; fi
    ! LC_ALL=C grep -LE "^(.{3})?# WIRED VPN ${v//./\\.}( |\$)" "${SCRIPTS[@]}" $PS1 README.md | grep . || { echo "в первых строках этих файлов другой номер, а нужен $v"; return 1; }
}
t "адрес везде один, тег совпадает с версией" address
readme_flags() {
    local f bad=0
    while IFS= read -r f; do
        grep -qE -- "^ +(--[a-z-]+ \| )*$f( |\))" server.sh || { echo "server.sh не знает $f"; bad=1; }
    done < <(grep -oE -- '--(yes|purge|rotate|exit|domain|cert|email|port|server|entry|accept|replace|site|decoy|transport|ws-profile)[a-z0-9-]*' README.md | sort -u)
    return $bad
}
t "все параметры из README есть в server.sh" readme_flags
probe_flags() {
    local f file
    while IFS= read -r f; do
        for file in client/cf-probe.sh $PS1; do grep -qE -- "^  $f " "$file" || { echo "$file не знает $f"; return 1; }; done
    done < <(grep -hoE 'cf-probe\.(sh|ps1) --[a-z-]+|--(domain|path) [^ `]+ --path' README.md docs/vless-lab.md | grep -oE -- '--[a-z-]+' | sort -u)
}
t "параметры cf-probe из документации есть в обоих скриптах" probe_flags

echo "Секреты"
FILES=()
while IFS= read -r f; do FILES+=("$f"); done < <(find . -path ./.git -prune -o -type f ! -name 'clash_*.yaml' -print)
# Значения из личных конфигов не должны встречаться в файлах проекта. Сами значения не печатаем
personal() {
    local n=0 bad=0 v f
    for f in clash_*.yaml; do
        [[ -f $f ]] || continue
        while IFS= read -r v; do
            [[ ${#v} -ge 6 ]] || continue
            case $v in 127.0.0.1 | 1.1.1.1 | 8.8.8.8 | MgQIBBAH) continue ;; esac
            n=$((n + 1))
            if grep -qF -- "$v" "${FILES[@]}"; then bad=1; echo "значение из $f есть в: $(grep -lF -- "$v" "${FILES[@]}" | tr '\n' ' ')"; fi
        done < <(sed -nE 's/^[[:space:]-]*(server|uuid|password|username|servername|sni|Host|host|path|public-key|short-id)[[:space:]]*:[[:space:]]*//p' "$f" | sed -E "s/[[:space:]]+#.*//; s/[\"'\r]//g" | sort -u)
    done
    echo "проверено значений: $n"
    return $bad
}
if compgen -G 'clash_*.yaml' >/dev/null; then t "ничего из clash_*.yaml не попало в проект" personal; else no "clash_*.yaml рядом нет — сверять не с чем"; fi
public_ips() {
    local found nets
    nets=$(sed -nE 's/^readonly CF_(NETS|KNOWN)="(.*)"$/\2/p' server.sh | tr ' ' '\n' | sed 's|/.*||; s/\./\\./g' | paste -sd '|') # общие сети Cloudflare
    found=$(grep -ohE '\b([0-9]{1,3}\.){3}[0-9]{1,3}\b' "${FILES[@]}" | sort -u |
        grep -vE '^(0\.|10\.|127\.|128\.0\.0\.0|169\.254\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.|100\.64\.|224\.|255\.|192\.0\.2\.|198\.51\.100\.|203\.0\.113\.|100\.100\.100\.200$|1\.1\.1\.1$|8\.8\.8\.8$|9\.9\.9\.9$|198\.1[89]\.)' | grep -vxE "${nets:-нет}|104\.16\.0\.[1-9]")
    [[ -z $found ]] || { echo "$found"; return 1; }
}
t "нет чужих публичных IP" public_ips
uuids() { ! grep -nHoiE '\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b' "${FILES[@]}" | grep -v '11111111-2222-4333-8444-555555555555'; }
t "нет настоящих UUID" uuids

if python3 -B -c 'import yaml' 2>/dev/null; then
    t "профили VLESS и измерения (Python)" python3 -B tests/test_vless_lab.py
else no "нет Python 3 с PyYAML — проверка лабораторных профилей пропущена"; fi

echo "Конфиги и ссылки"
# Каждая функция работает с настоящим server.sh, данные выдуманные
# shellcheck disable=SC1091,SC2034
srv() (
    source ./server.sh
    trap - ERR
    ST[DOMAIN]=vpn.example.com ST[VLESS_UUID]=11111111-2222-4333-8444-555555555555 ST[WS_PATH]=/0a1b2c3d4e5f
    ST[SERVER_PUBLIC]=192.0.2.10 ST[MIERU_PORT]=30443 ST[MIERU_USER]=u1234 ST[MIERU_PASS]=pass5678
    "$@"
)
refuse_srv() { # ожидаемая_причина код
    local out
    if out=$(srv eval "$2" 2>&1 </dev/null); then echo "не отказал: $out"; return 1; fi
    [[ $out == *"$1"* ]] || { echo "другая причина: $out"; return 1; }
}
t "ссылка VLESS" same "$(srv vless_link)" \
    "vless://11111111-2222-4333-8444-555555555555@vpn.example.com:443?encryption=none&security=tls&sni=vpn.example.com&fp=chrome&alpn=http%2F1.1&type=ws&host=vpn.example.com&path=%2F0a1b2c3d4e5f#wired-vless"
t "ссылка mieru" same "$(srv mieru_link)" \
    "mierus://u1234:pass5678@192.0.2.10?handshake-mode=HANDSHAKE_STANDARD&mtu=1400&multiplexing=MULTIPLEXING_LOW&port=30443&profile=wired&protocol=TCP&traffic-pattern=MgQIBBAH"
if command -v python3 >/dev/null; then
    json() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if eval(sys.argv[2]) else "условие не выполнено: "+sys.argv[2])' "$1" "$2"; }
    srv render_xray 10000 11111111-2222-4333-8444-555555555555 /p "" >"$T/x1"; srv render_xray 10000 11111111-2222-4333-8444-555555555555 /p 192.0.2.20 >"$T/x2"
    t "Xray: только 127.0.0.1, ForceIPv4" json "$T/x1" 'd["inbounds"][0]["listen"]=="127.0.0.1" and d["outbounds"][0]["streamSettings"]["sockopt"]["domainStrategy"]=="ForceIPv4" and "sendThrough" not in d["outbounds"][0]'
    t "Xray: второй IP" json "$T/x2" 'd["outbounds"][0]["sendThrough"]=="192.0.2.20"'
    for e in direct warp ip2; do srv render_mita 30443 u p $e 192.0.2.10 40000 >"$T/m-$e"; done
    t "mita: TCP и UDP, ONLY_IPv4, mtu 1400" json "$T/m-direct" '[b["protocol"] for b in d["portBindings"]]==["TCP","UDP"] and d["dns"]["dualStack"]=="ONLY_IPv4" and d["mtu"]==1400 and "listenIPAddress" not in d'
    DENY='{"ipRanges":["169.254.0.0/16","100.100.100.200/32","fd00:ec2::254/128"],"action":"REJECT"}'
    t "mita: обычная установка — закрыты только метаданные" json "$T/m-direct" 'd["egress"]=={"rules":['"$DENY"']}'
    t "mita: два IP — метаданные закрыты" json "$T/m-ip2" 'd["egress"]=={"rules":['"$DENY"']}'
    t "mita: WARP через SOCKS5 на сервере" json "$T/m-warp" 'd["egress"]["proxies"][0]["port"]==40000 and d["egress"]["proxies"][0]["host"]=="127.0.0.1"'
    t "mita: при выходе WARP прямого пути нет" json "$T/m-warp" 'd["egress"]["rules"]==['"$DENY"',{"ipRanges":["*"],"domainNames":["*"],"action":"PROXY","proxyNames":["warp"]}]'
    t "mita: второй IP — слушает главный адрес" json "$T/m-ip2" 'd["listenIPAddress"]=="192.0.2.10"'
    srv eval 'ST[DUAL_IP]=1; render_mita 30443 u p warp 192.0.2.10 40000' >"$T/m-both"
    t "mita: WARP, а второй IP занят VLESS — слушает главный адрес" json "$T/m-both" 'd["listenIPAddress"]=="192.0.2.10"'
    srv render_mieru_client >"$T/mc"
    t "клиент mieru" json "$T/mc" 'd["profiles"][0]["servers"][0]["ipAddress"]=="192.0.2.10"'
else no "python3 не установлен — JSON не проверен"; fi

nginx_https() { srv render_nginx_https vpn.example.com /p 10000 https://www.wikipedia.org/ "$1"; }
t "nginx: точный путь и заглушка" grep -q 'location = /p {' <<<"$(nginx_https reject)"
t "nginx: заголовки Upgrade и Connection" grep -q 'Connection "upgrade"' <<<"$(nginx_https none)"
t "nginx: чужой default_server не трогаем" not grep -q default_server <<<"$(nginx_https none)"

echo "Способ передачи: WebSocket, XHTTP, gRPC"
UUID=11111111-2222-4333-8444-555555555555 XPATH=/xhttp-0a1b2c3d GRPC=9f8e7d6c5b4a
way() { srv eval "ST[TRANSPORT]=$1 ST[XHTTP_PATH]=$XPATH ST[GRPC_SERVICE]=$GRPC; $2"; } # способ код
LINK="vless://$UUID@vpn.example.com:443?encryption=none&security=tls&sni=vpn.example.com&fp=chrome"
t "ссылка XHTTP" same "$(way xhttp vless_link)" "$LINK&alpn=h2&type=xhttp&host=vpn.example.com&path=%2Fxhttp-0a1b2c3d&mode=auto#wired-vless"
t "ссылка gRPC: имя службы, без пути" same "$(way grpc vless_link)" "$LINK&alpn=h2&type=grpc&host=vpn.example.com&serviceName=$GRPC#wired-vless"
pick() { srv eval "exec 3<<<$'$1'; nginx_version() { echo ${3:-1.24.0}; }; ST[TRANSPORT]=$2; choose_transport 2>/dev/null; echo \$O_TRANSPORT"; } # ответ, что стоит сейчас, версия nginx → выбор
t "меню: Enter — WebSocket, 2 — XHTTP, 3 — gRPC, потом Enter ничего не меняет" same "$(pick '' '') $(pick 2 '') $(pick 3 '') $(pick '' grpc)" "ws xhttp grpc grpc"
t "--transport с другим словом: ошибка" refuse_srv "неправильное значение" 'exec 3</dev/null; YES=1 O_TRANSPORT=tcp; choose_transport'
t "старый nginx: gRPC в меню нет, цифра 3 не подходит" same "$(pick '3\n2' '' 1.18.0)" xhttp
t "старый nginx: --transport grpc — отказ до изменений" refuse_srv "нужен nginx от 1.20, а в этой системе 1.18.0" 'exec 3</dev/null; nginx_version() { echo 1.18.0; }; YES=1 O_TRANSPORT=grpc; choose_transport'
t "версия nginx ещё неизвестна: gRPC не запрещаем" srv eval 'nginx_version() { :; }; grpc_fits'
if command -v python3 >/dev/null; then
    for w in ws xhttp grpc; do srv render_xray 10005 $UUID /p "" $w vpn.example.com >"$T/x-$w"; done
    stream() { json "$T/x-$1" 'd["inbounds"][0]["streamSettings"]=='"$2"; }
    t "Xray: WebSocket" stream ws '{"network":"ws","security":"none","wsSettings":{"path":"/p"}}'
    t "Xray: XHTTP — путь, домен, режим auto" stream xhttp '{"network":"xhttp","security":"none","xhttpSettings":{"host":"vpn.example.com","path":"/p","mode":"auto"}}'
    t "Xray: gRPC — имя службы" stream grpc '{"network":"grpc","security":"none","grpcSettings":{"serviceName":"/p"}}'
    rest_same() { # порт, ключ, выходы и запреты у всех способов одни и те же
        local w
        for w in ws xhttp grpc; do
            json "$T/x-$w" 'len(d["inbounds"])==1 and d["inbounds"][0]["listen"]=="127.0.0.1" and d["inbounds"][0]["port"]==10005 and d["inbounds"][0]["settings"]=={"clients":[{"id":"'$UUID'"}],"decryption":"none"} and [o["protocol"] for o in d["outbounds"]]==["freedom","blackhole"]' || return 1
            same "$(sed -n '/"outbounds"/,$p' "$T/x-$w")" "$(sed -n '/"outbounds"/,$p' "$T/x-ws")" || return 1
        done
    }
    t "Xray: только 127.0.0.1, тот же ключ, те же выходы и запреты" rest_same
fi
route() { srv eval "nginx_ge() { $2; }; render_nginx_https vpn.example.com $3 10005 '' reject '' $1"; } # способ новый_ли_nginx секрет
t "nginx: без способа — WebSocket, как раньше" same "$(srv render_nginx_https vpn.example.com /p 10000 "" none)" "$(srv render_nginx_https vpn.example.com /p 10000 "" none "" ws)"
t "nginx: XHTTP — адреса начинаются с пути, WebSocket не нужен" same "$(route xhttp true $XPATH | grep -cE "location (= $XPATH|\^~ $XPATH/) \{|proxy_pass http://127.0.0.1:10005;|proxy_http_version 1.1;|http_upgrade")" 4
t "nginx: XHTTP принимает h2 из профиля на новом и старом nginx" same "$(route xhttp true $XPATH | grep http2 | xargs) | $(route xhttp false $XPATH | grep http2 | xargs)" "http2 on; | listen 443 ssl http2;"
t "nginx: WebSocket по-прежнему через HTTP/1.1" not grep -q http2 <<<"$(route ws true /p)"
t "nginx: gRPC — два точных адреса и только grpc_pass" same "$(route grpc true $GRPC | grep -E 'location ~|_pass' | tr -s ' ')" " location ~ ^/$GRPC/Tun(Multi)?\$ {"$'\n'" grpc_pass grpc://127.0.0.1:10005;"
t "nginx: HTTP/2 включён только у нашего домена, новый nginx" same "$(route grpc true $GRPC | grep -E 'http2|listen' | tr -s ' ' | paste -sd ' ')" " listen 443 ssl default_server;  listen 443 ssl;  http2 on;"
t "nginx: HTTP/2 по-старому, до 1.25.1" same "$(route grpc false $GRPC | grep -E 'http2|listen' | tr -s ' ' | paste -sd ' ')" " listen 443 ssl default_server;  listen 443 ssl http2;"
echo "Проверка транспорта без реальной сети"
grpc_reply() {
    REPLY_HEADERS=$1 REPLY_RC=${2:-0} srv eval 'curl() { printf "%b" "$REPLY_HEADERS"; return "$REPLY_RC"; }; grpc_code vpn.example.com test'
}
H2='HTTP/2 200\r\nContent-Type: application/grpc\r\n'
t "gRPC: после 103 статус 0 в трейлерах" same "$(grpc_reply "HTTP/2 103\r\n\r\n$H2\r\nGrpc-Status: 0\r\n")" 200
t "gRPC: неизвестная служба со статусом 12" same "$(grpc_reply "${H2}grpc-status: 12\r\n")" "gRPC 12"
t "gRPC: HTTP 200 без статуса не считается успехом" same "$(grpc_reply "$H2")" "200 без grpc-status"
t "gRPC: обычный сайт и HTTP/1.1 не проходят" same "$(grpc_reply 'HTTP/2 200\r\nContent-Type: text/html\r\n')|$(grpc_reply 'HTTP/1.1 200 OK\r\nContent-Type: application/grpc\r\ngrpc-status: 0')" "200 без gRPC|200 без gRPC"
t "gRPC: сохраняем HTTP 403" same "$(grpc_reply 'HTTP/2 403\r\n')" 403
t "gRPC: обрыв curl после заголовков" same "$(grpc_reply "${H2}grpc-status: 0\r\n" 28)" 000
t "XHTTP: обрыв curl после 200" same "$(srv eval 'curl() { echo 200; return 28; }; xhttp_code vpn.example.com /p')" 000
t "повторная проверка не наследует прошлый успех" same "$(srv eval 'log() { :; }; PUBLIC_OK=1; curl() { return 60; }; check_vless_public vpn.example.com /p page ws 2>/dev/null; echo "$PUBLIC_OK"')" 0
tls_probes() {
    CALLS=$T/calls srv eval 'curl() { echo "$*" >>"$CALLS"; echo 200; }
        ws_code vpn.example.com /p; grpc_code vpn.example.com test; xhttp_code vpn.example.com /p
        sub_get clash.yaml test' >/dev/null
    [[ $(grep -c '^-q -s --noproxy \* ' "$T/calls") == 4 ]] &&
        ! grep -Eq '(^| )(-[a-zA-Z]*k|--insecure)( |$)' "$T/calls"
}
t "проверки транспорта и подписки не отключают TLS и не читают .curlrc" tls_probes

# Настоящая команда install-vless. Для каждой установки своя папка состояния и подписки.
prepare_vless_test() {
    mkdir -p "$T/etc/client" || return 1
    sed -e "s|^readonly ETC=.*|readonly ETC=$T/etc|" -e "s|^readonly SUB_ROOT=.*|readonly SUB_ROOT=$T/sub-files|" server.sh >"$T/server.sh"
}
prepare_vless_test
# shellcheck disable=SC1090,SC1091,SC2317,SC2329
install_vless() (
    source "$T/server.sh"
    trap - ERR
    exec 3</dev/null
    for f in log preflight preflight_nginx ensure_dirs tx_begin tx_save tx_undo tx_commit apt_install fw_allow setup_cert site_create sub_sync \
        nginx_others persist_self check_vless_public celebrate fw_note show_after_install; do eval "$f() { :; }"; done
    cf_refresh() { touch "$T/refreshed"; }
    cert_ok() { :; }
    nginx_version() { echo "${NGINX_IS:-1.24.0}"; }
    port_owner() { [[ " $BUSY " != *" $2 "* ]] || echo python3; }
    setup_xray() { render_xray "$@" >"$ETC/xray.json"; }
    apply_nginx() { cat >"$ETC/nginx.conf"; }
    check_vless_local() { echo "$@" >"$ETC/checked"; }
    parse_flags --yes "$@"
    state_load
    cmd_install_vless
) 2>"$T/etc/screen"
now() { local k; for k in "$@"; do sed -n "s/^$k=//p" "$T/etc/state.env"; done | paste -sd ' '; } # значения из state.env
BUSY=""
install_vless --domain vpn.example.com; KEY=$(now VLESS_UUID) WS=$(now WS_PATH) WSLINK=$(cat "$T/etc/client/vless.txt")
echo "SUB_TOKEN=token" >>"$T/etc/state.env"
t "первая установка: WebSocket, порт 10000" same "$(now TRANSPORT XRAY_PORT) $([[ $WS =~ ^/[0-9a-f]{20}$ ]] && echo путь)" "ws 10000 путь"
all_agree() { # способ порт секрет: Xray, nginx, проверка, ссылка и профиль говорят об одном и том же
    json "$T/etc/xray.json" 'd["inbounds"][0]["port"]=='"$2"' and d["inbounds"][0]["streamSettings"]["network"]=="'"$1"'" and "'"$3"'" in str(d["inbounds"][0]["streamSettings"]) and d["inbounds"][0]["settings"]["clients"][0]["id"]=="'"$KEY"'"' || return 1
    if ! grep -qE "_pass (http|grpc)://127.0.0.1:$2;" "$T/etc/nginx.conf" || ! grep -qF -- "$3" "$T/etc/nginx.conf"; then cat "$T/etc/nginx.conf"; return 1; fi
    same "$(cat "$T/etc/checked")" "vpn.example.com $3 page $1" || return 1
    if ! grep -qE "$KEY@.*&type=$1&.*[=F]${3#/}[&#]" "$T/etc/client/vless.txt"; then cat "$T/etc/client/vless.txt"; return 1; fi
    same "$(grep -E '^    (network|uuid):' "$T/etc/client/clash.yaml" | sort -u | tr -s ' ')" " network: $1"$'\n'" uuid: $KEY" || return 1
    grep -qF -- ": $3" <(tr -d '"' <"$T/etc/client/clash.yaml")
}
command -v python3 >/dev/null || all_agree() { :; }
t "WebSocket: всё настроено одинаково" all_agree ws 10000 "$WS"
t "новый WebSocket: один домен, без подбора IP" same "$(now WS_PROFILE) $(grep -c '^    type: vless' "$T/etc/client/clash.yaml") $(test -f "$T/refreshed" && echo refresh || echo domain)" "simple 1 domain"
t "новый WebSocket: ссылка без заданного отпечатка" same "$WSLINK" \
    "vless://$KEY@vpn.example.com:443?encryption=none&security=tls&sni=vpn.example.com&alpn=http%2F1.1&type=ws&host=vpn.example.com&path=%2F${WS#/}#wired-vless"
cp "$T/etc/client/clash.yaml" "$T/first.yaml"
second_ws_install() {
    local first=$T id path
    local T=$first/second
    prepare_vless_test || return 1
    install_vless --domain other.example.net || return 1
    id=$(now VLESS_UUID) path=$(now WS_PATH)
    [[ $(now TRANSPORT) == ws && -n $id && $id != "$KEY" && -n $path && $path != "$WS" ]] || return 1
    # Меняются только домен, учётные данные и путь. Сравниваем и профиль, и ссылку.
    sed -e 's/vpn\.example\.com/other.example.net/g' -e "s/$KEY/$id/g" -e "s|$WS|$path|g" \
        "$first/first.yaml" | cmp - "$T/etc/client/clash.yaml" || return 1
    sed -e 's/vpn\.example\.com/other.example.net/g' -e "s/$KEY/$id/g" -e "s/${WS#/}/${path#/}/g" \
        "$first/etc/client/vless.txt" | cmp - "$T/etc/client/vless.txt" || return 1
    grep -qF "$id" "$T/etc/xray.json" && grep -qF "$path" "$T/etc/nginx.conf"
}
t "другой VPS: тот же профиль WS со своим доменом, UUID и путём" second_ws_install
if python3 -B -c 'import yaml' 2>/dev/null; then
    t "готовый профиль совпадает с примером WS после подстановки ключа и пути" python3 -B - "$T/first.yaml" "$KEY" "$WS" <<'PY'
import sys, yaml
path, uuid, ws = sys.argv[1:]
with open(path) as config:
    actual = yaml.safe_load(config)
with open("docs/clash-ws.example.yaml", encoding="utf-8") as example:
    expected = yaml.safe_load(example)
node, = expected["proxies"]
node["uuid"] = uuid
node["ws-opts"]["path"] = ws
assert actual == expected
assert node["server"] == node["servername"] == node["ws-opts"]["headers"]["Host"] == "vpn.example.com"
assert node["network"] == "ws" and node["tls"] is True and node["skip-cert-verify"] is False
assert "client-fingerprint" not in node and "dns" not in actual
assert actual["allow-lan"] is False and actual["tun"]["enable"] is False
assert actual["rules"][-1] == "MATCH,WIRED"
PY
fi
# Проверяем настоящую синхронизацию в каталоге теста. Для install пропускаем смену владельца.
# shellcheck disable=SC1090,SC1091,SC2317,SC2329
simple_subscription() (
    source "$T/server.sh"
    [[ $SUB_ROOT == "$T/sub-files" && $CLIENT == "$T/etc/client" ]] || exit 1
    tx_save() { :; }
    tx_undo() { :; }
    nginx_group() { echo test; }
    install() {
        local args=()
        while (($#)); do
            case $1 in -o|-g) shift 2 ;; *) args+=("$1"); shift ;; esac
        done
        command install "${args[@]}"
    }
    cf_refresh() { exit 1; }
    state_load
    ST[SUB_TOKEN]=$(printf '%048d' 1)
    write_client_files
    cmp "$T/first.yaml" "$SUB_ROOT/${ST[SUB_TOKEN]}/clash.yaml" || exit 1
    same "$(cat "$SUB_ROOT/${ST[SUB_TOKEN]}/vless.txt")" "$WSLINK"
)
t "подписка после загрузки состояния возвращает тот же профиль и ссылку" simple_subscription
t "второй клиент: отдельные ключи и подписки, повтор, откат, смена и отзыв" bash tests/guest.sh
t "неизвестный профиль WS отклонён" refuse_srv "simple или extended" 'parse_flags --ws-profile bogus'
t "профиль WS несовместим с gRPC" not install_vless --transport grpc --ws-profile simple
t "неверный параметр не меняет профиль" cmp "$T/first.yaml" "$T/etc/client/clash.yaml"
install_vless --transport grpc; G=$(now GRPC_SERVICE)
t "перешли на gRPC: свой порт и имя службы, ключ, путь и подписка прежние" same "$(now TRANSPORT GRPC_PORT VLESS_UUID XRAY_PORT WS_PATH SUB_TOKEN) $([[ $G =~ ^[0-9a-f]{20}$ ]] && echo имя)" "grpc 10002 $KEY 10000 $WS token имя"
t "gRPC: всё настроено одинаково" all_agree grpc 10002 "$G"
t "после перехода видно, что ссылка новая, а ключи прежние" same "$(grep -cE 'WebSocket → gRPC\. Прежняя ссылка|Ключи прежние|Адрес подписки прежний' "$T/etc/screen")" 3
install_vless
t "без --transport остаётся gRPC, ничего не меняется" same "$(now TRANSPORT GRPC_PORT GRPC_SERVICE VLESS_UUID)" "grpc 10002 $G $KEY"
BUSY="10001 10003" install_vless --transport xhttp; X=$(now XHTTP_PATH)
t "перешли на XHTTP, 10001 занят, 10002 у gRPC, 10003 занят: порт 10004" same "$(now TRANSPORT XHTTP_PORT VLESS_UUID SUB_TOKEN) $([[ $X =~ ^/xhttp-[0-9a-f]{20}$ ]] && echo путь)" "xhttp 10004 $KEY token путь"
t "XHTTP: всё настроено одинаково" all_agree xhttp 10004 "$X"
install_vless --transport ws
t "после смены транспорта и возврата на WS профиль прежний" cmp "$T/first.yaml" "$T/etc/client/clash.yaml"
(NGINX_IS=1.18.0 install_vless --transport grpc)
t "старый nginx: отказ, WebSocket остаётся как был" same "$(grep -c 'нужен nginx от 1.20' "$T/etc/screen") $(now TRANSPORT) $(cat "$T/etc/client/vless.txt")" "1 ws $WSLINK"
t "вернулись на WebSocket: ссылка та же, что в начале" same "$(cat "$T/etc/client/vless.txt") $(now GRPC_SERVICE XHTTP_PATH)" "$WSLINK $G $X"
install_vless --transport grpc --rotate
t "--rotate: новый ключ, прежних секретов нет ни у одного способа" not grep -qE "$KEY|$WS|$G|$X" "$T/etc/state.env" "$T/etc/client/vless.txt" "$T/etc/client/clash.yaml" "$T/etc/xray.json" "$T/etc/nginx.conf"
printf 'VLESS=1\nDOMAIN=vpn.example.com\nVLESS_UUID=%s\nWS_PATH=/old\nXRAY_PORT=10000\nSUB_TOKEN=token\n' $UUID >"$T/etc/state.env"
install_vless
t "обновление с 0.2.3: WebSocket, ключ, путь и порт прежние" same "$(now TRANSPORT VLESS_UUID WS_PATH XRAY_PORT SUB_TOKEN)" "ws $UUID /old 10000 token"
t "прежняя установка сохраняет расширенный профиль" same "$(now WS_PROFILE) $(grep -c '&fp=chrome' "$T/etc/client/vless.txt") $(grep -c '^  - name: vless-cf-1$' "$T/etc/client/clash.yaml")" "extended 1 1"
cp "$T/etc/client/clash.yaml" "$T/previous.yaml"
install_vless --ws-profile simple
install_vless
t "выбор простого профиля сохраняется без смены ключа, пути и подписки" same "$(now WS_PROFILE VLESS_UUID WS_PATH SUB_TOKEN)" "simple $UUID /old token"
t "при смене профиля отпечаток убран из YAML и ссылки" not grep -qE 'fingerprint|&fp=' "$T/etc/client/clash.yaml" "$T/etc/client/vless.txt"
install_vless --ws-profile extended
t "можно восстановить старый профиль WS" cmp "$T/previous.yaml" "$T/etc/client/clash.yaml"
rollback_tls() {
    local rc=0
    cp -a "$T/etc" "$T/before" || return 1
    sed -e "s|^readonly BACKUPS=.*|readonly BACKUPS=$T/backups|" \
        -e "s|^readonly LOG=.*|readonly LOG=$T/test.log|" "$T/server.sh" >"$T/rollback.sh"
    # Отдельный процесс bash нужен для проверки BASHPID в tx_rollback.
    bash -c '
        source "$1/rollback.sh"
        [[ $ETC == "$1/etc" && $BACKUPS == "$1/backups" && $LOG == "$1/test.log" ]] || exit 2
        tx_begin vless
        tx_save "$CLIENT/clash.yaml" "$XRAY_JSON" "$ETC/nginx.conf" "$ETC/new"
        for f in "$STATE" "$CLIENT/clash.yaml" "$XRAY_JSON" "$ETC/nginx.conf" "$ETC/new"; do echo changed >"$f"; done
        curl() { return 60; }
        check_vless_local vpn.example.com /test page ws || die "TLS"
    ' bash "$T" >"$T/rollback.out" 2>&1 || rc=$?
    [[ $rc == 1 ]] && grep -q 'Откат выполнен' "$T/rollback.out" &&
        diff -r "$T/before" "$T/etc" && cmp "$T/before/state.env" "$T"/backups/*/files"$T/etc/state.env"
}
t "ошибка TLS до фиксации: возврат состояния, конфигов и ключей, копия сохранена" rollback_tls

echo "Сайт-заглушка"
srv render_nginx_https vpn.example.com /p 10000 "" none >"$T/n-page"
line() { grep -qxF -- "$2" "$T/$1" || { echo "нет строки: $2"; cat "$T/$1"; return 1; }; } # файл строка
t "nginx: файлы сайта из папки домена" line n-page '    root /var/www/wired-site/vpn.example.com;'
t "nginx: чего нет, то 404" line n-page '    location / { try_files $uri $uri/ =404; }'
t "nginx: секретный путь без WebSocket — тоже 404" line n-page '        if ($http_upgrade !~* "^websocket$") { return 404; }'
t "nginx: WebSocket по точному пути идёт в Xray" same "$(sed -n '/location = \/p {/,/^    }/p' "$T/n-page" | grep -cE 'proxy_pass http://127.0.0.1:10000;|Upgrade \$http_upgrade;')" 2
t "nginx: свой сайт никуда не переадресует" not grep -q 'return 302' "$T/n-page"
t "nginx: в режиме переадресации папки сайта нет" not grep -qE 'root |try_files|404' <<<"$(nginx_https none)"
page_check() { # папка домен вид — весь сайт целиком: страницы, ссылки, метки для соцсетей, карта сайта
    python3 - "$@" <<'EOF'
import os, re, sys, xml.dom.minidom
from html.parser import HTMLParser
root, domain, kind = sys.argv[1:]
base = "https://" + domain
bad = lambda why: sys.exit(kind + ": " + why)
read = lambda f: open(os.path.join(root, f), encoding="utf-8").read()
files = sorted(os.path.relpath(os.path.join(d, f), root) for d, _, fs in os.walk(root) for f in fs)
pages = [f for f in files if f.endswith(".html")]
if not 6 <= len(pages) <= 8: bad("страниц %d" % len(pages))
if sorted(set(files) - set(pages)) != ["favicon.svg", "robots.txt", "sitemap.xml", "style.css"]: bad("файлы: %s" % files)
def target(url): # адрес → файл, как его найдёт nginx
    f = url.lstrip("/")
    return f + "index.html" if f == "" or f.endswith("/") else f
class Page(HTMLParser):
    def __init__(self, text):
        super().__init__()
        self.open, self.meta, self.links, self.count, self.text, self.title = [], {}, [], {}, "", ""
        self.feed(text)
        if self.open: bad("не закрыто: %s" % self.open)
    def handle_starttag(self, tag, attrs):
        a = dict(attrs)
        self.count[tag] = self.count.get(tag, 0) + 1
        if tag in ("script", "form", "input", "button", "iframe", "img", "object", "embed"): bad("лишний тег " + tag)
        if tag == "meta" and "content" in a: self.meta[a.get("name") or a.get("property")] = a["content"]
        for k in a:
            if k in ("src", "action", "style") or k.startswith("on"): bad("лишнее свойство " + k)
        if "href" in a:
            if a.get("rel") == "canonical": self.meta["canonical"] = a["href"]
            else: self.links.append(a["href"])
        if tag not in ("meta", "link"): self.open.append(tag)
    def handle_endtag(self, tag):
        if not self.open or self.open.pop() != tag: bad("лишний </%s>" % tag)
    def handle_data(self, data):
        if self.open and self.open[-1] == "title": self.title += data
        elif "main" in self.open: self.text += data
titles, about = [], []
seen = {}
for f in pages:
    raw = read(f); p = seen[f] = Page(raw)
    if not raw.startswith("<!doctype html>\n<html lang=\"en\">") or 'name="viewport"' not in raw: bad(f + ": начало страницы")
    if re.search(r"[{}\[\]]|(^|>)[@=?+-] ", p.text) or "  " in p.text: bad(f + ": разметка в тексте: " + p.text)
    url = p.meta["og:url"]
    if url != p.meta["canonical"] or target(url[len(base):]) != f or not url.startswith(base + "/"): bad(f + ": og:url " + url)
    for k in ("description", "og:description", "og:title", "og:site_name", "og:type"):
        if not p.meta.get(k): bad(f + ": нет " + k)
    if p.meta["og:site_name"] not in p.title or "Example" not in p.title: bad(f + ": заголовок без имени из домена: " + p.title)
    if p.count.get("h1") != 1: bad(f + ": h1 не один")
    for u in p.links:
        if not u.startswith("/") or u.startswith("//"): bad(f + ": чужая ссылка " + u)
        if target(u) not in files: bad(f + ": ссылка в никуда " + u)
    titles.append(p.title); about.append(p.meta["description"])
    if p.meta["og:type"] == "article" and len(p.text.split()) < 80: bad(f + ": мало текста, слов %d" % len(p.text.split()))
if len(set(titles)) != len(pages) or len(set(about)) != len(pages): bad("заголовки или описания повторяются: %s %s" % (titles, about))
articles = [f for f in pages if seen[f].meta["og:type"] == "article"]
if not 3 <= len(articles) <= 5: bad("статей %d" % len(articles))
linked = {target(u) for u in seen["index.html"].links} | {target(u) for f in pages if f != "index.html" for u in seen[f].links}
if set(pages) - linked: bad("на страницу нет ссылок: %s" % (set(pages) - linked))
locs = [n.firstChild.data for n in xml.dom.minidom.parseString(read("sitemap.xml")).getElementsByTagName("loc")]
if sorted(target(u[len(base):]) for u in locs) != pages: bad("карта сайта: %s" % locs)
everything = "\n".join(f + "\n" + read(f) for f in files).replace(domain, "")
w = re.search(r"(?i).{0,30}(vpn|vless|proxy|tunnel|xray|wired|mieru|clash).{0,30}", everything)
if w: bad("слово: " + w.group(0))
EOF
}
make_site() { rm -rf "$1"; mkdir -p "$1"; srv site_build "$1" "${3:-blog.example.com}" "$2"; } # папка вид [домен]
SECRET=/0a1b2c3d4e5f
if command -v python3 >/dev/null; then
    pages_ok() {
        local kind i pids=() bad=0
        for kind in blog wiki projects; do for i in 1 2 3 4 5; do
            { make_site "$T/site-$kind-$i" $kind && page_check "$T/site-$kind-$i" blog.example.com $kind; } &
            pids+=($!)
        done; done
        for i in "${pids[@]}"; do wait "$i" || bad=1; done
        return $bad
    }
    t "сайт: 6-8 страниц, ссылки ведут на свои страницы, описания и карта сайта на месте" pages_ok
    icon_ok() { python3 -c 'import sys, xml.dom.minidom as m; d = m.parse(sys.argv[1]); sys.exit(0 if d.documentElement.tagName == "svg" and d.getElementsByTagName("text")[0].firstChild.data == "E" else 1)' "$T/site-blog-1/favicon.svg"; }
    t "значок: правильный SVG с первой буквой имени" icon_ok
else no "python3 не установлен — страницы сайта не проверены"; make_site "$T/site-blog-1" blog; fi
differ() { # ни один сайт не похож на другой: ни страницами, ни оформлением
    local i
    for i in 1 2 3 4 5; do make_site "$T/d-$i" blog; done
    [[ $(cat "$T"/d-?/index.html | grep -c '^<title>') == 5 && $(for i in 1 2 3 4 5; do (cd "$T/d-$i" && find . -name '*.html' -exec cat {} + | md5sum); done | sort -u | wc -l) == 5 ]] || return 1
    [[ $(md5sum "$T"/d-?/style.css | cut -d' ' -f1 | sort -u | wc -l) == 5 ]]
}
t "у одного домена сайт каждый раз другой" differ
name_of() { srv eval "site_name $1; echo \"\$REPLY\""; }
t "имя сайта — из домена" same "$(name_of notes.example.com)|$(name_of vpn.my-place.co.uk)|$(name_of example.org)" "Example|My Place|Example"
no_name() { local d n; for d in vpn.proxy.net xn--e1afmkfd.xn--p1ai 123.45.example-vpn.com; do n=$(name_of $d); [[ $n =~ ^[A-Z][a-z]+$ && ${n,,} != *vpn* && ${n,,} != *proxy* ]] || { echo "$d: $n"; return 1; }; done; }
t "домен без подходящего имени: берётся нейтральное" no_name
neutral() { # все тексты целиком, а не только выпавшие
    local bad
    bad=$(sed -n '/^site_text() {/,/^}/p' server.sh | grep -niE 'vpn|proxy|vless|xray|wired|mieru|clash|tunnel|warp|прокси|туннел' | grep -v '^1:')
    [[ -z $bad ]] || { echo "$bad"; return 1; }
}
t "тексты нейтральные, ни слова про VPN" neutral
texts_ok() { # каждая статья: описание, не меньше 6 вариантов, скобки парами, нет знаков, которые сломают HTML
    local kind n
    for kind in blog wiki projects; do
        srv site_text $kind >"$T/text"
        n=$(grep -c '^@ ' "$T/text")
        if ((n < 7)) || [[ $(grep -c '^= ' "$T/text") != "$n" ]]; then echo "$kind: статей $n"; return 1; fi
        ! grep -nE '[<>&"`\\]|.\? \{|[^ ]\{|\}[a-zA-Z]' "$T/text" || return 1
        ! sed -E 's/\{[^{}]*\}//g' "$T/text" | grep -nE '[{}|]' || return 1
    done
    for kind in blog wiki projects; do [[ $(srv site_text about-$kind | wc -l) -ge 5 ]] || return 1; done
}
t "тексты: у каждой статьи есть описание, варианты записаны верно" texts_ok
css_ok() {
    local f
    for f in "$T"/site-*/style.css "$T"/d-?/style.css; do
        same "$(tr -cd '{' <"$f" | wc -c)" "$(tr -cd '}' <"$f" | wc -c)" || return 1
        ! grep -nE '\$|:[[:space:]]*;|url\(|@import|http' "$f" || return 1
    done
}
t "стили: скобки сходятся, ничего не грузится со стороны" css_ok
# Настоящий nginx с нашим конфигом. Меняем только порт, сертификат и папку. Вместо Xray — закрытый порт: 502 значит «передал ему»
if command -v nginx >/dev/null && command -v openssl >/dev/null && command -v curl >/dev/null; then
    WEB=$T/web PORT=$((20000 + RANDOM % 12000))
    mkdir -p "$WEB/tmp"
    make_site "$WEB/site/blog.example.com" wiki
    for f in xhttp grpc; do cp -R "$WEB/site/blog.example.com" "$WEB/site/$f.example.com"; done
    openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=blog.example.com -keyout "$WEB/privkey.pem" -out "$WEB/fullchain.pem" 2>/dev/null
    {
        ((EUID)) || echo "user root;"
        printf 'pid %s/pid;\nerror_log %s/error.log;\nevents { }\nhttp {\ninclude /etc/nginx/mime.types;\n' "$WEB" "$WEB"
        for f in client_body proxy fastcgi uwsgi scgi; do echo "${f}_temp_path $WEB/tmp/$f;"; done
        { srv render_nginx_https blog.example.com $SECRET $((PORT + 1)) "" none
          srv render_nginx_https xhttp.example.com $XPATH $((PORT + 2)) "" none "" xhttp
          srv render_nginx_https grpc.example.com $GRPC $((PORT + 3)) "" none "" grpc; } |
            sed "s#listen 443 ssl#listen 127.0.0.1:$PORT ssl#; s#/etc/letsencrypt/live/[a-z.]*#$WEB#; s#/var/www/wired-site#$WEB/site#"
        echo "}"
    } >"$WEB/nginx.conf"
    nginx -p "$WEB" -c "$WEB/nginx.conf" -g 'daemon off;' >"$WEB/out" 2>&1 &
    NGINX=$! FAKE=""
    # Вместо Xray для XHTTP: без x_padding ошибка с лишним заголовком, как у настоящего
    if command -v python3 >/dev/null; then
        python3 - $((PORT + 2)) >/dev/null 2>&1 <<'EOF' &
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        size = len(self.rfile.read(int(self.headers.get("Content-Length") or 0)))
        self.send_response(200 if "x_padding=X" in self.headers.get("Referer", "") or self.command == "OPTIONS" else 400)
        self.send_header("Access-Control-Allow-Origin", "*")
        self.end_headers()
        self.wfile.write(b"%s %s %d" % (self.headers["Host"].encode(), self.path.encode(), size))
    do_POST = do_OPTIONS = do_GET
http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
EOF
        FAKE=$!
    fi
    trap 'kill $NGINX $FAKE 2>/dev/null; wait $NGINX $FAKE 2>/dev/null; rm -rf "$T"' EXIT
    HOST=blog
    get() { curl -sk -m 5 --http1.1 --resolve "$HOST.example.com:$PORT:127.0.0.1" -o "$WEB/body" -D "$WEB/head" -w '%{http_code} %{content_type}' "${@:2}" "https://$HOST.example.com:$PORT$1"; } # путь [параметры curl]
    up() { local i; for i in 1 2 3 4 5 6 7 8 9 10; do [[ $(get /) != 000* ]] && return 0; sleep 0.2; done; cat "$WEB/out" "$WEB/error.log"; return 1; }
    t "nginx запустился с нашим конфигом" up
    all_open() {
        local u n=0
        while IFS= read -r u; do
            n=$((n + 1))
            if [[ $(get "$u") != "200 text/html" ]] || ! grep -qF "<meta property=\"og:url\" content=\"https://blog.example.com$u\">" "$WEB/body"; then echo "$u: $(get "$u")"; return 1; fi
        done < <(sed -n 's#.*<loc>https://blog.example.com\(.*\)</loc>.*#\1#p' "$WEB/site/blog.example.com/sitemap.xml")
        ((n >= 6)) || { echo "страниц в карте: $n"; return 1; }
    }
    t "nginx: главная и все страницы из карты сайта — 200" all_open
    t "nginx: robots.txt, sitemap.xml, стили и значок — 200" same "$(for f in robots.txt sitemap.xml style.css favicon.svg; do get /$f; echo; done | paste -sd '|')" "200 text/plain|200 text/xml|200 text/css|200 image/svg+xml"
    t "nginx: чего нет, то 404" same "$(for f in /nope /nope/ /docs/nope.html /index.php /.env $SECRET/ ${SECRET}x; do get "$f"; echo; done | sort | uniq -c | tr -s ' ')" " 7 404 text/html"
    UP=(-H 'Connection: Upgrade' -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: d2lyZWQtdnBuLWNoZWNrIQ==')
    hidden() { local a b; get /nope >/dev/null; a=$(<"$WEB/body"); get $SECRET >/dev/null; b=$(<"$WEB/body"); same "$(get $SECRET) $(get $SECRET "${UP[@]}" -H 'Upgrade: h2c') $b" "404 text/html 404 text/html $a"; }
    t "nginx: секретный путь без Upgrade: websocket — такая же 404" hidden
    t "nginx: с Upgrade: websocket запрос уходит в Xray" same "$(get $SECRET "${UP[@]}" -H 'Upgrade: websocket')" "502 text/html"
    t "nginx: на обычной странице Upgrade ничего не меняет" same "$(get / "${UP[@]}" -H 'Upgrade: websocket')" "200 text/html"
    foreign() { # адрес [параметры curl] — ответ не отличить от ответа на любой неизвестный адрес: код, заголовки, текст
        get /nope >/dev/null; grep -v '^Date' "$WEB/head" >"$WEB/usual"; cat "$WEB/body" >>"$WEB/usual"
        get "$@" >/dev/null; diff "$WEB/usual" <(grep -v '^Date' "$WEB/head"; cat "$WEB/body")
    }
    PAD=(-H "Referer: https://xhttp.example.com/?x_padding=$(printf 'X%.0s' {1..100})")
    if [[ -n $FAKE ]]; then
        HOST=xhttp t "XHTTP: сайт открывается" same "$(HOST=xhttp get /)" "200 text/html"
        for f in $XPATH $XPATH/ $XPATH/s/0 ${XPATH}x; do HOST=xhttp t "XHTTP: чужой запрос ${f/$XPATH/путь} — обычная 404" foreign "$f"; done
        HOST=xhttp t "XHTTP: чужой POST и OPTIONS — обычная 404" eval "foreign $XPATH/s/0 -d x && foreign $XPATH/s/0 -X OPTIONS -H 'Access-Control-Request-Method: POST'"
        big() { head -c 3000000 /dev/zero >"$T/big"; same "$(get $XPATH/s/0 "${PAD[@]}" --data-binary "@$T/big") $(<"$WEB/body")" "200  xhttp.example.com $XPATH/s/0 3000000"; }
        HOST=xhttp t "XHTTP: запрос клиента доходит до Xray, 3 МБ не отрезаются" big
        hushed() { same "$(get $XPATH/s/0 -H 'Referer: https://xhttp.example.com/?x_padding=')" "404 text/html" && not grep -i access-control "$WEB/head"; }
        HOST=xhttp t "XHTTP: ошибка Xray наружу не видна" hushed
    fi
    AS=(-H 'Content-Type: application/grpc' -H 'TE: trailers' -X POST)
    HOST=grpc t "gRPC: сайт открывается" same "$(HOST=grpc get /)" "200 text/html"
    HOST=grpc t "gRPC: чужой запрос — обычная 404" eval "foreign /$GRPC/Tun && foreign /$GRPC/Tun -d x && foreign /$GRPC && foreign /$GRPC/Tun/x"
    HOST=grpc t "gRPC: другие адреса службы — 404 и клиенту" eval "foreign /$GRPC/Stream \"\${AS[@]}\" && foreign /other/Tun \"\${AS[@]}\""
    HOST=grpc t "gRPC: запрос клиента уходит в Xray" same "$(HOST=grpc; for f in Tun TunMulti; do get /$GRPC/$f "${AS[@]}" --data-binary ''; echo; done | cut -d ' ' -f 1 | paste -sd ' ')" "502 502"
    if [[ $(curl -V) == *HTTP2* ]]; then
        HOST=grpc t "gRPC: домен отвечает по HTTP/2" same "$(HOST=grpc get / --http2 -w '%{http_version}')" 2
    else no "curl без HTTP/2 — у gRPC он не проверен"; fi
    kill $NGINX $FAKE 2>/dev/null
else no "nginx, openssl или curl не установлен — ответы сайта не проверены"; fi
site() { srv eval "exec 3</dev/null; ST=(); $1; YES=1; choose_site; echo \"\$O_SITE \$O_DECOY\""; } # что было и что задано → выбор
t "новая установка: простой сайт" same "$(site :)" "page "
t "установка из прежних версий: переадресация остаётся" same "$(site 'ST[DECOY]=https://example.com/')" "redirect https://example.com/"
t "сайт выбран раньше: остаётся сайт" same "$(site 'ST[SITE]=page ST[DECOY]=https://example.com/')" "page "
t "--decoy без --site: переадресация, как раньше" same "$(site 'O_DECOY=https://example.com/')" "redirect https://example.com/"
t "--site redirect: адрес по умолчанию" same "$(site 'O_SITE=redirect')" "redirect https://www.wikipedia.org/"
t "--site page вместе с --decoy: ошибка" refuse_srv "--site redirect" 'exec 3</dev/null; YES=1 O_SITE=page O_DECOY=https://example.com/; choose_site'
t "--site с другим словом: ошибка" refuse_srv "неправильное значение" 'exec 3</dev/null; YES=1 O_SITE=blog; choose_site'
t "меню: цифра 2 и свой адрес" same "$(srv eval 'exec 3<<<$'"'"'2\nhttps://example.com/'"'"'; ST=(); choose_site 2>/dev/null; echo "$O_SITE $O_DECOY"')" "redirect https://example.com/"
t "меню: Enter — простой сайт, адрес не спрашивает" same "$(srv eval 'exec 3<<<""; ST=(); choose_site 2>/dev/null; echo "$O_SITE $O_DECOY"')" "page "

echo "Профиль Clash и адреса Cloudflare"
clash() { srv eval "ST[CF_IPS]='$1'; render_clash $2 $3"; } # адреса vless mieru
clash "104.16.0.1 104.16.0.2" 1 1 >"$T/c-both"; clash "104.16.0.1 104.16.0.2" 1 0 >"$T/c-vless"; clash "" 1 0 >"$T/c-domain"; clash "" 0 1 >"$T/c-mieru"
for w in xhttp grpc; do way $w "ST[CF_IPS]='104.16.0.1 104.16.0.2'; render_clash 1 1" >"$T/c-$w"; done # их проверят и все общие проверки ниже
group() { sed -n '/^proxy-groups:/,/^rules:/p' "$T/$1" | awk -v g="$2" '$1 == "-" { on = ($3 == g); next } /^    / && on' | sed 's/^ *//' | paste -sd ' '; } # файл группа
field() { grep -E "^ +$2: " "$T/$1" | sed 's/.*: //' | sort | uniq -c | tr -s ' ' | sed 's/^ //' | paste -sd ' '; }
CHECK="url: https://www.gstatic.com/generate_204 interval: 120 lazy: false tolerance: 50"
srv eval 'ST[WS_PROFILE]=simple; render_clash 1 1' >"$T/ws-mieru"
t "простой WS с mieru: первым идёт домен, вторым резерв" same "$(group ws-mieru WIRED)" "type: fallback proxies: [WIRED WS, mieru] $CHECK"
t "добавление mieru не возвращает IP Cloudflare, Chrome или старые правила" not grep -qE 'vless-cf-|client-fingerprint|GEOSITE|GEOIP|^dns:' "$T/ws-mieru"
KNOWN=$(sed -n 's/^readonly CF_KNOWN="\(.*\)"$/\1/p' server.sh)
CF8="vless-cf-1, vless-cf-2, vless-cf-3, vless-cf-4, vless-cf-5, vless-cf-6, vless-cf-7, vless-cf-8"
t "WIRED: адреса Cloudflare, потом mieru, домен последним" same "$(group c-both WIRED)" "type: fallback proxies: [$CF8, mieru, vless-ws] $CHECK"
t "WIRED с XHTTP и gRPC: порядок тот же" same "$(group c-xhttp WIRED) | $(group c-grpc WIRED)" "type: fallback proxies: [$CF8, mieru, vless-xhttp] $CHECK | type: fallback proxies: [$CF8, mieru, vless-grpc] $CHECK"
node() { sed -n '/^  - name: vless-cf-2$/,/^  - name: /p' "$T/$1" | sed '1,/skip-cert-verify/d; $d' | sed 's/^    //' | paste -sd '|'; } # чем узел отличается от других способов
t "узлы WebSocket, XHTTP и gRPC" same "$(node c-both) $(node c-xhttp) $(node c-grpc)" \
    "ws-opts:|  path: /0a1b2c3d4e5f|  headers:|    Host: vpn.example.com alpn: [h2]|xhttp-opts:|  path: $XPATH|  host: vpn.example.com|  mode: auto grpc-opts:|  grpc-service-name: \"$GRPC\""
the_rest() { local w; for w in xhttp grpc; do diff <(sed '/^    network: /,/^  - name: \|^$/{/^    \(network\|alpn\|ws-opts\|xhttp-opts\|grpc-opts\): \?/d; /^      /d}; s/vless-ws/vless-any/' "$T/c-both") <(sed '/^    network: /,/^  - name: \|^$/{/^    \(network\|alpn\|ws-opts\|xhttp-opts\|grpc-opts\): \?/d; /^      /d}; s/vless-'$w'/vless-any/' "$T/c-$w") || return 1; done; }
t "остальной профиль от способа не зависит: DNS, адреса, группа, правила" the_rest
t "WIRED без mieru и только mieru" same "$(group c-vless WIRED) | $(group c-mieru WIRED)" "type: fallback proxies: [$CF8, vless-ws] $CHECK | type: fallback proxies: [mieru] $CHECK"
flat() { local f; for f in "$T"/c-*; do same "$(sed -n '/^proxy-groups:/,/^rules:/s/^  - name: //p' "$f")" WIRED && ! grep -n CLOUDFLARE "$f" || return 1; done; }
t "группа одна, вложенной CLOUDFLARE нет" flat
often() {
    local f n
    for f in "$T"/c-*; do
        n=$(sed -n 's/^    interval: //p' "$f")
        if ((n < 30 || n > 120)) || ! grep -qx '    lazy: false' "$f"; then echo "интервал $n"; return 1; fi
    done
}
t "узлы проверяются не реже раза в 2 минуты и без трафика" often
t "выбор узла не запоминается" same "$(grep -A1 '^profile:' "$T/c-both" | tail -n 1)" "  store-selected: false"
no_direct() { # DIRECT бывает только в правилах, а группа со старым именем PROXY не встречается нигде
    local f
    for f in "$T"/c-*; do
        ! sed -n '/^proxy-groups:/,/^rules:/p' "$f" | grep -nE 'DIRECT|type: select' || return 1
        ! grep -n 'PROXY' "$f" || return 1
        same "$(grep -E '^  - MATCH' "$f")" "  - MATCH,WIRED" || return 1
        same "$(sed -n '/^rules:/,$p' "$f" | grep -oE ',(DIRECT|[A-Z]+)(,no-resolve)?$' | grep -oE '[A-Z]+' | sort -u | paste -sd ' ')" "DIRECT WIRED" || return 1
    done
}
t "в группах нет DIRECT, имя PROXY нигде не осталось, MATCH ведёт в WIRED" no_direct
defined() { # каждое имя в группах — это узел или группа из того же файла
    local f
    for f in "$T"/c-*; do same "$(sed -n 's/^    proxies: \[\(.*\)\]$/\1/p' "$f" | tr -d ' ' | tr ',' '\n' | sort -u)" "$(sed -n 's/^  - name: //p' "$f" | grep -vx WIRED | sort)" || return 1; done
}
t "группы собраны из узлов этого же файла, лишних узлов нет" defined
t "узлы: адреса домена, общие адреса, сам домен" same "$(sed -n 's/^    server: //p' "$T/c-vless" | paste -sd ' ')" "104.16.0.1 104.16.0.2 $KNOWN vpn.example.com"
t "у каждого узла свой servername, Host, uuid, путь и TLS" same "$(for k in servername Host uuid path tls skip-cert-verify; do field c-vless $k; done | paste -sd ' ')" \
    "9 vpn.example.com 9 vpn.example.com 9 11111111-2222-4333-8444-555555555555 9 /0a1b2c3d4e5f 9 true 9 false"
pool() { srv eval "ST[CF_IPS]='$1'; cf_pool"; }
pool_ok() { # какие бы адреса ни были у домена: все общие на месте, без повторов, все из Cloudflare
    local own p ip n
    while IFS= read -r own; do
        ST[CF_IPS]=$own
        p=$(cf_pool | tr ' ' '\n')
        n=$(wc -l <<<"$p")
        for ip in $p; do is_cf_ip "$ip" || { echo "не Cloudflare: $ip"; return 1; }; done
        ((n >= 6 && n <= 12 && n == $(sort -u <<<"$p" | wc -l))) || { echo "адресов $n: «$own» → $p"; return 1; }
        for ip in $KNOWN; do grep -qxF "$ip" <<<"$p" || { echo "нет $ip: «$own» → $p"; return 1; }; done
    done < <(printf '%s\n' "" 104.16.0.1 "104.16.0.1 104.16.0.2 104.16.0.3 104.16.0.4 104.16.0.5 104.16.0.6 104.16.0.7 104.16.0.8" "$KNOWN" "$(cut -d ' ' -f 1,2 <<<"$KNOWN")" "$(cut -d ' ' -f 3,4 <<<"$KNOWN")" "$(cut -d ' ' -f 1 <<<"$KNOWN") 104.16.0.1")
}
t "пул: общие адреса всегда есть, без повторов, только Cloudflare" srv pool_ok
t "пул: общие адреса — те, что договорились" same "$KNOWN" "104.21.29.85 172.67.148.165 188.114.96.0 188.114.97.0 104.21.32.1 172.67.160.1"
t "пул: у домена нет адресов — только общие" same "$(pool "")" "$KNOWN"
t "пул: свои первыми, не больше шести" same "$(pool "104.16.0.1 104.16.0.2 104.16.0.3 104.16.0.4 104.16.0.5 104.16.0.6 104.16.0.7")" "104.16.0.1 104.16.0.2 104.16.0.3 104.16.0.4 104.16.0.5 104.16.0.6 $KNOWN"
dns() { grep -E "^ +\"?$1\"?: " "$T/c-both" | sed 's/^[^[]*//'; }
DIRECT_DNS='["https://1.1.1.1/dns-query", "https://8.8.8.8/dns-query", 1.1.1.1, 8.8.8.8]'
t "DNS: адрес сервера узнаём у 1.1.1.1 и 8.8.8.8" same "$(dns default-nameserver) $(dns proxy-server-nameserver)" "[1.1.1.1, 8.8.8.8] $DIRECT_DNS"
t "DNS: российские сайты — напрямую, мимо VPN" same "$(dns direct-nameserver) $(dns geosite:category-ru) $(dns '\+\.ru.*')" "$DIRECT_DNS $DIRECT_DNS $DIRECT_DNS"
t "DNS: остальные сайты — через VPN" same "$(dns nameserver)" '["https://1.1.1.1/dns-query#WIRED", "https://8.8.8.8/dns-query#WIRED"]'
t "DNS Яндекса нигде нет" not grep -nE '77\.88\.' server.sh "$T"/c-*
cf_edges() { # адреса из двух половин: чужих адресов в проекте быть не должно
    local want a b
    while read -r want a b; do
        if is_cf_ip "$a.$b"; then [[ $want == да ]]; else [[ $want == нет ]]; fi || { echo "ошибка: $a.$b, должно быть $want"; return 1; }
    done <<'EOF'
да 104.16 0.0
да 104.23 255.255
да 104.27 255.255
да 172.64 0.1
да 172.71 255.255
да 188.114 96.7
да 162.159 1.1
да 131.0 75.255
нет 104.15 255.255
нет 104.28 0.0
нет 172.63 255.255
нет 172.72 0.0
нет 188.114 112.0
нет 131.0 76.0
нет 198.18 0.106
нет 192.0 2.10
нет 1.1 1
нет abc def
EOF
}
t "сети Cloudflare: границы" srv cf_edges
# Ответы DNS: порядок разный, есть повторы, CNAME и адрес самого сервера
NET='log() { :; }; curl() { case "$*" in *1.1.1.1/dns-query*) echo "{\"Answer\":[{\"type\":5,\"data\":\"a.example.net.\"},{\"type\":1,\"data\":\"104.16.0.2\"},{\"type\":1,\"data\":\"104.16.0.1\"}]}";; *dns.google/resolve*) echo "{\"Answer\": [{\"type\": 1, \"data\": \"104.16.0.1\"}, {\"type\": 1, \"data\": \"192.0.2.10\"}]}";; esac; }
    dig() { case "$*" in *"NS vpn.example.com "*) ;; *"NS example.com "*) echo "ada.ns.cloudflare.com."; echo "ns1.example.net.";; *"A vpn.example.com @ada.ns.cloudflare.com."*) echo 104.16.0.3; echo ";; timed out";; esac; }'
refresh() { srv eval "$NET; $1; cf_refresh 2>/dev/null; st CF_IPS"; }
t "ответы 1.1.1.1, dns.google и DNS зоны: без повторов, по порядку" same "$(srv eval "$NET; domain_ips vpn.example.com" | paste -sd ' ')" "104.16.0.1 104.16.0.2 104.16.0.3 192.0.2.10"
t "адрес самого сервера в профиль не попадает" same "$(refresh :)" "104.16.0.1 104.16.0.2 104.16.0.3"
t "DNS молчит: прежние адреса остаются" same "$(refresh 'curl() { return 7; }; dig() { return 9; }; ST[CF_IPS]="104.16.0.7 104.16.0.8"')" "104.16.0.7 104.16.0.8"
t "первая установка без DNS: явно предупреждаем об общих адресах" grep -q 'только общие адреса' <<<"$(srv eval 'log() { :; }; domain_ips() { :; }; cf_refresh' 2>&1)"
t "облако выключили: своих адресов у домена больше нет" same "$(refresh 'curl() { echo "{\"Answer\":[{\"data\":\"192.0.2.10\"}]}"; }; dig() { :; }; ST[CF_IPS]=104.16.0.7')" ""

echo "Проверка адресов со стороны клиента (cf-probe)"
lists() { local a b; for a in "CF_KNOWN SEEDS Seeds" "CF_NETS NETS Nets"; do read -r a b c <<<"$a"; same "$(sed -nE "s/^$b=\"(.*)\"\$/\1/p" client/cf-probe.sh)|$(sed -nE "s/^\\\$$c = \"(.*)\"\$/\1/p" $PS1)" "$(sed -nE "s/^readonly $a=\"(.*)\"\$/\1|\1/p" server.sh)" || return 1; done; }
t "списки адресов и сетей те же, что в server.sh" lists
t "cf-probe.ps1 в UTF-8 с BOM: иначе PowerShell 5.1 испортит русские буквы" same "$(head -c 3 $PS1 | od -An -tx1 | tr -d ' \n')" efbbbf
# Настоящий скрипт и поддельная сеть: ALIVE — «адрес=мс», у остальных адресов код CODE
mkdir "$T/net"
cat >"$T/net/curl" <<'EOF'
#!/usr/bin/env bash
case "$*" in
    *1.1.1.1/dns-query*) echo '{"Answer":[{"type":5,"data":"a.example.net."},{"type":1,"data":"104.16.0.1"},{"type":1,"data":"192.0.2.10"}]}' ;;
    *8.8.8.8/resolve*) echo '{"Answer": [{"type": 1, "data": "104.16.0.2"}, {"type": 1, "data": "104.16.0.1"}]}' ;;
    *9.9.9.9/dns-query?dns=AAABAAABAAAAAAAAA3Zwbg*) printf '\0\0\x81\x80\0\1\0\1\0\0\0\0\3vpn\7example\3com\0\0\1\0\1\xc0\x0c\0\1\0\1\0\0\0\x3c\0\4\x68\x10\0\3' ;;
    *--resolve*)
        ip="$*"; ip=${ip#*:443:}; ip=${ip%% *}; echo "$ip" >>"$ASKED"
        case "$*" in # WebSocket по секретному пути, а для XHTTP и gRPC — просто сайт
            *"Upgrade: websocket"*"https://vpn.example.com/0a1b2c3d4e5f") good=101 ;;
            *Upgrade*) exit 3 ;;
            *"https://vpn.example.com/") good=${SITE:-200} ;;
            *) exit 3 ;;
        esac
        for a in $ALIVE; do [[ $ip != ${a%=*} ]] || { printf '%s %s 0.%03d\n' "$ip" $good "${a#*=}"; exit 28; }; done
        echo "$ip ${CODE:-000} 0.000"; exit 28 ;;
    *-sv*) echo "*   Trying ${TRY:-104.16.0.1}:443..." >&2 ;;
esac
EOF
cat >"$T/net/dig" <<'EOF'
#!/bin/sh
case "$*" in *"NS vpn.example.com "*) ;; *"NS example.com "*) echo ada.ns.cloudflare.com. ;; *"A vpn.example.com @ada.ns.cloudflare.com."*) echo 104.16.0.4 ;; esac
EOF
printf '#!/bin/sh\necho "104.21.32.1 via 192.0.2.1 dev ${DEV:-eth0} src 192.0.2.7"\n' >"$T/net/ip"
chmod +x "$T/net/"*
WHO=(--domain vpn.example.com --path /0a1b2c3d4e5f)
probe() { : >"$T/asked"; ASKED="$T/asked" PATH="$T/net:$PATH" $SH client/cf-probe.sh "$@"; } # ALIVE= DEV= … probe параметры
probe_list() { # все источники на месте, чужих и повторов нет
    local ip n
    ALIVE="" probe "${WHO[@]}" >/dev/null 2>&1
    for ip in 104.16.0.1 104.16.0.2 104.16.0.3 104.16.0.4 $KNOWN; do grep -qxF "$ip" "$T/asked" || { echo "не проверен $ip"; return 1; }; done
    n=$(wc -l <"$T/asked")
    ((n > 60 && n == $(sort -u "$T/asked" | wc -l))) || { echo "адресов $n или есть повторы"; return 1; }
    srv eval 'while read -r ip; do is_cf_ip "$ip" || { echo "не Cloudflare: $ip"; exit 1; }; done' <"$T/asked"
}
t "кандидаты: три DoH, DNS зоны, общий список и случайные, только Cloudflare" probe_list
MIX="172.67.160.1=300 104.16.0.3=250 104.21.32.1=80 104.16.0.1=120 104.16.0.4=130"
t "рабочие адреса по возрастанию задержки" same "$(ALIVE=$MIX probe "${WHO[@]}" 2>/dev/null | tr -s ' ' | paste -sd ';')" "104.21.32.1 80 мс;104.16.0.1 120 мс;104.16.0.4 130 мс;104.16.0.3 250 мс;172.67.160.1 300 мс"
says() { # код текст, потом команда
    local code=$1 phrase=$2 out rc=0
    shift 2
    out=$("$@" 2>&1) || rc=$?
    [[ $rc == "$code" && $out == *"$phrase"* ]] || { echo "код $rc, вывод: $out"; return 1; }
}
t "никто не ответил: код 1" says 1 "Ни один адрес не ответил" probe "${WHO[@]}"
CODE=404 t "отвечает 404: дело в пути, а не в провайдере" says 1 "кодом 404 вместо 101" probe "${WHO[@]}"
CODE=521 t "без пути проверяется сайт домена" says 1 "кодом 521 вместо 200" probe --domain vpn.example.com
t "без параметров: ошибка" says 2 "нужен --domain" probe
t "неизвестный параметр: ошибка" says 2 "неизвестный параметр" probe --foo
# Переписанный профиль должен совпасть до буквы с тем, что сделал бы server.sh с этими адресами
want() { srv eval "cf_pool() { echo '104.21.32.1 104.16.0.1 104.16.0.4 104.16.0.3 172.67.160.1'; }; ST[CF_IPS]=; render_clash $1 $2"; }
for m in 1 0; do want 1 $m >"$T/want-$m"; done
write_sh() { cp "$T/$1" "$T/p.yaml"; rm -f "$T/p.yaml.bak"; ALIVE=$MIX probe --write-clash "$T/p.yaml"; }
rewritten() { # чем: файл ожидаемое
    "$1" "$2" >/dev/null 2>&1 || { echo "код $?"; return 1; }
    diff "$T/$3" "$T/p.yaml" && cmp "$T/$2" "$T/p.yaml.bak"
}
t "профиль: только рабочие адреса, остальное прежнее, копия сохранена" rewritten write_sh c-both want-1
t "профиль без mieru" rewritten write_sh c-vless want-0
mixed_kept() {
    sed '0,/client-fingerprint: chrome/s//client-fingerprint: safari/' "$T/c-grpc" >"$T/mixed"
    cp "$T/mixed" "$T/p.yaml"; rm -f "$T/p.yaml.bak"
    ALIVE=$MIX says 2 "различаются" probe --write-clash "$T/p.yaml" &&
        cmp "$T/mixed" "$T/p.yaml" && [[ ! -e $T/p.yaml.bak && ! -s $T/asked ]]
}
t "разные отпечатки: нет запросов и перезаписи" mixed_kept
for w in xhttp grpc; do way $w "cf_pool() { echo '104.21.32.1 104.16.0.1 104.16.0.4 104.16.0.3 172.67.160.1'; }; ST[CF_IPS]=; render_clash 1 1" >"$T/want-$w"; done
t "профиль XHTTP: путь WebSocket не нужен" rewritten write_sh c-xhttp want-xhttp
SITE=302 t "профиль gRPC, на домене переадресация" rewritten write_sh c-grpc want-grpc
# Старый профиль с вложенной группой, списками в столбик, кавычками и переносами Windows
old_style() { sed -E '/^  - name: WIRED/i\  - name: CLOUDFLARE\n    type: url-test\n    proxies:\n      - "vless-cf-1"\n      - "vless-cf-2"\n      - "vless-cf-3"\n    url: x' "$1" | sed -E 's/^(  - name: )(vless-cf-[0-9]+)$/\1"\2"/; s/$/\r/'; }
old_style "$T/c-both" >"$T/c-old"
sed -E '/^  - name: WIRED/i\  - name: CLOUDFLARE\n    type: url-test\n    proxies:\n      - vless-cf-1\n      - vless-cf-2\n      - vless-cf-3\n      - vless-cf-4\n      - vless-cf-5\n    url: x' "$T/want-1" | sed 's/$/\r/' >"$T/want-old"
t "старый профиль: списки в столбик, кавычки, переносы Windows" rewritten write_sh c-old want-old
kept() { # профиль и папка не изменились; остальное — как у says
    cp "$T/c-both" "$T/p.yaml"; rm -f "$T/p.yaml.bak"
    says "$@" --write-clash "$T/p.yaml" && cmp "$T/c-both" "$T/p.yaml" && [[ ! -e $T/p.yaml.bak ]]
}
t "рабочих адресов нет: профиль не тронут" kept 1 "Профиль не изменён" probe
ALIVE=$MIX DEV=tun0 t "включён VPN: профиль не тронут" kept 2 "включён VPN (tun0)" probe
ALIVE=$MIX TRY=198.18.0.25 t "включён Clash с fake-ip: профиль не тронут" kept 2 "включён VPN (fake-ip)" probe
ALIVE=$MIX t "профиль от другого домена не тронут" kept 2 "другой домен" probe --domain other.example.com
t "нет узлов vless-cf: понятная ошибка" says 2 "нет узлов vless-cf-1" probe --write-clash "$T/c-mieru"
eight() { local ips; ips=$(for i in 11 12 13 14 15 16 17 18 19; do printf '104.16.0.%s=%s ' $i $i; done); SEEN=$(ALIVE="104.16.0.1=1 104.16.0.2=2 104.16.0.3=3 104.16.0.4=4 104.21.29.85=5 104.21.32.1=6 172.67.148.165=7 172.67.160.1=8 188.114.96.0=9 188.114.97.0=10 $ips" write_eight); same "$SEEN" "104.16.0.1 104.16.0.2 104.21.29.85 104.21.32.1 172.67.148.165 172.67.160.1 188.114.96.0 188.114.97.0"; }
write_eight() { cp "$T/c-vless" "$T/p.yaml"; probe --write-clash "$T/p.yaml" >/dev/null 2>&1; sed -nE 's/^    server: ([0-9.]+)$/\1/p' "$T/p.yaml" | paste -sd ' '; }
t "в профиль — восемь быстрых, не больше двух из одной сети" eight
if command -v pwsh >/dev/null; then
    cat >"$T/t.ps1" <<'EOF'
. ./client/cf-probe.ps1
function Get-Tunnel { $env:TUNNEL }
function Invoke-Parallel($Code, $Items) {
    if ("$Code" -match 'HttpWebRequest') { '104.16.0.1', '192.0.2.10', '104.16.0.2', '104.16.0.3', '104.16.0.4'; return }
    $alive = @{}; foreach ($a in "$env:ALIVE".Split(' ')) { if ($a) { $k, $v = $a.Split('='); $alive[$k] = [int]$v } }
    Set-Content $env:ASKED @($Items | ForEach-Object { $_[0] })
    foreach ($i in $Items) { [pscustomobject]@{ Ip = $i[0]; Code = $(if ($alive[$i[0]]) { if ($i[2] -eq '/') { [int]"0$env:SITE" + 200 * !$env:SITE } else { 101 } } else { [int]$env:CODE }); Ms = [int]$alive[$i[0]] } }
}
try { Invoke-Main $args } catch { Write-Note "Ошибка: $($_.Exception.Message)"; $Rc = 2 }
exit $Rc
EOF
    probe() { : >"$T/asked"; ASKED="$T/asked" pwsh -NoProfile -File "$T/t.ps1" "$@"; } # дальше то же самое, но для Windows-скрипта
    t "PowerShell: кандидаты" probe_list
    t "PowerShell: рабочие адреса по возрастанию задержки" same "$(ALIVE=$MIX probe "${WHO[@]}" | grep мс | tr -s ' ' | paste -sd ';')" "104.21.32.1 80 мс;104.16.0.1 120 мс;104.16.0.4 130 мс;104.16.0.3 250 мс;172.67.160.1 300 мс"
    t "PowerShell: профиль" rewritten write_sh c-both want-1
    t "PowerShell: разные отпечатки не затираются" mixed_kept
    t "PowerShell: старый профиль" rewritten write_sh c-old want-old
    t "PowerShell: профиль XHTTP" rewritten write_sh c-xhttp want-xhttp
    SITE=302 t "PowerShell: профиль gRPC, на домене переадресация" rewritten write_sh c-grpc want-grpc
    t "PowerShell: рабочих адресов нет" kept 1 "Профиль не изменён" probe
    CODE=404 t "PowerShell: отвечает 404" says 1 "кодом 404 вместо 101" probe "${WHO[@]}"
    ALIVE=$MIX TUNNEL="Meta Tunnel" t "PowerShell: включён VPN" kept 2 "включён VPN (Meta Tunnel)" probe
    ALIVE=$MIX t "PowerShell: другой домен" kept 2 "другой домен" probe --domain other.example.com
    t "PowerShell: восемь быстрых" eight
    t "PowerShell: без параметров ошибка" says 2 "нужен --domain" pwsh -NoProfile -File $PS1
else no "PowerShell не установлен — cf-probe.ps1 не запускался"; fi

echo "Подписка"
TOKEN=$(printf 'ab%.0s' {1..24}) # выдуманный: 48 знаков
nginx_sub() { srv render_nginx_https vpn.example.com /p 10000 https://www.wikipedia.org/ none "$TOKEN"; }
nginx_sub >"$T/sub"
SUB="$T/sub"
has() { [[ $(grep -cF -- "$1" "$SUB") == "$2" ]] || { echo "ждали $2 раза: $1"; cat "$SUB"; return 1; }; }
t "nginx: без подписки её адресов нет" not grep -q '/sub/' <<<"$(nginx_https none)"
t "nginx: два точных адреса с токеном" same "$(grep -o 'location = /sub/.* {' "$SUB")" "location = /sub/$TOKEN/clash.yaml {"$'\n'"location = /sub/$TOKEN/vless.txt {"
t "nginx: файлы берутся из папки токена" has "alias /var/www/wired-sub/$TOKEN/" 2
t "nginx: только GET" has 'if ($request_method != GET) { return 405; }' 2
t "nginx: список файлов закрыт" has 'autoindex off;' 2
t "nginx: ответ не кэшируется" has 'add_header Cache-Control "no-store" always;' 2
t "nginx: поисковикам нельзя" has 'add_header X-Robots-Tag "noindex, nofollow" always;' 2
t "nginx: Clash обновляет профиль сам, раз в 12 часов" has 'add_header Profile-Update-Interval 12 always;' 1
t "nginx: токен не попадает в журналы" same "$(grep -cE 'error_log /dev/null crit;|^        access_log off;' "$SUB")" 4
t "nginx: остальные адреса — по-прежнему заглушка" has 'location / { return 302 https://www.wikipedia.org/; }' 1
sub() { srv eval "ST[SUB_TOKEN]=$TOKEN; $1"; }
t "адрес подписки" same "$(sub 'sub_url clash.yaml')" "https://vpn.example.com/sub/$TOKEN/clash.yaml"
t "ссылка для Clash" same "$(sub sub_link)" "clash://install-config?url=https%3A%2F%2Fvpn.example.com%2Fsub%2F$TOKEN%2Fclash.yaml"
t "без VLESS подписки нет: понятная ошибка" refuse_srv "Сначала установите его" 'cmd_subscription'
t "токен: 48 знаков 0-9a-f" srv is_token "$TOKEN"
t "токен: чужое значение не принимается" not srv is_token "$TOKEN/../x"
t "токен не виден в списке процессов" same "$(sub 'curl() { echo "$@"; }; sub_get clash.yaml "$(st SUB_TOKEN)" -m 5')" "-q -s --noproxy * -m 5 -K -"
t "токен длинный и случайный" grep -q 'token=$(openssl rand -hex 24)' server.sh

echo "Анимация и вид"
art_ok() { # размер каждой строки, знаки, номера кадров
    awk '
        $1 == "size" { w = $2; h = $3; n = 0; sizes++; next }
        left > 0 { left--; if (length($0) > w || /[^ -~]/) { print "строка " NR; bad = 1 } next }
        $1 == "order" { max = 0; for (i = 2; i <= NF; i++) if ($i > max) max = $i }
        $1 == "frame" { if ($2 != n) { print "кадр " $2; bad = 1 } n++; left = h; if (n > max) full++ }
        END { if (sizes != 2 || full != 2) { print "размеров " sizes ", полных " full; bad = 1 } exit bad }' success.txt
}
t "success.txt: кадры целые" art_ok
t "маленький размер помещается в окно 80x24" awk '$1 == "size" && $2 < 80 && $3 < 24 { ok = 1 } END { exit !ok }' success.txt
frames() { srv art_frames success.txt 22; }
t "кадров столько, сколько в файле" same "$(frames | tr -cd '\001' | wc -c)" 5
t "анимация чёрно-белая: кадры без цвета" not grep -q $'\e\[[0-9;]*m' <<<"$(frames)"
t "без экрана анимации нет" same "$(srv eval 'HAS_TTY=1; celebrate' 2>&1)" ""
t "в шапке видны способ и число клиентов" same "$(srv eval 'ST[VLESS]=1 ST[GUEST_UUID]=test; banner' 2>&1 | grep -cE 'WebSocket · vpn.example.com|2 из 2')" 2
t "шапка показывает, чья подписка включена" same "$(srv eval 'ST[VLESS]=1 ST[GUEST_UUID]=test ST[GUEST_TOKEN]=test; banner' 2>&1 | grep -cE 'Подписки +второй пользователь')" 1
t "без экрана вывод без управляющих знаков" not grep -q $'\e' <<<"$(srv eval 'log() { :; }; step a; ok b; warn c; bad d; err e; title f; note g; banner; run true' 2>&1)"

echo "Метаданные провайдера"
t "фильтр в службе Xray" grep -qx 'IPAddressDeny=169.254.0.0/16 100.100.100.200/32 fd00:ec2::254/128' <<<"$(srv eval 'XRAY_BIN=x; dns_in_meta() { return 1; }; render_xray_unit')"
t "обычный DNS: файл resolv.conf не подменяем" not grep -q resolv.conf <<<"$(srv eval 'dns_in_meta() { return 1; }; render_guard')"
t "DNS на закрытом адресе: службы получают другой" grep -q '^BindReadOnlyPaths=/etc/wired-vpn/resolv.conf:/etc/resolv.conf$' <<<"$(srv eval 'dns_in_meta() { :; }; render_guard')"

echo "Три варианта mieru"
variant() { # ответ на вопрос, вариант сейчас → что выбрано
    srv eval "exec 3<<<'$1'; ST[MIERU_EXIT]=$2; choose_variant 2>/dev/null; echo \$O_EXIT"
}
t "1 — обычная" same "$(variant 1 '')" direct
t "2 — с WARP" same "$(variant 2 '')" warp
t "3 — с двумя IP" same "$(variant 3 '')" ip2
t "Enter в первый раз — обычная" same "$(variant '' '')" direct
t "Enter потом — вариант не меняется" same "$(variant '' warp)" warp
t "--exit задан: вопроса нет" same "$(srv eval 'exec 3</dev/null; O_EXIT=ip2; choose_variant; echo $O_EXIT')" ip2
t "--yes: обычная без вопроса" same "$(srv eval 'exec 3</dev/null; YES=1; choose_variant; echo $O_EXIT')" direct

echo "Без вопросов, WARP, второй IP"
t "--yes без домена: ошибка, а не ожидание ввода" refuse_srv "нужен параметр" 'YES=1; ask O_DOMAIN "Домен" "" is_domain'
IP2='ip() { :; }; route_src() { echo 192.0.2.10; }; YES=1 O_ENTRY_IP=192.0.2.10 O_EXIT_IP=192.0.2.20 O_EXIT_GW=192.0.2.1'
t "ip2 с --yes: без --accept-net-change отказ" refuse_srv "--accept-net-change" "$IP2; ask_dual_ip"
t "ip2 с --yes и --accept-net-change: разрешено" srv eval "$IP2; O_NET_OK=1; ask_dual_ip"
t "ip2 уже настроен провайдером: согласие не нужно" srv eval "$IP2; route_src() { echo 192.0.2.20; }; ask_dual_ip"
WARP='log() { :; }; sleep() { :; }; run() { :; }; mita() { cat "$CFG"; }; warp_trace() { printf "ip=%s\nwarp=%s\n" "$IP" "$ON"; }'
warp() { srv eval "CFG=$T/$1 IP=$2 ON=$3; $WARP; check_mieru_warp 40000 192.0.2.10"; }
srv render_mita 30443 u p warp 192.0.2.10 40000 >"$T/w-warp"; srv render_mita 30443 u p direct 192.0.2.10 40000 >"$T/w-direct"
t "WARP работает: проверка проходит" warp w-warp 203.0.113.5 on
t "WARP отключён: проверка не проходит" not warp w-warp 203.0.113.5 off
t "WARP показывает IP сервера: не проходит" not warp w-warp 192.0.2.10 on
t "mita настроена мимо WARP: не проходит" not warp w-direct 203.0.113.5 on
t "порт WARP после отключения закрыт: проходит" srv eval "$WARP; warp_trace() { return 7; }; warp_shut_when_off 40000"
t "порт WARP после отключения пускает напрямую: не проходит" not srv eval "IP=192.0.2.10 ON=off; $WARP; warp_shut_when_off 40000"

echo
echo "Итого: $n_ok прошло, $n_fail не прошло, $n_skip пропущено"
[[ $n_fail == 0 ]]
