# thal — Time-consuming Headache And L

`thal` is a tiny **PID 1** for x86-64 Linux: a runit-style service supervisor
with no libc and no runtime dependencies. The whole image is about **14 KB**,
ELF headers included. It is meant for small VMs, appliances, initramfs-based
boots and real hardware where you want a normal-ish init without systemd.

> **WARNING:** This thing is still very unfinished and misses pretty much anything you would expect from 
> a real init. You *can* use it, although if you want minimalism, just use runit man. If you really 
> use it, I would recommend seeing a therapist, like me. 

It is built as a **hybrid** of two source forms:

| file | what it is |
| ---- | ---------- |
| `hex/elf64.hex` | hand-written **raw HEX**: ELF64 header + one `PT_LOAD` program header, `@FILESZ@`/`@MEMSZ@` slots filled by `build.py` (same style as `../speck/speck.hex`) |
| `thal.asm` | freestanding NASM assembly, with hand-encoded raw HEX blobs for `syscall; ret` and the `rt_sigreturn` trampoline |
| `build.py` | glues them into `thal.hex`, a complete speck-style hex image |
| `thal.hex` | finished image, 32 bytes (64 hex chars) per line |
| `thal` | decoded with nothing but `xxd` by `make` |
| `tools/ctl.s`, `tools/thl.s` | tiny static control utilities |

## Boot flow

1. virtual filesystems: `proc`, `sysfs`, `devtmpfs`, `devpts`, tmpfs on
   `/dev/shm`, `/run`, `/tmp`;
2. essential device nodes (`console`, `null`, `zero`, `full`, `random`, `tty`,
   `ptmx`, `ttyS0`, `hvc0`, `sda*`, `vda*`, `nvme0n1*`);
3. `/etc/thal/fstab` mounts (see below) and `/etc/hostname`;
4. `/dev/fd`, `/dev/stdin`, `/dev/stdout`, `/dev/stderr` symlinks; `/dev/console`
   duplicated onto fds 0–2;
5. `/etc/thal/stage1` — one-shot boot script, waited for;
6. `/etc/thal/services` — fork + `execve` every entry, then supervise with
   `wait4(WNOHANG)`: reap zombies, respawn dead services after one second;
7. signals: **SIGINT → reboot**, **SIGTERM → poweroff**, **SIGUSR1 → halt**;
8. on shutdown: SIGTERM/SIGKILL to services, `/etc/thal/stage3` (waited for),
   `sync`, then `reboot(2)` with the right magic.

Errors from optional files/scripts are ignored, so thal also runs on very
minimal kernels. If it is not PID 1, a shutdown request only prints a message
and exits — it will never reboot your host by accident.

## Configuration

| path | format | purpose |
| ---- | ------ | ------- |
| `/etc/thal/services` | `program [args...]` per line, `#` = comment | services to supervise (max 16, 8 args each; 4 KiB file) |
| `/etc/thal/fstab` | standard fstab-ish: `device mountpoint fstype options dump pass` | extra mounts; `#` = comment, swap skipped |
| `/etc/hostname` | one line | hostname (fallback: `thal`) |
| `/etc/thal/stage1` | executable (e.g. `#!/bin/sh`) | one-time boot setup, run before services |
| `/etc/thal/stage3` | executable | one-time shutdown script |
| `/etc/thal/control` | internal, written by `thl` | one-shot `ignite`/`reignite`/`halt` commands, consumed by thal |

**fstab options:** `defaults`, `ro`, `nosuid`, `nodev`, `noexec`, `sync`,
`remount`, `bind` are translated to mount flags; other options containing `=`
(e.g. `mode=1777`, `uid=1000`) are passed as mount data. Example:

```
# device      mountpoint  fstype  options              dump pass
/dev/sda2     none        swap    sw                   0 0
tmpfs         /mnt        tmpfs   ro,mode=0750         0 0
/dev/sdb1     /home       ext4    defaults,nosuid     0 2
```

