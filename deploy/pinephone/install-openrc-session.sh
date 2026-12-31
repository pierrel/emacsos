#!/bin/sh
# Stage and install the reviewed v25.06/OpenRC PinePhone session.

set -eu
PATH=/usr/bin:/usr/sbin:/bin:/sbin
umask 077
export PATH

phone_host=${PINEPHONE_HOST:?set PINEPHONE_HOST to the SSH profile}
repo_dir=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
deploy_dir=$repo_dir/deploy/pinephone
stage=/home/user/.cache/emacsos-openrc-stage
bootstrap=/home/user/.cache/emacsos-openrc-bootstrap
bootstrap_local=
token_file=${ASSIST_WEB_TOKEN_FILE:-$HOME/.config/assist/phone-api-token}
ca_file=${ASSIST_WEB_CA_FILE:-$HOME/.local/share/mkcert/rootCA.pem}
assist_web_server_ip=${ASSIST_WEB_SERVER_IP:?set ASSIST_WEB_SERVER_IP to the certificate-covered Assist address}

[ -f "$token_file" ] && [ ! -L "$token_file" ] &&
    LC_ALL=C awk 'NR == 1 && length($0) >= 1 && length($0) <= 512 && $0 !~ /[^A-Za-z0-9._~-]/ { ok = 1 } END { exit !(NR == 1 && ok) }' \
        "$token_file" || {
    printf '%s\n' 'Assist Web token file must contain one safe token' >&2
    exit 1
}
[ -f "$ca_file" ] && [ ! -L "$ca_file" ] &&
    [ "$(stat -c '%s' "$ca_file")" -le 65536 ] &&
    openssl x509 -in "$ca_file" -noout >/dev/null 2>&1 &&
    openssl x509 -in "$ca_file" -outform PEM 2>/dev/null | cmp -s - "$ca_file" || {
    printf '%s\n' 'ASSIST_WEB_CA_FILE must be one bounded X.509 certificate' >&2
    exit 1
}
case $assist_web_server_ip in
    ''|*[!0-9.]*) printf '%s\n' 'ASSIST_WEB_SERVER_IP must be an IPv4 address' >&2; exit 1 ;;
esac

