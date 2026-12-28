#!/usr/bin/env bash
# Необязательный сквозной тест Linux. Запускать через unshare -n, см. docs/vless-lab.md.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
if [[ $(readlink /proc/self/ns/net) == "$(readlink /proc/1/ns/net)" || $(ip -o link show | cut -d: -f2) != ' lo' ]]; then
    echo "Нужна отдельная пустая сеть: unshare -n bash tests/loopback.sh" >&2
    exit 2
fi
ip link set lo up
ip address add 192.0.2.9/32 dev lo
ip address add 192.0.2.10/32 dev lo
# shellcheck source=../server.sh
source ./server.sh
log() { :; }
tmp=$(mktemp -d)
workers=()
cleanup() {
    local pid
    for pid in "${workers[@]}"; do kill "$pid" 2>/dev/null || true; done
    wait || true
    workers=()
}
trap 'cleanup; rm -rf -- "$tmp"' EXIT
export SSL_CERT_FILE="$tmp/fullchain.pem" CURL_CA_BUNDLE="$tmp/fullchain.pem"
domain=vpn.example.com
if [[ ${1:-} == --edge ]]; then domain=other.example.net; fi
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=$domain" \
    -addext "subjectAltName=DNS:$domain,IP:192.0.2.10" -keyout "$tmp/privkey.pem" -out "$SSL_CERT_FILE" 2>/dev/null
origin=443
if [[ ${1:-} == --edge ]]; then
    origin=127.0.0.1:443
    # Клиент доверяет сертификату внешнего узла, nginx на этом узле — сертификату origin.
    openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=edge.example.com" \
        -addext "subjectAltName=DNS:$domain" -keyout "$tmp/edge.key" -out "$tmp/edge.pem" 2>/dev/null
    export SSL_CERT_FILE="$tmp/edge.pem"
fi

