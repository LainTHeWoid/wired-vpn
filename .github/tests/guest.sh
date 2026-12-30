#!/usr/bin/env bash
# Реальные команды и откат с временными файлами. Без root, сети и системных служб.
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
mkdir -p "$tmp/etc/client"
sed -e "s|^readonly ETC=.*|readonly ETC=$tmp/etc|" \
    -e "s|^readonly BACKUPS=.*|readonly BACKUPS=$tmp/backups|" \
    -e "s|^readonly LOG=.*|readonly LOG=$tmp/log|" \
    -e "s|^readonly SUB_ROOT=.*|readonly SUB_ROOT=$tmp/sub|" \
    -e "s|^readonly NGX=.*|readonly NGX=$tmp/etc/nginx.conf|" server.sh >"$tmp/server.sh"

# Отдельный процесс для каждой операции нужен для проверки отката по BASHPID.
cat >"$tmp/action.sh" <<'SH'
source "$1/server.sh"
[[ $ETC == "$1/etc" && $CLIENT == "$1/etc/client" && $BACKUPS == "$1/backups" &&
   $NGX == "$1/etc/nginx.conf" && $SUB_ROOT == "$1/sub" && $LOG == "$1/log" ]] || exit 2
trap 'on_err $? $LINENO' ERR
YES=1
for f in preflight nginx persist_self check_sub_public resync_nginx resync_xray; do eval "$f() { :; }"; done
nginx_group() { echo test; }
install() {
    local args=()
    while (($#)); do case $1 in -o|-g) shift 2 ;; *) args+=("$1"); shift ;; esac; done
    command install "${args[@]}"
}
setup_xray() { tx_save "$XRAY_JSON"; render_xray "$@" >"$XRAY_JSON"; }
apply_nginx() { tx_save "$NGX"; cat >"$NGX"; }
check_vless_local() { [[ ${FAIL_CHECK:-} != 1 ]]; }
sub_get() {
    if [[ -f $SUB_ROOT/$2/$1 ]]; then cat "$SUB_ROOT/$2/$1"; else echo 404; fi
}
state_load
case $2 in
    menu-*)
        pause() { :; }
        bash() { echo "selected $2 $3"; }
        exec 3<<<"${2#menu-}"
        client_menu ;;
    cancel)
        YES=0
        exec 3<<<"n"
        cmd_guest remove ;;
    init)
        ST[VLESS]=1 ST[TRANSPORT]=ws ST[WS_PROFILE]=simple ST[DOMAIN]=vpn.example.com
        ST[WS_PATH]=$(tr_new ws) ST[XRAY_PORT]=10000 ST[VLESS_UUID]=$(</proc/sys/kernel/random/uuid)
        ST[VLESS_EXIT]=ip2 ST[EXIT_LOCAL]=192.0.2.20 ST[DUAL_IP]=1
        ST[MIERU]=1 ST[SERVER_PUBLIC]=192.0.2.10 ST[MIERU_PORT]=30443 ST[MIERU_USER]=test ST[MIERU_PASS]=test-secret
        state_save
        write_client_files ;;
    subscription) O_ROTATE=1; cmd_subscription ;;
    owner) cmd_show ;;
    *) cmd_guest "$2" ;;
esac
SH
action() { bash "$tmp/action.sh" "$tmp" "$1" >"$tmp/out" 2>&1; }
val() { sed -n "s/^$1=//p" "$tmp/etc/state.env"; }
etc=$tmp/etc
client=$etc/client
action init
owner=$(val VLESS_UUID)
cp "$client/clash.yaml" "$tmp/original"
action menu-2
grep -qF "selected guest add" "$tmp/out"
action add
key=$(val GUEST_UUID)
token=$(val GUEST_TOKEN)
[[ -n $key && $key != "$owner" && -n $token && -z $(val SUB_TOKEN) ]]
! grep -qE "$key|$token" "$tmp/out" || exit 1
for pair in 2:show 3:rotate 4:remove; do
    action "menu-${pair%:*}"
    grep -qF "selected guest ${pair#*:}" "$tmp/out"
    ! grep -qE "$owner|$key|$token" "$tmp/out" || exit 1
done
action cancel
[[ $(val GUEST_UUID) == "$key" && $(val GUEST_TOKEN) == "$token" ]]
grep -qF "$owner" "$etc/xray.json"
grep -qF "$key" "$etc/xray.json"
grep -qF '"sendThrough": "192.0.2.20"' "$etc/xray.json"
grep -qF "location = /sub/$token/clash.yaml" "$etc/nginx.conf"
cmp "$tmp/original" "$client/clash.yaml"
cmp "$client/guest-clash.yaml" "$tmp/sub/$token/clash.yaml"
cmp "$client/guest-vless.txt" "$tmp/sub/$token/vless.txt"
for f in "$tmp/sub/$token/"*; do
    grep -qF "$key" "$f"
    ! grep -qiE "$owner|mieru|192\.0\.2\.10|test-secret|chrome" "$f" || exit 1
done
action add
[[ $(val GUEST_UUID) == "$key" && $(val GUEST_TOKEN) == "$token" ]]
action subscription
main=$(val SUB_TOKEN)
[[ -n $main && $main != "$token" ]]
action show
grep -qF "/sub/$token/clash.yaml" "$tmp/out"
grep -qF "$key" "$tmp/out"
! grep -qE "$owner|$main|test-secret" "$tmp/out" || exit 1
action owner
! grep -qE "$key|$token" "$tmp/out" || exit 1
action subscription
[[ ! -e $tmp/sub/$main && $(val GUEST_TOKEN) == "$token" ]]
main=$(val SUB_TOKEN)
cmp "$client/guest-clash.yaml" "$tmp/sub/$token/clash.yaml"
cp -a "$etc" "$tmp/before"
cp -a "$tmp/sub" "$tmp/links"
if FAIL_CHECK=1 action rotate; then exit 1; fi
grep -qF 'Откат выполнен' "$tmp/out"
diff -qr "$tmp/before" "$etc"
diff -qr "$tmp/links" "$tmp/sub"
action rotate
[[ $(val GUEST_UUID) != "$key" && $(val GUEST_TOKEN) != "$token" && ! -e $tmp/sub/$token ]]
! grep -qE "$key|$token" "$etc/xray.json" "$etc/nginx.conf" || exit 1
key=$(val GUEST_UUID)
token=$(val GUEST_TOKEN)
[[ -n $key && -n $token && -f $tmp/sub/$token/clash.yaml ]]
action remove
[[ ! -e $tmp/sub/$token && ! -e $client/guest-vless.txt && ! -e $client/guest-clash.yaml ]]
[[ -z $(val GUEST_UUID) && -z $(val GUEST_TOKEN) ]]
! grep -qE "$key|$token" "$etc/xray.json" "$etc/nginx.conf" "$tmp/log" || exit 1
grep -qF "$owner" "$etc/xray.json"
[[ $(val VLESS_UUID) == "$owner" && $(val SUB_TOKEN) == "$main" ]]
cmp "$tmp/original" "$tmp/sub/$main/clash.yaml"
action remove
if action show; then exit 1; fi