## Controls (runit-style)

Small static helpers in `tools/`, install them into `/sbin`:

```sh
make tools
install -m 755 tools/ctl /sbin/ctl
ln -s ctl /sbin/halt
ln -s ctl /sbin/poweroff
ln -s ctl /sbin/reboot
ln -s ctl /sbin/shutdown
install -m 755 tools/thl /sbin/thl
```

* `halt` → SIGUSR1, `poweroff`/`shutdown` → SIGTERM, `reboot` → SIGINT to PID 1.
  `ctl <command>` also works with an explicit argument.
* `thl <ignite|reignite|halt> <name>`:
  * `ignite` — start a service;
  * `halt` — stop it (thal will not respawn it);
  * `reignite` — restart it.

  `<name>` is the basename of the service program, e.g. `thl halt svc` for
  `/sbin/svc`. The reversed order `thl svc halt` is accepted too. Note that
  plain `halt` (without `thl`) is still the system-halt command.

You might be asking, why ignite and reignite. And my honest answer is: I don't know. It sounded cool, I guess

## Build

The committed `thal.hex` is the source of the installed binary, so installing
needs no compiler — only `xxd` (as with speck):

```sh
make            # xxd -r -p thal.hex thal && chmod +x thal
make size
```

Regenerate the image from the hybrid sources (needs `nasm` + `python3`):

```sh
make hex        # build.py: nasm -f bin thal.asm + raw HEX header -> thal.hex + thal
make tools      # as + ld: /sbin control binaries
```

## Real hardware / VM install

1. Put `thal` at `/sbin/thal`, create `/etc/thal/` with `services`, `fstab`,
   `stage1`, `stage3`, and put `/etc/hostname` in place.
2. Install the `ctl`/`thl` tools into `/sbin`.
3. Pass `init=/sbin/thal` on the kernel command line. If you boot through an
   initramfs, either include thal and its config in the final root filesystem
   (and let the initramfs `switch_root` normally), or make thal itself `/init`
   and list your real root in `/etc/thal/fstab`.
4. Reboot; check `ps -p 1 -o comm=` → `thal`.

thal deliberately does **not** do fsck, module loading, networking or DHCP —
put those in `/etc/thal/stage1` (a shell script) if you need them.

## Test in QEMU

```sh
sh test/mkinitramfs.sh      # initramfs with thal, a toy service, busybox, stages, fstab
sh test/runqemu.sh
```

In the guest shell:

```sh
hostname                    # testhal
mount | grep /mnt           # tmpfs with ro,mode=750 from fstab
cat /tmp/stage1-ran
thl halt svc ; ps | grep svc      # heartbeat stops
thl ignite svc ; ps | grep svc    # one heartbeat process again
thl reignite svc                  # restart it
kill -INT 1                 # reboot
kill -TERM 1 / poweroff     # power off (runs stage3 first)
```

Non-interactive: `(sleep 10; echo 'kill -INT 1') | sh test/runqemu.sh`.

## Design notes

* One `ET_EXEC` image, one RWX `PT_LOAD` at `0x400000`; entry `0x400078`, the
  first byte after the 120-byte HEX header; no section headers, no relocations.
* `ORG 0x400078` makes each label address equal `0x400000 + file_offset`.
* `p_filesz == p_memsz`: state lives in the file; the stack comes from the kernel.
* Syscalls use `syscall` directly (4th arg in `r10`, 5th in `r8`); `r11` is
  clobbered by every syscall, so long-lived indices use `rbp`/`r14`.
* Reboot magic: `(0xfee1dead, 0x28121969, CMD, NULL)` with `CMD` =
  `0x01234567` (restart), `0x4321fedc` (power off), `0xcdef0123` (halt).

## Limits

16 services × 8 args, 4 KiB service config, 2 KiB fstab, no dependency
ordering, no built-in logging. Deliberately minimal.

Technically usable, but come on, It's really just stupid
