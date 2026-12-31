#!/system/bin/sh
# Run as Android shell on boot completion, never as host root.
set -eu
attempt=/data/local/emacsos-aurora/attempted
[ ! -d "$attempt" ] || exit 0

# Include disabled apps and retained packages across profiles.
packages=$(pm list packages -u com.aurora.store)
if printf '%s\n' "$packages" | grep -Fxq package:com.aurora.store; then
    mkdir "$attempt"
    exit 0
fi

cd /system/etc/emacsos-aurora
read -r digest apk <waydroid-aurora.sha256
[ "$(sha256sum "$apk")" = "$digest  $apk" ] || exit 1

# Claim before dispatch. An interrupted install might have committed and
# the user may subsequently uninstall it. Retry only an explicit storage failure.
mkdir "$attempt"
if result=$(pm install -R --user 0 -S "$(stat -c %s "$apk")" <"$apk"); then
    path=$(pm path --user 0 com.aurora.store)
    base=${path#package:}
    [ "$path" != "$base" ] && [ "$(sha256sum "$base")" = "$digest  $base" ] || exit 1
else
    case $result in
        'Failure [INSTALL_FAILED_INSUFFICIENT_STORAGE]'|\
        'Failure [INSTALL_FAILED_INSUFFICIENT_STORAGE:'*']') rmdir "$attempt" ;;
    esac
    exit 1
fi