render_edge() {
    local listen="listen 192.0.2.9:443 ssl http2;"
    if nginx_ge 1.25.1; then listen="listen 192.0.2.9:443 ssl; http2 on;"; fi
    cat <<EOF
    server {
        $listen
        server_name $domain;
        ssl_certificate $tmp/edge.pem;
        ssl_certificate_key $tmp/edge.key;
        location / {
EOF
    if [[ $1 == grpc ]]; then
        cat <<EOF
            grpc_pass grpcs://127.0.0.1:443;
            grpc_set_header Host \$host;
            grpc_ssl_server_name on;
            grpc_ssl_name $domain;
            grpc_ssl_verify on;
            grpc_ssl_trusted_certificate $tmp/fullchain.pem;
EOF
    else
        cat <<EOF
            proxy_pass https://127.0.0.1:443;
            proxy_http_version 1.1;
            proxy_set_header Host \$host;
            proxy_set_header Upgrade \$http_upgrade;
            proxy_set_header Connection \$http_connection;
            proxy_buffering off;
            proxy_request_buffering off;
            proxy_ssl_server_name on;
            proxy_ssl_name $domain;
            proxy_ssl_verify on;
            proxy_ssl_trusted_certificate $tmp/fullchain.pem;
EOF
    fi
    echo '        }'
    echo '    }'
}

head -c 32768 /dev/urandom >"$tmp/small"
head -c 1048576 /dev/urandom >"$tmp/large"
ST[DOMAIN]=$domain ST[VLESS_UUID]=$(</proc/sys/kernel/random/uuid)
ST[WS_PATH]=$(tr_new ws) ST[GRPC_SERVICE]=testservice ST[XHTTP_PATH]=/xhttp-test
if [[ -n ${WIRED_GEO_DIR:-} ]]; then
    # Полные профили с правилами GEOSITE и GEOIP. В стенде нет внешней сети для скачивания баз.
    mkdir "$tmp/full"
    cp "$WIRED_GEO_DIR"/{geosite.dat,country.mmdb} "$tmp/full/"
    ST[SERVER_PUBLIC]=192.0.2.10 ST[MIERU_PORT]=30443 ST[MIERU_USER]=test ST[MIERU_PASS]=test
    full_profile() {
        render_clash "$1" "$2" >"$tmp/full/config.yaml"
        mihomo -t -d "$tmp/full" -f "$tmp/full/config.yaml" >"$tmp/full.log" ||
            { cat "$tmp/full.log"; return 1; }
        echo "ok full $3"
    }
    full_profile 0 1 mieru
    for tr in ws grpc xhttp; do
        ST[TRANSPORT]=$tr
        full_profile 1 0 "$tr"
        full_profile 1 1 "$tr+mieru"
    done
    ST[TRANSPORT]=ws ST[WS_PROFILE]=simple
    full_profile 1 0 ws-simple
    full_profile 1 1 ws-simple+mieru
    unset 'ST[WS_PROFILE]'
fi
start_test_xray() {
    render_xray 10000 "${ST[VLESS_UUID]}" "$secret" "" "$tr" "$domain" >"$tmp/xray.json"
    xray run -test -c "$tmp/xray.json" >"$tmp/test.log"
    # Freedom по умолчанию блокирует TEST-NET. Только для изолированной копии разрешаем тестовый HTTPS.
    jq '.outbounds[0].settings.finalRules = [{action:"allow", network:"tcp", ip:["192.0.2.10/32"], port:8443}]' \
        "$tmp/xray.json" >"$tmp/isolated.json"
    xray run -c "$tmp/isolated.json" >"$tmp/xray.log" 2>&1 &
    workers[0]=$!
    wait_port t 10000 5 || { cat "$tmp/xray.log"; exit 1; }
}

for tr in xhttp ws grpc; do
    ST[TRANSPORT]=$tr
    secret=$(tr_secret "$tr")
    if [[ $tr == ws ]]; then
        ST[GUEST_UUID]=$(</proc/sys/kernel/random/uuid)
        ST[GUEST_TOKEN]=$(openssl rand -hex 24)
        guest_dir="$tmp/sub/${ST[GUEST_TOKEN]}"
        mkdir -p "$guest_dir"
        render_guest clash.yaml >"$guest_dir/clash.yaml"
        render_guest vless.txt >"$guest_dir/vless.txt"
    fi
    {
        cat <<EOF
daemon off;
master_process off;
pid $tmp/nginx.pid;
error_log stderr warn;
events {}
http {
    access_log off;
    server {
        listen 192.0.2.10:8443 ssl;
        ssl_certificate $tmp/fullchain.pem;
        ssl_certificate_key $tmp/privkey.pem;
        location = /small { alias $tmp/small; }
        location = /large { alias $tmp/large; }
        location / { return 404; }
    }
EOF
        render_nginx_https "$domain" "$secret" 10000 https://example.com/ none '' "$tr" |
            sed "s|/etc/letsencrypt/live/$domain/|$tmp/|g; s|listen 443 ssl|listen $origin ssl|; s|$SUB_ROOT/|$tmp/sub/|g"
        if [[ $origin != 443 ]]; then render_edge "$tr"; fi
        echo '}'
    } >"$tmp/nginx.conf"
    nginx -t -q -e stderr -p "$tmp" -c "$tmp/nginx.conf"
    start_test_xray
    nginx -e stderr -p "$tmp" -c "$tmp/nginx.conf" &
    workers+=("$!")
    wait_port t 10000 5 && wait_port t 443 5 || exit 1
    check_vless_local "$domain" "$secret" redirect "$tr"
    render_clash 1 0 >"$tmp/clash.yaml"
    python3 client/vless_lab.py "$tmp/clash.yaml" --ip 192.0.2.9 --out "$tmp/$tr"
    if [[ $tr == ws ]]; then
        # Отдельно передаём данные с полным профилем новой установки, включая правила и группу WIRED.
        ST[WS_PROFILE]=simple
        render_clash 1 0 >"$tmp/ws/installed.yaml"
        unset 'ST[WS_PROFILE]'
        for file in clash.yaml vless.txt; do
            sub_get "$file" "${ST[GUEST_TOKEN]}" --resolve "$domain:443:127.0.0.1" -m 5 >"$tmp/guest-$file"
            cmp "$tmp/guest-$file" "$guest_dir/$file"
        done
        cp "$tmp/guest-clash.yaml" "$tmp/ws/guest.yaml"
    fi
    configs=("$tmp/$tr"/*.yaml)
    if [[ $tr == ws ]]; then
        cp "$tmp/ws/guest.yaml" "$tmp/revoked.yaml"
        configs+=("$tmp/revoked.yaml" "$tmp/ws/installed.yaml")
    fi
    for config in "${configs[@]}"; do
        proxy_port=17893
        if [[ $config == "$tmp/revoked.yaml" ]]; then
            # Оставляем маршрут и TLS прежними. Из списка Xray удаляем только второй ключ.
            # Отвергнутое соединение оставляет порт SOCKS в TIME_WAIT. Для этой пробы выделяем свой.
            proxy_port=17894
            kill "${workers[0]}"
            wait "${workers[0]}" || true
            unset 'ST[GUEST_UUID]' 'ST[GUEST_TOKEN]'
            start_test_xray
        fi
        # Эмулировать локальный ответ DNS только в тестовом экземпляре Mihomo.
        python3 -c 'import sys, yaml
cfg = yaml.safe_load(sys.stdin)
cfg["hosts"] = {sys.argv[1]: "192.0.2.9"}
assert cfg["mixed-port"] == 17893
cfg["mixed-port"] = int(sys.argv[2])
yaml.safe_dump(cfg, sys.stdout)' "$domain" "$proxy_port" <"$config" >"$tmp/test.yaml"
        mihomo -t -d "$tmp" -f "$tmp/test.yaml" >"$tmp/test.log"
        mihomo -d "$tmp" -f "$tmp/test.yaml" >"$tmp/core.log" 2>&1 &
        core=$!
        workers+=("$core")
        wait_port t "$proxy_port" 5 || { cat "$tmp/core.log"; exit 1; }
        if [[ $config == "$tmp/revoked.yaml" ]]; then
            if curl -q --proxy "socks5h://127.0.0.1:$proxy_port" --noproxy unused.invalid -fs -m 5 \
                https://192.0.2.10:8443/small -o /dev/null; then
                echo "Отозванный ключ принят" >&2; exit 1
            fi
        else
            for file in small large small; do
                curl -q --proxy "socks5h://127.0.0.1:$proxy_port" --noproxy unused.invalid -fsS -m 15 \
                    "https://192.0.2.10:8443/$file" | cmp "$tmp/$file" - ||
                    { cat "$tmp/core.log" "$tmp/xray.log"; exit 1; }
            done
        fi
        echo "ok ${config##*/}"
        kill "$core"
        wait "$core" || true
        unset 'workers[-1]'
    done
    python3 -B client/measure.py "$tmp/$tr" --only "$tr-ip-default" --small https://192.0.2.10:8443/small \
        --large https://192.0.2.10:8443/large --large-bytes 1048576 --rate 131072
    cleanup
done
