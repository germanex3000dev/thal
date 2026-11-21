#!/bin/sh
# Boot thal as PID 1:  sh runqemu.sh
# Pipe commands into its serial console to test signals, e.g.
#   (sleep 4; echo 'kill -INT 1') | sh runqemu.sh
set -eu

cd "$(dirname "$0")"
KERNEL=${KERNEL:-/boot/vmlinuz-$(uname -r)}

exec qemu-system-x86_64 \
    -kernel "$KERNEL" \
    -initrd thal.cpio.gz \
    -append 'console=ttyS0 init=/sbin/thal' \
    -nographic -no-reboot -m 128M \
    "$@"