keyboard_build=$(mktemp -d)
cleanup() {
    [ -z "$bootstrap_local" ] || rm -f -- "$bootstrap_local"
    rm -rf -- "$keyboard_build"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

set -- -o User=user -o BatchMode=yes -o PreferredAuthentications=publickey \
    -o PubkeyAuthentication=yes -o PasswordAuthentication=no \
    -o KbdInteractiveAuthentication=no -o GSSAPIAuthentication=no \
    -o HostbasedAuthentication=no -o ConnectTimeout=10 \
    -o ServerAliveInterval=5 -o ServerAliveCountMax=3

"$repo_dir/tests/test-pinephone-openrc-deploy.sh"
WVKBD_REPO_DIR=${WVKBD_REPO_DIR:-$repo_dir/../wvkbd} \
    WVKBD_BUILD_DIR=$keyboard_build "$deploy_dir/build-wvkbd-emacsos.sh"
[ -f "$keyboard_build/wvkbd-emacsos" ] &&
    [ ! -L "$keyboard_build/wvkbd-emacsos" ] &&
    [ -f "$keyboard_build/wordninja.txt" ] &&
    [ ! -L "$keyboard_build/wordninja.txt" ] || {
    printf '%s\n' 'wvkbd build did not produce the reviewed payload' >&2
    exit 1
}
keyboard_hash=$(sha256sum "$keyboard_build/wvkbd-emacsos")
keyboard_hash=${keyboard_hash%% *}
keyboard_notice_hash=$(sha256sum "$keyboard_build/wordninja.txt")
keyboard_notice_hash=${keyboard_notice_hash%% *}

# Pin the F-Droid build on the host before touching the phone.
cp "$deploy_dir"/waydroid-aurora.* "$keyboard_build/"
curl -q --fail --silent --show-error --location --proto '=https' \
    --max-time 90 --max-filesize 9360088 \
    -o "$keyboard_build/com.aurora.store_76.apk" \
    https://f-droid.org/repo/com.aurora.store_76.apk
(cd "$keyboard_build" && sha256sum -c waydroid-aurora.sha256)

ssh -T "$@" "$phone_host" \
    "rm -rf -- '$stage' '$bootstrap' && install -d -m 0700 '$stage' '$bootstrap'"
scp -q "$@" \
    "$deploy_dir/openrc-runtime" \
    "$deploy_dir/openrc-manifest.sha256" \
    "$deploy_dir/inter.ttf" \
    "$deploy_dir/inter-OFL.txt" \
    "$deploy_dir/jetbrains-mono.ttf" \
    "$deploy_dir/jetbrains-mono-OFL.txt" \
    "$deploy_dir/phone-fonts.conf" \
    "$deploy_dir/openrc-init.el" \
    "$deploy_dir/dtach-shell.el" \
    "$deploy_dir/dtach-shell-init.el" \
    "$deploy_dir/openrc-sway.config" \
    "$deploy_dir/openrc-wireplumber.conf" \
    "$deploy_dir/openrc-session" \
    "$deploy_dir/openrc-session-power" \
    "$deploy_dir/openrc-power-monitor" \
    "$deploy_dir/openrc-process-group" \
    "$deploy_dir/emacsos-wvkbd-launch" \
    "$deploy_dir/swipe-learning-collector.py" \
    "$deploy_dir/openrc-suspend-root" \
    "$deploy_dir/wvkbd-transaction-root" \
    "$deploy_dir/openrc-call-root" \
    "$deploy_dir/openrc-sms-root" \
    "$repo_dir/server/emacsos_server/sms_forward.py" \
    "$deploy_dir/openrc-network-root" \
    "$deploy_dir/openrc-wifi-connect-root" \
    "$deploy_dir/openrc-device-root" \
    "$deploy_dir/openrc-doas.conf" \
    "$deploy_dir/openrc-chat-url" \
    "$deploy_dir/openrc-assist-web-url" \
    "$deploy_dir/openrc-emacs-server.nft" \
    "$deploy_dir/emacsos-ui.initd" \
    "$deploy_dir/openrc-boot-mode" \
    "$deploy_dir/waydroid-container.service" \
    "$deploy_dir/waydroid-container.conf" \
    "$keyboard_build/waydroid-aurora.sha256" \
    "$keyboard_build/waydroid-aurora.rc" \
    "$keyboard_build/waydroid-aurora.sh" \
    "$keyboard_build/com.aurora.store_76.apk" \
    "$deploy_dir/waydroid-container-wrapper" \
    "$phone_host:$stage/"
scp -q "$@" \
    "$repo_dir/os.el" \
    "$repo_dir/emacsos-typography.el" \
    "$repo_dir/chat.el" \
    "$repo_dir/assist-web.el" \
    "$repo_dir/assist-web-git.el" \
    "$repo_dir/assist-web-git-helper.py" "$repo_dir/phone-contacts.py" \
    "$repo_dir/emacsos-assist.el" \
    "$repo_dir/network.el" \
    "$repo_dir/phone-call.el" \
    "$repo_dir/phone-sms.el" \
    "$repo_dir/phone-sms-chat.el" "$repo_dir/phone-notifications.el" "$repo_dir/phone-assist-notifications.el" \
    "$repo_dir/swipe-learning.el" \
    "$repo_dir/EMACSOS-COMMANDS.org" \
    "$phone_host:$stage/"
scp -q "$@" "$token_file" "$phone_host:$stage/assist-web-token"
scp -q "$@" "$ca_file" "$phone_host:$stage/assist-web-ca.pem"
scp -q "$@" "$keyboard_build/wvkbd-emacsos" "$phone_host:$stage/wvkbd-emacsos"
scp -q "$@" "$keyboard_build/wordninja.txt" "$phone_host:$stage/wvkbd-notice"
scp -q "$@" "$deploy_dir/openrc-install-root" "$phone_host:$bootstrap/"
ssh -T "$@" "$phone_host" \
    "chmod 0600 '$bootstrap/openrc-install-root' && chmod 0600 '$stage'/*"

admin_hash=$(sha256sum "$deploy_dir/openrc-install-root")
admin_hash=${admin_hash%% *}
bootstrap_local=$(mktemp)
sed "s/@@ADMIN_SHA256@@/$admin_hash/" "$deploy_dir/openrc-bootstrap-root" \
    >"$bootstrap_local"
if grep -F '@@ADMIN_SHA256@@' "$bootstrap_local" >/dev/null; then
    printf '%s\n' 'bootstrap helper hash substitution failed' >&2
    exit 1
fi
ssh -T "$@" "$phone_host" \
    "deploy_client_ip=\${SSH_CONNECTION%% *}; exec sudo -n /usr/bin/env SUDO_USER=user DEPLOY_CLIENT_IP=\"\$deploy_client_ip\" ASSIST_WEB_SERVER_IP='$assist_web_server_ip' EMACSOS_WVKBD_SHA256='$keyboard_hash' EMACSOS_WVKBD_NOTICE_SHA256='$keyboard_notice_hash' /bin/sh" \
    <"$bootstrap_local"
rm -f -- "$bootstrap_local"
bootstrap_local=

if ! ssh -T "$@" "$phone_host" "rm -rf -- '$stage' '$bootstrap'"; then
    printf '%s\n' 'warning: install passed but remote staging cleanup failed' >&2
fi
printf '%s\n' 'Install passed. Reboot the phone to enter the minimal UI.'
