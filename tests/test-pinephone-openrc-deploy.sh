#!/bin/sh

set -eu

repo_dir=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
deploy_dir=$repo_dir/deploy/pinephone

default_phone_host=$(env -u PINEPHONE_HOST make -s -f "$repo_dir/Makefile" -pn \
    2>/dev/null | awk -F ' = ' '$1 == "PINEPHONE_HOST" { print $2; exit }')
[ "$default_phone_host" = phone ]

local_deploy=$(make -s -n -f "$repo_dir/Makefile" local-deploy)
printf '%s\n' "$local_deploy" | grep -F 'deploy/pinephone/update-openrc-session.sh' >/dev/null
if printf '%s\n' "$local_deploy" | grep -E 'emacsclient|^[[:space:]]*scp ' >/dev/null; then
    printf '%s\n' 'local-deploy must use the OpenRC updater, not hot-reload Emacs' >&2
    exit 1
fi

dry_run=$(
    export PINEPHONE_HOST=phone-wg-test
    env -u PINEPHONE_HOST make -s -n -f "$repo_dir/Makefile" phone-install \
        ASSIST_WEB_API_URL=https://203.0.113.8:5050/api/v1/phone \
        ASSIST_WEB_TOKEN_FILE=/tmp/token ASSIST_WEB_CA_FILE=/tmp/ca 2>&1
)
case $dry_run in
    *'overriding recipe for target'*)
        printf '%s\n' 'phone deployment Makefile has a malformed recipe' >&2
        exit 1
        ;;
esac
printf '%s\n' "$dry_run" | grep -F \
    'scp EMACSOS-COMMANDS.org phone:~/EMACSOS-COMMANDS.org' >/dev/null

for script in openrc-session openrc-session-power openrc-suspend-root \
    openrc-process-group openrc-call-root openrc-network-root openrc-device-root \
    openrc-boot-mode openrc-install-root openrc-update-root openrc-bootstrap-root \
    wvkbd-transaction-root install-openrc-session.sh update-openrc-session.sh \
    emacsos-ui.initd waydroid-container-wrapper; do
    sh -n "$deploy_dir/$script"
done
for script in openrc-sms-root openrc-wifi-connect-root openrc-power-monitor; do
    python3 -I -c 'compile(open(__import__("sys").argv[1], encoding="utf-8").read(), __import__("sys").argv[1], "exec")' \
        "$deploy_dir/$script"
done
for script in emacsos-wvkbd-launch swipe-learning-collector.py openrc-usage; do
    python3 -I -c 'compile(open(__import__("sys").argv[1], encoding="utf-8").read(), __import__("sys").argv[1], "exec")' \
        "$deploy_dir/$script"
done

manifest_stage=$(mktemp -d)
trap 'rm -rf -- "$manifest_stage"' EXIT HUP INT TERM
for name in openrc-runtime inter.ttf inter-OFL.txt jetbrains-mono.ttf jetbrains-mono-OFL.txt phone-fonts.conf openrc-init.el dtach-shell.el dtach-shell-init.el openrc-sway.config openrc-wireplumber.conf openrc-session \
    openrc-session-power openrc-power-monitor openrc-usage openrc-process-group emacsos-wvkbd-launch \
    swipe-learning-collector.py openrc-suspend-root wvkbd-transaction-root \
    openrc-call-root openrc-sms-root openrc-network-root openrc-wifi-connect-root \
    openrc-device-root openrc-doas.conf openrc-chat-url openrc-assist-web-url \
    openrc-emacs-server.nft \
    emacsos-ui.initd openrc-boot-mode waydroid-container.service \
    waydroid-container.conf waydroid-container-wrapper; do
    cp -- "$deploy_dir/$name" "$manifest_stage/$name"
done
for name in os.el emacsos-typography.el chat.el assist-web.el assist-web-git.el assist-web-git-helper.py phone-contacts.py emacsos-assist.el network.el phone-call.el phone-sms.el phone-sms-chat.el phone-notifications.el phone-assist-notifications.el swipe-learning.el phone-usage.el \
    EMACSOS-COMMANDS.org; do
    cp -- "$repo_dir/$name" "$manifest_stage/$name"
done
cp -- "$repo_dir/server/emacsos_server/sms_forward.py" "$manifest_stage/"
cp -- "$deploy_dir/openrc-manifest.sha256" "$manifest_stage/"
(cd "$manifest_stage" && sha256sum -c openrc-manifest.sha256)
manifest_hash=$(sha256sum "$deploy_dir/openrc-manifest.sha256")
manifest_hash=${manifest_hash%% *}
grep -F "manifest_hash=$manifest_hash" "$deploy_dir/openrc-install-root" >/dev/null
grep -F "manifest_hash=$manifest_hash" "$deploy_dir/openrc-update-root" >/dev/null
python3 -I - "$deploy_dir" <<'PY'
from pathlib import Path
import sys
root = Path(sys.argv[1])
expected = {line.split()[1] for line in (root / 'openrc-manifest.sha256').read_text().splitlines()}
for name in ('openrc-install-root', 'openrc-update-root'):
    source = (root / name).read_text().split('snapshot=$(mktemp -d /var/tmp/emacsos-openrc-', 1)[1]
    header = source.split('for name in ', 1)[1].split('; do', 1)[0]
    copied = set(header.replace('\\\n', ' ').split())
    missing = expected - copied
    if missing:
        raise SystemExit(f'{name}: snapshot excludes manifested payloads: {sorted(missing)}')
PY
grep -F 'wvkbd_lock=/run/wvkbd-emacsos-install.lock' "$deploy_dir/openrc-update-root" >/dev/null
grep -F 'flock -n -x 7 || fail '\''keyboard install lock is busy'\''' \
    "$deploy_dir/openrc-update-root" >/dev/null
grep -F 'flock -n -x 6 || fail '\''legacy keyboard install lock is busy'\''' \
    "$deploy_dir/openrc-update-root" >/dev/null
