#!/bin/sh
# Exercise the shipped fragment and the distro's actual WirePlumber route policy.
set -eu
repo=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
docker run --rm -i -v "$repo:/repo:ro" alpine:3.22 sh -eu <<'CONTAINER'
apk add --no-cache wireplumber pipewire dbus lua5.4 >/dev/null
wireplumber --version
install -d /etc/wireplumber/wireplumber.conf.d /tmp/audio-runtime
chmod 700 /tmp/audio-runtime
cp /repo/deploy/pinephone/openrc-wireplumber.conf \
    /etc/wireplumber/wireplumber.conf.d/51-emacsos-capture.conf
export XDG_RUNTIME_DIR=/tmp/audio-runtime
dbus-run-session -- sh -eu <<'SESSION'
pipewire >/tmp/pipewire.log 2>&1 &
pw=$!
wireplumber >/tmp/wireplumber.log 2>&1 &
wp=$!
trap 'kill "$wp" "$pw" 2>/dev/null || true; wait || true' EXIT
timeout 15 sh -c 'until wpctl settings device.routes.default-source-volume > /tmp/setting 2>/dev/null; do sleep 0.1; done'
cat /tmp/setting
value=$(sed -n 's/^Value: *//p' /tmp/setting)
lua5.4 /repo/tests/test-pinephone-audio-default.lua "$value" \
    /usr/share/wireplumber/scripts/device/apply-routes.lua
SESSION
CONTAINER
