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
ST[DOMAIN]=$domain ST[VLESS_UUID]=11111111-2222-4333-8444-555555555555
ST[WS_PATH]=/ws-test ST[GRPC_SERVICE]=testservice ST[XHTTP_PATH]=/xhttp-test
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
fi
for tr in xhttp ws grpc; do
    ST[TRANSPORT]=$tr
    secret=$(tr_secret "$tr")
    render_xray 10000 "${ST[VLESS_UUID]}" "$secret" "" "$tr" "$domain" >"$tmp/xray.json"
    xray run -test -c "$tmp/xray.json" >"$tmp/test.log"
    # Freedom по умолчанию блокирует TEST-NET. Только для изолированной копии разрешаем тестовый HTTPS.
    jq '.outbounds[0].settings.finalRules = [{action:"allow", network:"tcp", ip:["192.0.2.10/32"], port:8443}]' \
        "$tmp/xray.json" >"$tmp/isolated.json"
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
            sed "s|/etc/letsencrypt/live/$domain/|$tmp/|g; s|listen 443 ssl|listen $origin ssl|"
        if [[ $origin != 443 ]]; then render_edge "$tr"; fi
        echo '}'
    } >"$tmp/nginx.conf"
    nginx -t -q -e stderr -p "$tmp" -c "$tmp/nginx.conf"
    xray run -c "$tmp/isolated.json" >"$tmp/xray.log" 2>&1 &
    workers+=("$!")
    nginx -e stderr -p "$tmp" -c "$tmp/nginx.conf" &
    workers+=("$!")
    wait_port t 10000 5 && wait_port t 443 5 || exit 1
    check_vless_local "$domain" "$secret" redirect "$tr"
    render_clash 1 0 >"$tmp/clash.yaml"
    python3 client/vless_lab.py "$tmp/clash.yaml" --ip 192.0.2.9 --out "$tmp/$tr"
    for config in "$tmp/$tr"/*.yaml; do
        # Эмулировать локальный ответ DNS только в тестовом экземпляре Mihomo.
        jq '.hosts = {"vpn.example.com": "192.0.2.9"}' "$config" >"$tmp/test.yaml"
        mihomo -t -d "$tmp" -f "$tmp/test.yaml" >"$tmp/test.log"
        mihomo -d "$tmp" -f "$tmp/test.yaml" >"$tmp/core.log" 2>&1 &
        core=$!
        workers+=("$core")
        wait_port t 17893 5 || { cat "$tmp/core.log"; exit 1; }
        for file in small large small; do
            curl -q --proxy socks5h://127.0.0.1:17893 --noproxy unused.invalid -fsS -m 15 \
                "https://192.0.2.10:8443/$file" | cmp "$tmp/$file" - ||
                { cat "$tmp/core.log" "$tmp/xray.log"; exit 1; }
        done
        echo "ok ${config##*/}"
        kill "$core"
        wait "$core" || true
        unset 'workers[-1]'
    done
    python3 -B client/measure.py "$tmp/$tr" --only "$tr-ip-default" --small https://192.0.2.10:8443/small \
        --large https://192.0.2.10:8443/large --large-bytes 1048576 --rate 131072
    cleanup
done