grep -F 'rc-service emacsos-ui start 6>&- 7>&- 8>&- 9>&-' \
    "$deploy_dir/openrc-update-root" >/dev/null
legacy_lock_line=$(grep -nF 'exec 6>"$wvkbd_legacy_lock"' \
    "$deploy_dir/openrc-update-root" | cut -d: -f1)
new_lock_line=$(grep -nF 'exec 7>"$wvkbd_lock"' \
    "$deploy_dir/openrc-update-root" | cut -d: -f1)
[ "$legacy_lock_line" -lt "$new_lock_line" ]
grep -F 'validate-upgrade' "$deploy_dir/openrc-update-root" >/dev/null
grep -F 'snapshot_keyboard_stage "$stage/wvkbd-emacsos"' \
    "$deploy_dir/openrc-update-root" >/dev/null
grep -F 'os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW' \
    "$deploy_dir/openrc-update-root" >/dev/null
grep -F 'stat.S_IMODE(info.st_mode) != 0o600' \
    "$deploy_dir/openrc-update-root" >/dev/null
grep -F 'info.st_nlink != 1' "$deploy_dir/openrc-update-root" >/dev/null
grep -F '[ "$count" -eq 57 ]' "$deploy_dir/openrc-update-root" >/dev/null
grep -F 'legacy-emacos-assist.el:/usr/local/share/emacsos-openrc/emacos-assist.el' \
    "$deploy_dir/openrc-update-root" >/dev/null
grep -F 'restore_file legacy-emacos-assist.el' \
    "$deploy_dir/openrc-update-root" >/dev/null
grep -F 'rm -f -- "$legacy_assist"' "$deploy_dir/openrc-update-root" >/dev/null
grep -F 'install -o root -g root -m 0755 "$snapshot/wvkbd-emacsos" "$current_wvkbd"' \
    "$deploy_dir/openrc-update-root" >/dev/null
keyboard_install_line=$(grep -nF \
    'install -o root -g root -m 0755 "$snapshot/wvkbd-emacsos" "$current_wvkbd"' \
    "$deploy_dir/openrc-update-root" | cut -d: -f1)
session_install_line=$(grep -nF \
    'install_runtime "$snapshot"' \
    "$deploy_dir/openrc-update-root" | tail -1 | cut -d: -f1)
[ "$keyboard_install_line" -lt "$session_install_line" ]
grep -F 'WVKBD_REPO_DIR=${WVKBD_REPO_DIR:-$repo_dir/../wvkbd}' \
    "$deploy_dir/install-openrc-session.sh" "$deploy_dir/update-openrc-session.sh" >/dev/null
grep -F 'WVKBD_BUILD_DIR=$keyboard_build "$deploy_dir/build-wvkbd-emacsos.sh"' \
    "$deploy_dir/install-openrc-session.sh" "$deploy_dir/update-openrc-session.sh" >/dev/null
grep -F '"$keyboard_build/wvkbd-emacsos" "$phone_host:$stage/wvkbd-emacsos"' \
    "$deploy_dir/install-openrc-session.sh" "$deploy_dir/update-openrc-session.sh" >/dev/null
grep -F "EMACSOS_WVKBD_SHA256='\$keyboard_hash'" \
    "$deploy_dir/install-openrc-session.sh" "$deploy_dir/update-openrc-session.sh" >/dev/null
grep -F 'valid_sha256 "$wvkbd_sha256"' \
    "$deploy_dir/openrc-install-root" "$deploy_dir/openrc-update-root" >/dev/null
grep -F '"$wvkbd_sha256  $snapshot/wvkbd-emacsos"' \
    "$deploy_dir/openrc-install-root" "$deploy_dir/openrc-update-root" >/dev/null
grep -F 'env -u EMACSOS_WVKBD_CANDIDATE_SHA256 rc-service' \
    "$deploy_dir/openrc-update-root" >/dev/null
simulate_line=$(grep -nF 'timeout -s TERM -k 5 30 apk add --simulate "$@"' \
    "$deploy_dir/openrc-update-root" | cut -d: -f1)
install_line=$(grep -nF 'timeout -s TERM -k 5 30 apk add "$@" >/dev/null' \
    "$deploy_dir/openrc-update-root" | cut -d: -f1)
dbus_check_line=$(grep -nF "/usr/bin/python3 -I -c 'import dbus, sqlite3, requests, yaml'" \
    "$deploy_dir/openrc-update-root" | cut -d: -f1)
preflight_line=$(grep -nF 'preflight_backup_sources' "$deploy_dir/openrc-update-root" | tail -1 | cut -d: -f1)
snapshot_line=$(grep -nF 'snapshot=$(mktemp -d /var/tmp/emacsos-openrc-update.' \
    "$deploy_dir/openrc-update-root" | cut -d: -f1)
keyboard_snapshot_line=$(grep -nF 'snapshot_keyboard_stage "$stage/wvkbd-emacsos"' \
    "$deploy_dir/openrc-update-root" | cut -d: -f1)
helper_backup_line=$(grep -nF \
    '"$backup/wvkbd-transaction-root"' "$deploy_dir/openrc-update-root" | head -1 | cut -d: -f1)
bootstrap_line=$(grep -nF 'bootstrap_compat_helper || fail' "$deploy_dir/openrc-update-root" | cut -d: -f1)
stop_line=$(grep -nF 'stop_ui || fail' "$deploy_dir/openrc-update-root" | cut -d: -f1)
mutating_line=$(grep -nF 'mutating=1' "$deploy_dir/openrc-update-root" | tail -1 | cut -d: -f1)
[ "$preflight_line" -lt "$snapshot_line" ] && [ "$snapshot_line" -lt "$simulate_line" ] &&
    [ "$simulate_line" -lt "$install_line" ] && [ "$install_line" -lt "$dbus_check_line" ] &&
    [ "$dbus_check_line" -lt "$bootstrap_line" ] &&
    [ "$bootstrap_line" -lt "$stop_line" ] && [ "$bootstrap_line" -lt "$mutating_line" ] &&
    [ "$stop_line" -lt "$mutating_line" ]
