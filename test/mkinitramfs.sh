#!/bin/sh
# Build a small but realistic initramfs for booting thal as PID 1 in QEMU.
set -eu

cd "$(dirname "$0")"
(cd .. && make tools >/dev/null)

# toy service: prints its pid and exits (thal respawns it)
as --64 -o svc.o svc.s
ld -s -N -o svc svc.o 2>/dev/null || ld -s -N --no-warn-rwx-segments -o svc svc.o

ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT

mkdir -p "$ROOT/sbin" "$ROOT/bin" "$ROOT/etc/thal" \
         "$ROOT/lib64" "$ROOT/lib/x86_64-linux-gnu" \
         "$ROOT/proc" "$ROOT/sys" "$ROOT/dev" "$ROOT/run" "$ROOT/tmp" "$ROOT/mnt"

# our init, demo service, and the runit-style control commands
cp ../thal "$ROOT/sbin/thal"
cp svc "$ROOT/sbin/svc"
cp ../tools/ctl "$ROOT/sbin/ctl"
cp ../tools/thl "$ROOT/sbin/thl"
for n in halt poweroff reboot shutdown; do ln -s ctl "$ROOT/sbin/$n"; done
ln -s /sbin/thal "$ROOT/init"

# stage scripts (one-shot, waited for)
cat > "$ROOT/etc/thal/stage1" <<'EOF'
#!/bin/sh
echo "stage1: boot script ran"
echo ok > /tmp/stage1-ran
EOF
cat > "$ROOT/etc/thal/stage3" <<'EOF'
#!/bin/sh
echo "stage3: shutdown script ran"
EOF
chmod +x "$ROOT/etc/thal/stage1" "$ROOT/etc/thal/stage3"

# fstab subset: options with '=' are passed as mount data
cat > "$ROOT/etc/thal/fstab" <<'EOF'
# device   mountpoint  fstype  options       dump pass
tmpfs      /mnt        tmpfs   ro,mode=0750  0 0
/dev/sda2  none        swap    sw            0 0
EOF

echo testhal > "$ROOT/etc/hostname"

cat > "$ROOT/sbin/testctl" <<'EOF'
#!/bin/sh
sleep 8
echo "T1 status: $(thl status heart)"
thl halt heart
sleep 3
echo "T2 status: $(thl status heart)"
thl ignite heart
sleep 3
echo "T3 status: $(thl status heart)"
echo "T4 loglines: $(wc -l < /var/log/thal/heart.log)"
poweroff
EOF
chmod +x "$ROOT/sbin/testctl"

# '@' prefix keeps a service's output on the console instead of a log file
printf '/sbin/svc\n@/bin/sh\n@/sbin/testctl\n' > "$ROOT/etc/thal/services"

# runit-style service directory: drop in <name>/run, thal discovers it
mkdir -p "$ROOT/etc/thal/svc/heart"
cat > "$ROOT/etc/thal/svc/heart/run" <<'EOF'
#!/bin/sh
echo "svcdir heart: tick"
sleep 1
EOF
chmod +x "$ROOT/etc/thal/svc/heart/run"

# busybox provides an interactive shell and the stage-script interpreter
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
