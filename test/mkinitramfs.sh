#!/bin/sh
# Build a tiny initramfs for booting thal as PID 1 in QEMU.
set -eu

cd "$(dirname "$0")"

# toy service: prints its pid and exits (thal respawns it)
as --64 -o svc.o svc.s
ld -s -N -o svc svc.o 2>/dev/null || ld -s -N --no-warn-rwx-segments -o svc svc.o

ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT

mkdir -p "$ROOT/sbin" "$ROOT/bin" "$ROOT/etc/thal" \
         "$ROOT/lib64" "$ROOT/lib/x86_64-linux-gnu" \
         "$ROOT/proc" "$ROOT/sys" "$ROOT/dev" "$ROOT/run" "$ROOT/tmp"

cp ../thal "$ROOT/sbin/thal"
cp svc "$ROOT/sbin/svc"
ln -s /sbin/thal "$ROOT/init"

printf '/sbin/svc\n/bin/sh\n' > "$ROOT/etc/thal/services"

# busybox provides an interactive shell so you can try: kill -INT 1
cp /bin/busybox "$ROOT/bin/busybox"
for applet in $(busybox --list); do
    ln -s busybox "$ROOT/bin/$applet"
done
cp /lib64/ld-linux-x86-64.so.2 "$ROOT/lib64/ld-linux-x86-64.so.2"
for lib in $(ldd /bin/busybox | awk '/=> \// {print $3} /^\t\// {print $1}'); do
    mkdir -p "$ROOT$(dirname "$lib")"
    cp "$lib" "$ROOT$lib"
done

(cd "$ROOT" && find . -print0 | cpio --null -o -H newc --quiet) | gzip -9 > thal.cpio.gz
echo "test/thal.cpio.gz: $(stat -c %s thal.cpio.gz) bytes"
