#!/usr/bin/env bash
# Быстрые проверки без серверов и без root:  bash tests/run.sh
# После правки скриптов обновить суммы:       bash tests/run.sh sums
# shellcheck disable=SC2016  # код в одинарных кавычках раскроет srv, а не этот файл
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1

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
if command -v shellcheck >/dev/null; then t "shellcheck" shellcheck -x "${SCRIPTS[@]}" tests/run.sh; else no "shellcheck не установлен — пропуск"; fi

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
    done < <(grep -oE -- '--(yes|purge|rotate|exit|domain|cert|email|port|server|entry|accept|replace|site|decoy)[a-z0-9-]*' README.md | sort -u)
    return $bad
}
t "все параметры из README есть в server.sh" readme_flags
probe_flags() {
    local f file
    while IFS= read -r f; do
        for file in client/cf-probe.sh $PS1; do grep -qE -- "^  $f " "$file" || { echo "$file не знает $f"; return 1; }; done
    done < <(grep -oE 'cf-probe\.(sh|ps1) --[a-z-]+|--(domain|path) [^ `]+ --path' README.md | grep -oE -- '--[a-z-]+' | sort -u)
}
t "параметры cf-probe из README есть в обоих скриптах" probe_flags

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

echo "Сайт-заглушка"
srv render_nginx_https vpn.example.com /p 10000 "" none >"$T/n-page"
line() { grep -qxF -- "$2" "$T/$1" || { echo "нет строки: $2"; cat "$T/$1"; return 1; }; } # файл строка
t "nginx: файлы сайта из папки домена" line n-page '    root /var/www/wired-site/vpn.example.com;'
t "nginx: чего нет, то 404" line n-page '    location / { try_files $uri $uri/ =404; }'
t "nginx: секретный путь без WebSocket — тоже 404" line n-page '        if ($http_upgrade !~* "^websocket$") { return 404; }'
t "nginx: WebSocket по точному пути идёт в Xray" same "$(sed -n '/location = \/p {/,/^    }/p' "$T/n-page" | grep -cE 'proxy_pass http://127.0.0.1:10000;|Upgrade \$http_upgrade;')" 2
t "nginx: свой сайт никуда не переадресует" not grep -q 'return 302' "$T/n-page"
t "nginx: в режиме переадресации папки сайта нет" not grep -qE 'root |try_files|404' <<<"$(nginx_https none)"
page_ok() { # каждый вид страницы: домен в заголовке, все файлы свои, запретных слов нет
    local kind i d=blog.example.com
    for kind in personal notes projects; do
        for i in 1 2 3 4 5; do
            site_html $d $kind >"$T/page"
            grep -q "^<title>[A-Z][a-z]* — $d</title>\$" "$T/page" || { echo "$kind: нет домена в заголовке"; return 1; }
            [[ $(grep -oE '(href|src|action)="[^"]*"' "$T/page" | sort | paste -sd ' ') == 'href="/favicon.svg" href="/style.css"' ]] || { echo "$kind: чужие ссылки"; return 1; }
            [[ $(grep -c '^<h2>..*</h2>$' "$T/page") == 4 && $(sort "$T/page" | grep '^<h2>' | uniq -d) == "" ]] || { echo "$kind: разделов не четыре"; return 1; }
            [[ $(grep -oE '<(article|h1|h2|p|main|header|footer|time|body|html|head|title)[ >]' "$T/page" | wc -l) == $(grep -oE '</[a-z0-9]+>' "$T/page" | wc -l) ]] || { echo "$kind: незакрытый тег"; return 1; }
        done
    done
}
t "страница: домен в заголовке, 4 раздела, только свои файлы" srv page_ok
neutral() { # в том, что видит посторонний, — все тексты целиком, а не только выпавшие
    local bad
    bad=$( { sed -n '/^site_text() {/,/^# Готовый сайт/p' server.sh | grep -v '^#'; } | grep -niE 'vpn|proxy|vless|xray|wired|mieru|clash|tunnel|прокси|туннел' | grep -v '^1:')
    [[ -z $bad ]] || { echo "$bad"; return 1; }
}
t "страница: нейтральные тексты, ни слова про VPN" neutral
differ() { [[ $(for _ in 1 2 3 4 5 6; do { site_html blog.example.com notes; site_css "$(rnd 0 359)"; } | md5sum; done | sort -u | wc -l) -ge 5 ]]; }
t "у одного домена страницы каждый раз разные" srv differ
if command -v python3 >/dev/null; then
    xml() { srv site_icon blog.example.com 200 | python3 -c 'import sys, xml.dom.minidom as m; d = m.parse(sys.stdin); sys.exit(0 if d.documentElement.tagName == "svg" and d.getElementsByTagName("text")[0].firstChild.data == "B" else 1)'; }
    t "значок: правильный SVG с первой буквой домена" xml