[ "$preflight_line" -lt "$keyboard_snapshot_line" ] &&
    [ "$keyboard_snapshot_line" -lt "$bootstrap_line" ]
[ "$helper_backup_line" -lt "$bootstrap_line" ]
grep -F 'bootstrap_helper_replaced=1' "$deploy_dir/openrc-update-root" >/dev/null
expected='EMACSOS-COMMANDS.org
assist-web-git-helper.py
assist-web-git.el
assist-web.el
chat.el
dtach-shell-init.el
dtach-shell.el
emacsos-assist.el
emacsos-typography.el
emacsos-ui.initd
emacsos-wvkbd-launch
inter-OFL.txt
inter.ttf
jetbrains-mono-OFL.txt
jetbrains-mono.ttf
network.el
openrc-assist-web-url
openrc-boot-mode
openrc-call-root
openrc-chat-url
openrc-device-root
openrc-doas.conf
openrc-emacs-server.nft
openrc-init.el
openrc-network-root
openrc-power-monitor
openrc-process-group
openrc-runtime
openrc-session
openrc-session-power
openrc-sms-root
openrc-suspend-root
openrc-sway.config
openrc-usage
openrc-wifi-connect-root
openrc-wireplumber.conf
os.el
phone-assist-notifications.el
phone-call.el
phone-contacts.py
phone-fonts.conf
phone-notifications.el
phone-sms-chat.el
phone-sms.el
phone-usage.el
sms_forward.py
swipe-learning-collector.py
swipe-learning.el
waydroid-container-wrapper
waydroid-container.conf
waydroid-container.service
wvkbd-transaction-root'
actual=$(cut -d' ' -f3 "$deploy_dir/openrc-manifest.sha256" | sort)
[ "$actual" = "$expected" ]

grep -F 'supervisor=supervise-daemon' "$deploy_dir/emacsos-ui.initd" >/dev/null
grep -F 'command_user=emacsos-lab' "$deploy_dir/emacsos-ui.initd" >/dev/null
grep -F 'XDG_RUNTIME_DIR=/run/emacsos-ui' "$deploy_dir/emacsos-ui.initd" >/dev/null
grep -F 'WLR_BACKENDS=drm,libinput' "$deploy_dir/emacsos-ui.initd" >/dev/null
grep -F 'NO_AT_BRIDGE=1' "$deploy_dir/emacsos-ui.initd" >/dev/null
grep -F 'need localmount seatd cgroups' "$deploy_dir/emacsos-ui.initd" >/dev/null
grep -F '/usr/local/sbin/emacsos-wvkbd-transaction prepare-start' \
    "$deploy_dir/emacsos-ui.initd" >/dev/null
grep -F '/usr/local/sbin/emacsos-wvkbd-transaction verify-start' \
    "$deploy_dir/emacsos-ui.initd" >/dev/null
grep -F 'cgroup=/sys/fs/cgroup/openrc.emacsos-ui' \
    "$deploy_dir/emacsos-ui.initd" >/dev/null
grep -F 'grep -Fx "$$" "$cgroup/cgroup.procs"' \
    "$deploy_dir/emacsos-ui.initd" >/dev/null
grep -F 'input_file=/dev/null' "$deploy_dir/emacsos-ui.initd" >/dev/null
grep -F 'respawn_delay=2' "$deploy_dir/emacsos-ui.initd" >/dev/null
grep -F 'respawn_max=3' "$deploy_dir/emacsos-ui.initd" >/dev/null
grep -F 'respawn_period=60' "$deploy_dir/emacsos-ui.initd" >/dev/null
grep -F 'retry="TERM/20/KILL/5"' "$deploy_dir/emacsos-ui.initd" >/dev/null
grep -F 'group=/sys/fs/cgroup/openrc.emacsos-ui' "$deploy_dir/emacsos-ui.initd" >/dev/null
grep -F 'printf '\''%s\n'\'' "$$" >"$parent/cgroup.procs"' \
    "$deploy_dir/emacsos-ui.initd" >/dev/null
grep -F 'printf '\''%s\n'\'' 1 >"$group/cgroup.kill"' \
    "$deploy_dir/emacsos-ui.initd" >/dev/null
