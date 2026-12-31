#!/bin/sh
# Exercise the guest script without Waydroid or a network connection.
set -eu
deploy=$(CDPATH='' cd -- "$(dirname -- "$0")/../deploy/pinephone" && pwd)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
export PATH="$work:$PATH"
cp "$deploy"/waydroid-aurora.* "$work/"
if [ "$#" -eq 1 ]; then
    cp "$1" "$work/com.aurora.store_76.apk"
else
    cd "$work"
    printf 'fixture' >com.aurora.store_76.apk
    sed -i "1c$(sha256sum com.aurora.store_76.apk)" waydroid-aurora.sha256
fi
cd "$work"
sha256sum -c waydroid-aurora.sha256
sed "s|/data/local/emacsos-aurora|$work|g; s|/system/etc/emacsos-aurora|$work|g" \
    waydroid-aurora.sh >guest
cat >pm <<'PM'
#!/bin/sh
set -eu
echo "$*" >>calls
case $* in
    'list packages -u com.aurora.store')
        [ ! -e unavailable ] || exit 1
        echo package:com.aurora.store.beta
        if [ -f base.apk ]; then echo package:com.aurora.store; fi ;;
    "install -R --user 0 -S $(stat -c %s com.aurora.store_76.apk)")
        if [ -f reject ]; then echo 'Failure [INSTALL_FAILED_INSUFFICIENT_STORAGE]'; exit 1; fi
        if [ -f refused ]; then echo 'Failure [INSTALL_FAILED_USER_RESTRICTED]'; exit 1; fi
        if [ -f unknown ]; then exit 1; fi
        cat >base.apk
        if [ -f corrupt ]; then echo changed >>base.apk; fi
        echo Success ;;
    'path --user 0 com.aurora.store') echo "package:$PWD/base.apk" ;;
    *) exit 2 ;;
esac
PM
chmod +x pm
touch unavailable
if sh guest; then exit 1; fi
rm unavailable
cp com.aurora.store_76.apk original
echo changed >>com.aurora.store_76.apk
if sh guest; then exit 1; fi
mv original com.aurora.store_76.apk
[ ! -d attempted ]
if grep -q '^install ' calls; then exit 1; fi

touch reject
if sh guest; then exit 1; fi
rm reject
sh guest
cmp com.aurora.store_76.apk base.apk
[ "$(tail -1 calls)" = 'path --user 0 com.aurora.store' ]
rm base.apk
sh guest
[ ! -f base.apk ]

rmdir attempted
echo existing >base.apk
sh guest
[ "$(cat base.apk)" = existing ]
rm base.apk
sh guest
[ "$(grep -c '^install ' calls)" -eq 2 ]

for fault in refused unknown corrupt; do
    rmdir attempted
    touch "$fault"
    if sh guest; then exit 1; fi
    rm -f "$fault" base.apk
    sh guest
    [ ! -f base.apk ]
done