fi
css_ok() { site_css 200 >"$T/css"; [[ $(tr -cd '{' <"$T/css" | wc -c) == $(tr -cd '}' <"$T/css" | wc -c) ]] && ! grep -nE '\$|:[[:space:]]*;|url\(|@import' "$T/css"; }
t "стили: скобки сходятся, ничего не грузится со стороны" srv css_ok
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
group() { sed -n '/^proxy-groups:/,/^rules:/p' "$T/$1" | awk -v g="$2" '$1 == "-" { on = ($3 == g); next } /^    / && on' | sed 's/^ *//' | paste -sd ' '; } # файл группа
field() { grep -E "^ +$2: " "$T/$1" | sed 's/.*: //' | sort | uniq -c | tr -s ' ' | sed 's/^ //' | paste -sd ' '; }
CHECK="url: https://www.gstatic.com/generate_204 interval: 120 lazy: false tolerance: 50"
KNOWN=$(sed -n 's/^readonly CF_KNOWN="\(.*\)"$/\1/p' server.sh)
CF8="vless-cf-1, vless-cf-2, vless-cf-3, vless-cf-4, vless-cf-5, vless-cf-6, vless-cf-7, vless-cf-8"
t "WIRED: адреса Cloudflare, потом mieru, домен последним" same "$(group c-both WIRED)" "type: fallback proxies: [$CF8, mieru, vless-ws] $CHECK"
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
        [[ "$*" == *"https://vpn.example.com/0a1b2c3d4e5f" ]] || exit 3
        for a in $ALIVE; do [[ $ip != ${a%=*} ]] || { printf '%s 101 0.%03d\n' "$ip" "${a#*=}"; exit 28; }; done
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
    local code=$1 text=$2 out rc=0
    shift 2
    out=$("$@" 2>&1) || rc=$?
    [[ $rc == "$code" && $out == *"$text"* ]] || { echo "код $rc, вывод: $out"; return 1; }
}
t "никто не ответил: код 1" says 1 "Ни один адрес не ответил" probe "${WHO[@]}"
CODE=404 t "отвечает 404: дело в пути, а не в провайдере" says 1 "кодом 404 вместо 101" probe "${WHO[@]}"
t "без параметров и с чужими: ошибка" says 2 "нужны --domain и --path" probe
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
    foreach ($i in $Items) { [pscustomobject]@{ Ip = $i[0]; Code = $(if ($alive[$i[0]]) { 101 } else { [int]$env:CODE }); Ms = [int]$alive[$i[0]] } }
}
try { Invoke-Main $args } catch { Write-Note "Ошибка: $($_.Exception.Message)"; $Rc = 2 }
exit $Rc
EOF
    probe() { : >"$T/asked"; ASKED="$T/asked" pwsh -NoProfile -File "$T/t.ps1" "$@"; } # дальше то же самое, но для Windows-скрипта
    t "PowerShell: кандидаты" probe_list
    t "PowerShell: рабочие адреса по возрастанию задержки" same "$(ALIVE=$MIX probe "${WHO[@]}" | grep мс | tr -s ' ' | paste -sd ';')" "104.21.32.1 80 мс;104.16.0.1 120 мс;104.16.0.4 130 мс;104.16.0.3 250 мс;172.67.160.1 300 мс"
    t "PowerShell: профиль" rewritten write_sh c-both want-1
    t "PowerShell: старый профиль" rewritten write_sh c-old want-old
    t "PowerShell: рабочих адресов нет" kept 1 "Профиль не изменён" probe
    CODE=404 t "PowerShell: отвечает 404" says 1 "кодом 404 вместо 101" probe "${WHO[@]}"
    ALIVE=$MIX TUNNEL="Meta Tunnel" t "PowerShell: включён VPN" kept 2 "включён VPN (Meta Tunnel)" probe
    ALIVE=$MIX t "PowerShell: другой домен" kept 2 "другой домен" probe --domain other.example.com
    t "PowerShell: восемь быстрых" eight
    t "PowerShell: без параметров ошибка" says 2 "нужны --domain и --path" pwsh -NoProfile -File $PS1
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
t "токен не виден в списке процессов" same "$(sub 'curl() { echo "$@"; }; sub_get clash.yaml "$(st SUB_TOKEN)" -m 5')" "-s -m 5 -K -"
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
