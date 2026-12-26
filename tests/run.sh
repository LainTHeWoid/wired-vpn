#!/usr/bin/env bash
# Быстрые проверки без серверов и без root:  bash tests/run.sh
# После правки скриптов обновить суммы:       bash tests/run.sh sums
# shellcheck disable=SC2016  # код в одинарных кавычках раскроет srv, а не этот файл
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1

SCRIPTS=(install.sh server.sh uninstall.sh)
if [[ ${1:-} == sums ]]; then
    sha256sum "${SCRIPTS[@]}" >SHA256SUMS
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
for f in install.sh uninstall.sh; do t "$f" $SH -n $f; done
t "нет Windows-переносов строк" not grep -l $'\r' "${SCRIPTS[@]}" tests/run.sh
t "SHA256SUMS совпадает (иначе: bash tests/run.sh sums)" sha256sum -c --quiet SHA256SUMS
if command -v shellcheck >/dev/null; then t "shellcheck" shellcheck -x "${SCRIPTS[@]}" tests/run.sh; else no "shellcheck не установлен — пропуск"; fi

echo "Адрес проекта и справка"
address() {
    local v bases
    v=$(sed -n 's/^readonly WV_VERSION="\(.*\)"$/\1/p' server.sh)
    ! grep -n 'YOUR[_]' "${SCRIPTS[@]}" README.md || return 1
    bases=$(grep -ohE 'https://raw\.githubusercontent\.com/[^/]+/[^/]+/v[0-9.]+[0-9]' install.sh README.md | sort -u)
    if [[ $(wc -l <<<"$bases") != 1 || $bases != */v$v ]]; then echo "адреса: $bases, версия: $v"; return 1; fi
}
t "адрес везде один, тег совпадает с версией" address
readme_flags() {
    local f bad=0
    while IFS= read -r f; do
        grep -qE -- "^ +(--[a-z-]+ \| )*$f( |\))" server.sh || { echo "server.sh не знает $f"; bad=1; }
    done < <(grep -oE -- '--(yes|purge|rotate|exit|domain|cert|email|port|server|entry|accept|replace)[a-z0-9-]*' README.md | sort -u)
    return $bad
}
t "все параметры из README есть в server.sh" readme_flags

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
    local found
    found=$(grep -ohE '\b([0-9]{1,3}\.){3}[0-9]{1,3}\b' "${FILES[@]}" | sort -u |
        grep -vE '^(0\.|10\.|127\.|128\.0\.0\.0|169\.254\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.|100\.64\.|224\.|255\.|192\.0\.2\.|198\.51\.100\.|203\.0\.113\.|100\.100\.100\.200$|1\.1\.1\.1$|8\.8\.8\.8$|77\.88\.8\.[18]$)')
    [[ -z $found ]] || { echo "$found"; return 1; }
}
t "нет чужих публичных IP" public_ips
uuids() { ! grep -nHoiE '\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b' "${FILES[@]}" | grep -v '11111111-2222-4333-8444-555555555555'; }
t "нет настоящих UUID" uuids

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
t "Clash: два сервера — запасной включается сам" grep -q 'type: fallback' <<<"$(srv render_clash 1 1)"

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
refuse_srv() { # ожидаемая_причина код
    local out
    if out=$(srv eval "$2" 2>&1 </dev/null); then echo "не отказал: $out"; return 1; fi
    [[ $out == *"$1"* ]] || { echo "другая причина: $out"; return 1; }
}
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