grep -F 'populated 0' "$deploy_dir/emacsos-ui.initd" >/dev/null
move_line=$(grep -nF 'printf '\''%s\n'\'' "$$" >"$parent/cgroup.procs"' \
    "$deploy_dir/emacsos-ui.initd")
move_line=${move_line%%:*}
kill_line=$(grep -nF 'printf '\''%s\n'\'' 1 >"$group/cgroup.kill"' \
    "$deploy_dir/emacsos-ui.initd")
kill_line=${kill_line%%:*}
[ "$move_line" -lt "$kill_line" ]
grep -F '/run/emacsos-openrc-proof' "$deploy_dir/emacsos-ui.initd" >/dev/null
grep -F 'printf '\''%s\n'\'' audio emacsos-lab seat video' "$deploy_dir/emacsos-ui.initd" >/dev/null
if grep -F '/usr/bin/dbus-run-session' "$deploy_dir/emacsos-ui.initd" >/dev/null; then
    printf '%s\n' 'OpenRC service unexpectedly wraps the session D-Bus' >&2
    exit 1
fi

grep -F '[ "$runtime" = /run/emacsos-ui ]' "$deploy_dir/openrc-session" >/dev/null
grep -F '[ -S /run/seatd.sock ]' "$deploy_dir/openrc-session" >/dev/null
grep -F "fail 'multiple Wayland sockets appeared'" "$deploy_dir/openrc-session" >/dev/null
grep -F "fail 'multiple Sway sockets appeared'" "$deploy_dir/openrc-session" >/dev/null
grep -F 'probe_sway get_inputs' "$deploy_dir/openrc-session" >/dev/null
grep -F 'timeout -s TERM -k 1 3 swaymsg' "$deploy_dir/openrc-session" >/dev/null
grep -F 'timeout -s TERM -k 1 3 emacsclient' "$deploy_dir/openrc-session" >/dev/null
grep -F -- '--server-file=/var/lib/emacsos-lab/.emacs.d/server/emacsos-openrc' \
    "$deploy_dir/openrc-session" >/dev/null
grep -F 'rm -f -- "$runtime/failure"' \
    "$deploy_dir/openrc-session" >/dev/null
grep -F 'grep -Fx t "$probe_file"' "$deploy_dir/openrc-session" >/dev/null
grep -F 'Goodix Capacitive TouchScreen' "$deploy_dir/openrc-session" >/dev/null
grep -F '/usr/local/libexec/emacsos-wvkbd-launch &' \
    "$deploy_dir/openrc-session" >/dev/null
if grep -F '/usr/bin/wvkbd-mobintl' "$deploy_dir/openrc-session" >/dev/null; then
    printf '%s\n' 'OpenRC session still launches the stock keyboard' >&2
    exit 1
fi
grep -F 'export EMACSOS_WVKBD_PID=$keyboard_pid' "$deploy_dir/openrc-session" >/dev/null
keyboard_line=$(grep -nF '/usr/local/libexec/emacsos-wvkbd-launch &' \
    "$deploy_dir/openrc-session")
keyboard_line=${keyboard_line%%:*}
emacs_line=$(grep -nF 'FONTCONFIG_FILE="$root/phone-fonts.conf" /usr/bin/emacs -Q --load "$root/init.el" &' \
    "$deploy_dir/openrc-session")
emacs_line=${emacs_line%%:*}
[ "$keyboard_line" -lt "$emacs_line" ]
grep -F 'emacsos-call-control-gap-lines 1' "$deploy_dir/openrc-init.el" >/dev/null
grep -F "'SIGUSR1" "$deploy_dir/openrc-init.el" >/dev/null
grep -F "'SIGUSR2" "$deploy_dir/openrc-init.el" >/dev/null
grep -F 'emacsos-pinephone-controls-mode-line-map' "$deploy_dir/openrc-init.el" >/dev/null
grep -F 'timeout -s TERM -k 1 3 /usr/bin/wtype -k F24' \
    "$deploy_dir/openrc-session-power" >/dev/null
grep -F 'bindsym F24 nop' "$deploy_dir/openrc-sway.config" >/dev/null
grep -F '/usr/bin/pipewire-pulse &' "$deploy_dir/openrc-session" >/dev/null
grep -F '/usr/bin/alsaucm -c PinePhone set _fboot ""' \
    "$deploy_dir/openrc-session" >/dev/null
grep -F '/usr/bin/alsaucm -c PinePhone set _boot ""' \
    "$deploy_dir/openrc-session" >/dev/null
ucm_line=$(grep -nF '/usr/bin/alsaucm -c PinePhone set _boot ""' \
    "$deploy_dir/openrc-session")
ucm_line=${ucm_line%%:*}
pipewire_line=$(grep -nF '/usr/bin/pipewire &' "$deploy_dir/openrc-session")
pipewire_line=${pipewire_line%%:*}
[ "$ucm_line" -lt "$pipewire_line" ]
grep -F -- '--dest=org.freedesktop.DBus /org/freedesktop/DBus' \
    "$deploy_dir/openrc-session" >/dev/null
grep -F 'org.freedesktop.DBus.NameHasOwner string:id.waydro.Container' \
    "$deploy_dir/openrc-session" >/dev/null
grep -F 'waydroid session stop' "$deploy_dir/openrc-session" >/dev/null
grep -F 'killall -q at-spi-bus-launcher at-spi2-registryd' \
    "$deploy_dir/openrc-session" >/dev/null
grep -F '/usr/bin/dbus-daemon --session --nofork --nopidfile --print-address=3' \
    "$deploy_dir/openrc-session" >/dev/null
grep -F 'PulseAudio-compatible socket did not appear' "$deploy_dir/openrc-session" >/dev/null
grep -F 'printf '\''%s\n'\'' ready >"$runtime/.ready.tmp"' "$deploy_dir/openrc-session" >/dev/null
grep -F '>"$runtime/failure"' "$deploy_dir/openrc-session" >/dev/null
grep -F 'mv -- "$runtime/.ready.tmp" "$runtime/ready"' "$deploy_dir/openrc-session" >/dev/null
grep -F 'rm -f -- "$sway_socket"' "$deploy_dir/openrc-session" >/dev/null
grep -F 'rm -f -- "$wayland_socket" "${wayland_socket}.lock"' "$deploy_dir/openrc-session" >/dev/null
if grep -F '/run/user/' "$deploy_dir/openrc-session" \
        "$deploy_dir/emacsos-ui.initd" >/dev/null; then
    printf '%s\n' 'OpenRC session unexpectedly uses a login runtime' >&2
    exit 1
fi
grep -F 'timeout -s TERM -k 1 3 swaymsg' "$deploy_dir/openrc-session-power" >/dev/null
grep -F '/usr/bin/swayidle -w' "$deploy_dir/openrc-session" >/dev/null
grep -F '"$root/process-group" /usr/bin/swayidle -w' \
    "$deploy_dir/openrc-session" >/dev/null
grep -F '/usr/bin/setsid "$@" &' "$deploy_dir/openrc-process-group" >/dev/null
grep -F 'kill -TERM "-$leader"' "$deploy_dir/openrc-process-group" >/dev/null
grep -F 'while group_has_process' "$deploy_dir/openrc-process-group" >/dev/null
grep -F 'timeout 60 "$root/session-power idle-blank"' "$deploy_dir/openrc-session" >/dev/null
grep -F '"$root/process-group" "$root/session-power" monitor' "$deploy_dir/openrc-session" >/dev/null
grep -F "timeout 240 'doas -n /usr/local/sbin/emacsos-openrc-suspend request'" "$deploy_dir/openrc-session" >/dev/null
grep -F 'resume "$root/session-power resume"' "$deploy_dir/openrc-session" >/dev/null
grep -F 'guard.register(fd, select.EPOLLIN | WAKEUP)' "$deploy_dir/openrc-power-monitor" >/dev/null
grep -F 'doas -n /usr/local/sbin/emacsos-openrc-suspend' \
    "$deploy_dir/openrc-session-power" >/dev/null
grep -F 'expected EG25 modem is absent or ambiguous' "$deploy_dir/openrc-power-monitor" >/dev/null
grep -F 'bindsym XF86AudioRaiseVolume nop' "$deploy_dir/openrc-sway.config" >/dev/null
grep -F 'bindsym XF86AudioLowerVolume nop' "$deploy_dir/openrc-sway.config" >/dev/null
grep -F "Path('/sys/devices/platform/gpio-keys/power/wakeup')" "$deploy_dir/openrc-power-monitor" >/dev/null
grep -F "Path('/sys/devices/platform/soc/1f03400.rsb/sunxi-rsb-3a3/axp221-pek/power/wakeup')" "$deploy_dir/openrc-power-monitor" >/dev/null
grep -F "modems[0] / 'power/wakeup'" "$deploy_dir/openrc-power-monitor" >/dev/null
grep -F 'idle-blank) flock -n -x 9' "$deploy_dir/openrc-session-power" >/dev/null
grep -F 'timeout -s TERM -k 1 3 /usr/bin/wtype -k F24' \
    "$deploy_dir/openrc-session-power" >/dev/null
if grep -E 'after-resume|before-sleep' \
        "$deploy_dir/openrc-session" >/dev/null; then
    printf '%s\n' 'swayidle has a competing wake callback' >&2
    exit 1
fi

grep -F "line='tty1::respawn:/sbin/getty 38400 tty1'" "$deploy_dir/openrc-boot-mode" >/dev/null
grep -F "marker='# emacsos-openrc owns tty1'" "$deploy_dir/openrc-boot-mode" >/dev/null
grep -F 'case $1 in initialize|ui|console|status)' "$deploy_dir/openrc-boot-mode" >/dev/null
grep -F 'current inittab matches neither saved state' "$deploy_dir/openrc-boot-mode" >/dev/null
grep -F 'rc-service emacsos-ui stop' "$deploy_dir/openrc-boot-mode" >/dev/null
grep -F 'rc-update del emacsos-ui default' "$deploy_dir/openrc-boot-mode" >/dev/null
grep -F 'replace_inittab "$state/inittab.original"' "$deploy_dir/openrc-boot-mode" >/dev/null
grep -F 'restart_ui_on_rollback=1' "$deploy_dir/openrc-boot-mode" >/dev/null
grep -F 'rc-service emacsos-ui start 8>&- 9>&-' \
    "$deploy_dir/openrc-boot-mode" >/dev/null
grep -F "fail 'lab account group set is unsafe'" "$deploy_dir/openrc-boot-mode" >/dev/null

grep -F '[ "${SUDO_USER-}" = user ]' "$deploy_dir/openrc-install-root" >/dev/null
grep -F '[ "$count" -eq 57 ]' "$deploy_dir/openrc-install-root" >/dev/null
grep -F 'install -o root -g root -m 0755 "$snapshot/wvkbd-emacsos"' \
    "$deploy_dir/openrc-install-root" >/dev/null
grep -F 'unexpected staged file' "$deploy_dir/openrc-install-root" >/dev/null
grep -F 'mutating=1' "$deploy_dir/openrc-install-root" >/dev/null
grep -F "fail 'lab account group set is unsafe'" "$deploy_dir/openrc-install-root" >/dev/null
grep -F '/run/emacsos-openrc-proof' "$deploy_dir/openrc-install-root" >/dev/null
grep -F 'apk add --simulate "$@"' "$deploy_dir/openrc-install-root" >/dev/null
grep -F 'pinephone-callaudiod alsa-utils' \
    "$deploy_dir/openrc-runtime" >/dev/null
grep -F 'rc-update add eg25-manager default' \
    "$deploy_dir/openrc-install-root" >/dev/null
grep -F 'rc-update add modemmanager default' \
    "$deploy_dir/openrc-install-root" >/dev/null
grep -F 'timeout -s TERM -k 2 30 rc-service eg25-manager start' \
    "$deploy_dir/openrc-install-root" >/dev/null
grep -F 'timeout -s TERM -k 2 30 rc-service modemmanager start' \
    "$deploy_dir/openrc-install-root" >/dev/null
grep -F 'timeout -s TERM -k 2 30 rc-service eg25-manager stop' \
    "$deploy_dir/openrc-install-root" >/dev/null
grep -F 'timeout -s TERM -k 2 30 rc-service modemmanager stop' \
    "$deploy_dir/openrc-install-root" >/dev/null
grep -F 'permit nopass nolog emacsos-lab as root cmd /usr/local/sbin/emacsos-openrc-call' \
    "$deploy_dir/openrc-doas.conf" >/dev/null
grep -F "fail 'SMS helper already exists'" \
    "$deploy_dir/openrc-install-root" >/dev/null
grep -F 'permit nopass nolog emacsos-lab as root cmd /usr/local/sbin/emacsos-openrc-sms args' \
    "$deploy_dir/openrc-doas.conf" >/dev/null
grep -F "/usr/bin/python3 -I -c 'import dbus, sqlite3, requests, yaml'" \
    "$deploy_dir/openrc-install-root" "$deploy_dir/openrc-update-root" >/dev/null
grep -F 'permit nopass emacsos-lab as root cmd /usr/local/sbin/emacsos-openrc-network' \
    "$deploy_dir/openrc-doas.conf" >/dev/null
grep -F 'permit nopass nolog emacsos-lab as root cmd /usr/local/sbin/emacsos-openrc-wifi-connect args' \
    "$deploy_dir/openrc-doas.conf" >/dev/null
for args in 'status' 'brightness 25' 'brightness 50' 'brightness 75' \
    'brightness 100' 'flashlight on' 'flashlight off'; do
    grep -F "permit nopass emacsos-lab as root cmd /usr/local/sbin/emacsos-openrc-device args $args" \
        "$deploy_dir/openrc-doas.conf" \
        "$deploy_dir/openrc-boot-mode" >/dev/null
done
if grep -Fx 'permit nopass emacsos-lab as root cmd /usr/local/sbin/emacsos-openrc-device' \
        "$deploy_dir/openrc-doas.conf" \
        "$deploy_dir/openrc-boot-mode" >/dev/null; then
    printf '%s\n' 'device helper has open-ended root authority' >&2
    exit 1
fi
grep -F 'openrc-device-root' \
    "$deploy_dir/install-openrc-session.sh" \
    "$deploy_dir/update-openrc-session.sh" \
    "$deploy_dir/openrc-install-root" \
    "$deploy_dir/openrc-update-root" >/dev/null
grep -F 'openrc-doas.conf' \
    "$deploy_dir/install-openrc-session.sh" \
    "$deploy_dir/update-openrc-session.sh" \
    "$deploy_dir/openrc-install-root" \
    "$deploy_dir/openrc-update-root" >/dev/null
for script in "$deploy_dir/openrc-install-root" "$deploy_dir/openrc-update-root"; do
    grep -F 'install -o root -g root -m 0600 "$snapshot/openrc-doas.conf" "$doas_tmp"' \
        "$script" >/dev/null
    grep -F 'cmp -s "$snapshot/openrc-doas.conf" /etc/doas.d/95-emacsos-ui.conf' \
        "$script" >/dev/null
done
grep -F 'check_safe_root_directory' \
    "$deploy_dir/openrc-install-root" "$deploy_dir/openrc-update-root" >/dev/null
grep -F 'cmp -s "$snapshot/openrc-device-root" /usr/local/sbin/emacsos-openrc-device' \
    "$deploy_dir/openrc-install-root" "$deploy_dir/openrc-update-root" >/dev/null
grep -F "case \$digits in ''|*[!0-9]*)" "$deploy_dir/openrc-call-root" >/dev/null
grep -F "case \$call_id in ''|*[!0-9]*)" "$deploy_dir/openrc-call-root" >/dev/null
grep -F 'ulimit -f 128' "$deploy_dir/openrc-call-root" >/dev/null
grep -F 'timeout -s TERM -k 1 12 "$executable" "$@"' \
    "$deploy_dir/openrc-call-root" >/dev/null
grep -F 'flock -n -x 9' "$deploy_dir/openrc-call-root" >/dev/null
grep -F 'timeout -s TERM -k 1 20 /usr/bin/nmcli' \
    "$deploy_dir/openrc-network-root" >/dev/null
grep -F 'flock -n -x 9' "$deploy_dir/openrc-network-root" >/dev/null
grep -F 'LOCK_PATH = "/run/emacsos-openrc-network.lock"' \
    "$deploy_dir/openrc-wifi-connect-root" >/dev/null
grep -F 'rc-service emacsos-ui start' "$deploy_dir/openrc-install-root" >/dev/null
grep -F '/usr/local/sbin/emacsos-openrc-boot-mode initialize' "$deploy_dir/openrc-install-root" >/dev/null
grep -F 'expected=@@ADMIN_SHA256@@' "$deploy_dir/openrc-bootstrap-root" >/dev/null
grep -F 'timeout -s TERM -k 1 10 sh -c' "$deploy_dir/openrc-bootstrap-root" >/dev/null
grep -F 'timeout -s TERM -k 1 10 sh -c' "$deploy_dir/openrc-install-root" >/dev/null
grep -F 'render_ipv4_template' \
    "$deploy_dir/openrc-install-root" "$deploy_dir/openrc-update-root" >/dev/null
grep -F "'@ASSIST_WEB_SERVER_IP@'" \
    "$deploy_dir/openrc-install-root" "$deploy_dir/openrc-update-root" >/dev/null
grep -F 'ASSIST_WEB_SERVER_IP:?' \
    "$deploy_dir/install-openrc-session.sh" "$deploy_dir/update-openrc-session.sh" >/dev/null
grep -F 'deploy_client_ip=\${SSH_CONNECTION%% *}' \
    "$deploy_dir/install-openrc-session.sh" \
    "$deploy_dir/update-openrc-session.sh" >/dev/null
if grep -F 'cp -P' "$deploy_dir/openrc-bootstrap-root" \
        "$deploy_dir/openrc-install-root" >/dev/null; then
    printf '%s\n' 'installer follows staged symlinks' >&2
    exit 1
fi
grep -F 'phone_host=${PINEPHONE_HOST:?' "$deploy_dir/install-openrc-session.sh" >/dev/null
grep -F 'PasswordAuthentication=no' "$deploy_dir/install-openrc-session.sh" >/dev/null
for client in install-openrc-session.sh update-openrc-session.sh; do
    grep -F '"$repo_dir/EMACSOS-COMMANDS.org"' "$deploy_dir/$client" >/dev/null
done
grep -F "trap cleanup EXIT" "$deploy_dir/update-openrc-session.sh" >/dev/null
grep -F "trap 'exit 1' HUP INT TERM" \
    "$deploy_dir/update-openrc-session.sh" >/dev/null
grep -F 'generic =phone-install= target does not define them' \
    "$repo_dir/EMACSOS-COMMANDS.org" >/dev/null
grep -F 'EMACSOS-COMMANDS.org' "$deploy_dir/openrc-manifest.sha256" >/dev/null
for root in openrc-install-root openrc-update-root; do
    grep -F 'install -o root -g root -m 0600 "$snapshot/EMACSOS-COMMANDS.org"' \
        "$deploy_dir/$root" >/dev/null
    grep -F 'cmp -s "$snapshot/EMACSOS-COMMANDS.org" "$reference_tmp"' \
        "$deploy_dir/$root" >/dev/null
    grep -F 'mktemp /var/lib/.emacsos-command-reference.XXXXXX' \
        "$deploy_dir/$root" >/dev/null
    grep -F 'chown emacsos-lab:emacsos-lab "$reference_tmp"' \
        "$deploy_dir/$root" >/dev/null
    if grep -F 'cmp -s "$snapshot/EMACSOS-COMMANDS.org" /var/lib/emacsos-lab/EMACSOS-COMMANDS.org' \
            "$deploy_dir/$root" >/dev/null; then
        printf '%s\n' 'root verifier follows the mutable command reference' >&2
        exit 1
    fi
done
grep -F 'ln -- "$reference_tmp" /var/lib/emacsos-lab/EMACSOS-COMMANDS.org' \
    "$deploy_dir/openrc-install-root" >/dev/null
grep -F "trap '' HUP INT TERM" "$deploy_dir/openrc-install-root" >/dev/null
grep -F 'restore_reference' \
    "$deploy_dir/openrc-update-root" >/dev/null
grep -F 'os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW' \
    "$deploy_dir/openrc-update-root" >/dev/null
grep -F 'source.read(65537)' "$deploy_dir/openrc-update-root" >/dev/null
for command in emacsos-firefox-start emacsos-firefox-quit \
    emacsos-android-start emacsos-android-quit \
    emacsos--chat-show-top-buffer emacsos-send-message emacsos-call emacsos-answer \
    emacsos-hang-up emacsos-net-show dtach-shell; do
    grep -F "$command" "$repo_dir/EMACSOS-COMMANDS.org" >/dev/null
done
grep -F '=C-c a=' "$repo_dir/EMACSOS-COMMANDS.org" >/dev/null
grep -F '=C-<return>=' "$repo_dir/EMACSOS-COMMANDS.org" >/dev/null
grep -F '=C-c d=' "$repo_dir/EMACSOS-COMMANDS.org" >/dev/null
grep -F '=Alt+Tab=' "$repo_dir/EMACSOS-COMMANDS.org" >/dev/null
grep -F 'ASSIST_WEB_TOKEN_FILE:-$HOME/.config/assist/phone-api-token' \
    "$deploy_dir/install-openrc-session.sh" "$deploy_dir/update-openrc-session.sh" >/dev/null
grep -F 'ASSIST_WEB_CA_FILE:-$HOME/.local/share/mkcert/rootCA.pem' \
    "$deploy_dir/install-openrc-session.sh" "$deploy_dir/update-openrc-session.sh" >/dev/null
grep -F 'openssl x509 -in "$ca_file" -outform PEM' \
    "$deploy_dir/install-openrc-session.sh" "$deploy_dir/update-openrc-session.sh" >/dev/null
grep -F 'openssl x509 -in "$ca_file" -noout' \
    "$deploy_dir/install-openrc-session.sh" "$deploy_dir/update-openrc-session.sh" >/dev/null
grep -F 'Assist Web token file must contain one safe token' \
    "$deploy_dir/install-openrc-session.sh" "$deploy_dir/update-openrc-session.sh" >/dev/null
grep -F 'assist-web-token' \
    "$deploy_dir/openrc-install-root" "$deploy_dir/openrc-update-root" >/dev/null
grep -F 'su user -s /bin/sh -c' \
    "$deploy_dir/openrc-install-root" "$deploy_dir/openrc-update-root" >/dev/null
grep -F 'emacsos-lab:emacsos-lab:600:1:regular file' \
    "$deploy_dir/openrc-install-root" "$deploy_dir/openrc-update-root" >/dev/null
token_check_line=$(grep -nF 'token_target=/var/lib/emacsos-lab' \
    "$deploy_dir/openrc-update-root")
token_check_line=${token_check_line%%:*}
token_backup_line=$(grep -nF \
    'assist-web-token:/var/lib/emacsos-lab/.config/emacsos/assist-web-token' \
    "$deploy_dir/openrc-update-root")
token_backup_line=${token_backup_line%%:*}
backup_copy_line=$(grep -nF 'for pair in $backup_pairs; do' \
    "$deploy_dir/openrc-update-root" | tail -1)
backup_copy_line=${backup_copy_line%%:*}
[ "$token_backup_line" -lt "$token_check_line" ]
[ "$token_check_line" -lt "$preflight_line" ]
[ "$stop_line" -lt "$backup_copy_line" ]
if grep -F 'assist-web-token' "$deploy_dir/openrc-manifest.sha256" >/dev/null; then
    printf '%s\n' 'secret token must not be pinned in the public manifest' >&2
    exit 1
fi
if grep -F 'assist-web-ca.pem' "$deploy_dir/openrc-manifest.sha256" >/dev/null; then
    printf '%s\n' 'operator CA must not be pinned in the public manifest' >&2
    exit 1
fi

grep -F 'Exec=/usr/local/libexec/emacsos-waydroid-container' \
    "$deploy_dir/waydroid-container.service" >/dev/null
grep -F '<deny send_destination="id.waydro.Container"/>' \
    "$deploy_dir/waydroid-container.conf" >/dev/null
grep -F '<policy user="emacsos-lab">' \
    "$deploy_dir/waydroid-container.conf" >/dev/null
grep -F '/usr/bin/waydroid -w container start &' \
    "$deploy_dir/waydroid-container-wrapper" >/dev/null
grep -F '/usr/bin/waydroid -w container stop' \
    "$deploy_dir/waydroid-container-wrapper" >/dev/null
grep -F "expected=\$(printf '%s\\n' python3 /usr/bin/waydroid show-full-ui)" \
    "$deploy_dir/waydroid-container-wrapper" >/dev/null

grep -F 'output DSI-1 mode 720x1440@60Hz scale 2' "$deploy_dir/openrc-sway.config" >/dev/null
grep -F 'input type:touch map_to_output DSI-1' "$deploy_dir/openrc-sway.config" >/dev/null
grep -F 'bindsym Mod1+Tab focus next' "$deploy_dir/openrc-sway.config" >/dev/null
grep -F 'bindsym XF86PowerOff nop' "$deploy_dir/openrc-sway.config" >/dev/null
grep -F 'bindsym XF86AudioRaiseVolume nop' \
    "$deploy_dir/openrc-sway.config" >/dev/null
grep -F 'bindsym XF86AudioLowerVolume nop' \
    "$deploy_dir/openrc-sway.config" >/dev/null
if grep -F 'exec $power toggle' "$deploy_dir/openrc-sway.config" >/dev/null; then
    printf '%s\n' 'power key still uses a racy toggle' >&2
    exit 1
fi
grep -F 'for_window [app_id="firefox"] focus' "$deploy_dir/openrc-sway.config" >/dev/null

grep -F '"--new-instance" "about:blank"' "$deploy_dir/openrc-init.el" >/dev/null
grep -F 'emacsos-use-internal-keyboard nil' "$deploy_dir/openrc-init.el" >/dev/null
grep -F 'emacsos-initial-buffer-function #'"'"'emacsos-pinephone-initial-buffer' \
    "$deploy_dir/openrc-init.el" >/dev/null
grep -F 'server-port 8766' "$deploy_dir/openrc-init.el" >/dev/null
grep -F '"/etc/emacsos-openrc/assist-web-url"' "$deploy_dir/openrc-init.el" >/dev/null
grep -F '"/etc/emacsos-openrc/assist-web-ca.pem"' "$deploy_dir/openrc-init.el" >/dev/null
if grep -F '(setq gnutls-trustfiles' "$deploy_dir/openrc-init.el" \
        "$repo_dir/deploy/emacsos-init.el.in" >/dev/null; then
    printf '%s\n' 'Assist CA trust escaped the request-local binding' >&2
    exit 1
fi
grep -F 'emacsos-assist-web-api-url' "$deploy_dir/openrc-init.el" >/dev/null
grep -F 'make-process' "$deploy_dir/openrc-init.el" >/dev/null
if grep -E 'openrc-home|openrc-buffer|status-marker|pinephone-set-status|pinephone-insert-button|Lab home' \
        "$deploy_dir/openrc-init.el" \
        "$repo_dir/tests/test-pinephone-openrc-init.el" >/dev/null; then
    printf '%s\n' 'obsolete Lab Home surface remains' >&2
    exit 1
fi
if grep -Eq '/home/|192\.168\.' \
        "$deploy_dir/openrc-init.el" \
        "$deploy_dir/openrc-session" \
        "$deploy_dir/openrc-session-power" \
        "$deploy_dir/openrc-process-group" \
        "$deploy_dir/openrc-sway.config" \
        "$deploy_dir/openrc-chat-url" \
        "$deploy_dir/openrc-assist-web-url" \
        "$deploy_dir/openrc-emacs-server.nft" \
        "$deploy_dir/emacsos-ui.initd"; then
    printf '%s\n' 'OpenRC payload contains operator-specific data' >&2
    exit 1
fi

grep -F '[ "${SUDO_USER-}" = user ]' "$deploy_dir/openrc-update-root" >/dev/null
grep -F 'flock -n -x 9' "$deploy_dir/openrc-update-root" >/dev/null
grep -F 'env -u EMACSOS_WVKBD_CANDIDATE_SHA256' "$deploy_dir/openrc-update-root" >/dev/null
grep -F 'rc-service emacsos-ui start 6>&- 7>&- 8>&- 9>&-' "$deploy_dir/openrc-update-root" >/dev/null
grep -F 'timeout -s TERM -k 5 30 env -u EMACSOS_WVKBD_CANDIDATE_SHA256' \
    "$deploy_dir/openrc-update-root" >/dev/null
grep -F 'timeout -s TERM -k 5 30 env -u EMACSOS_WVKBD_CANDIDATE_SHA256' \
    "$deploy_dir/openrc-update-root" >/dev/null
grep -F "grep -Fx 'populated 0'" "$deploy_dir/openrc-update-root" >/dev/null
grep -F 'result = subprocess.run(["pgrep", "-u", sys.argv[1]]' "$deploy_dir/openrc-update-root" >/dev/null
grep -F 'fd = os.pidfd_open(int(value))' "$deploy_dir/openrc-update-root" >/dev/null
grep -F 'rollback refused while UI remains active' \
    "$deploy_dir/openrc-update-root" >/dev/null
grep -F '/etc/nftables.d/49-emacsos-callback.nft' \
    "$deploy_dir/openrc-install-root" "$deploy_dir/openrc-update-root" >/dev/null
grep -F 'rm -f -- /etc/nftables.d/95-emacsos-callback.nft' \
    "$deploy_dir/openrc-update-root" >/dev/null
grep -F 'tcp dport 8766 drop' "$deploy_dir/openrc-emacs-server.nft" >/dev/null
grep -F "manifest_hash=$manifest_hash" "$deploy_dir/openrc-update-root" >/dev/null
grep -F 'updated UI did not become ready: $detail' \
    "$deploy_dir/openrc-update-root" >/dev/null
grep -F 'restore_file openrc-session' "$deploy_dir/openrc-update-root" >/dev/null
grep -F 'restore_file openrc-process-group' "$deploy_dir/openrc-update-root" >/dev/null
grep -F 'restore_file openrc-suspend-root' "$deploy_dir/openrc-update-root" >/dev/null
grep -F 'permit nopass emacsos-lab as root cmd /usr/local/sbin/emacsos-openrc-suspend args request' \
    "$deploy_dir/openrc-update-root" "$deploy_dir/openrc-install-root" \
    "$deploy_dir/openrc-boot-mode" >/dev/null
grep -F 'install -o root -g root -m 0755 "$snapshot/openrc-suspend-root"' \
    "$deploy_dir/openrc-update-root" "$deploy_dir/openrc-install-root" >/dev/null
grep -F 'install -o root -g root -m 0755 "$snapshot/openrc-process-group"' \
    "$deploy_dir/openrc-update-root" "$deploy_dir/openrc-install-root" >/dev/null
grep -F '/usr/sbin/nft -f /etc/nftables.nft' \
    "$deploy_dir/openrc-update-root" >/dev/null
