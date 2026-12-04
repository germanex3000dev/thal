# thal — Time-consuming Headache and L

`thal` is a **PID 1** with runit-style service supervision, written in
freestanding x86-64 assembly with a hand-written raw-HEX ELF header. The whole
image is about **44 KB**, ELF headers included — no libc, no runtime
dependencies. It is meant for real hardware, VMs, appliances and initramfs
boots where you want a normal init without systemd.

>BIG **WARNING:** thal is extremely minimal, and not usable daily

> Other notice: I used AI assistance for the bash scripts, since I suck at bash

Soooo, quick notice:
Thal works in my random qemu VM, but fails when I try to use it on real hardware.
It should technically work, but it doesn't and I don't know why.

## Features

* virtual filesystems (`proc`, `sysfs`, `devtmpfs`, `devpts`, tmpfs on
  `/dev/shm`, `/run`, `/tmp`) and essential device nodes;
* `/etc/thal/fstab` mounts, `/etc/hostname`;
* `/etc/thal/stage1` (boot) and `/etc/thal/stage3` (shutdown) scripts;
* **two ways to declare services**:
  * flat `/etc/thal/services` (one `program [args...]` per line, `#` comments);
  * runit-style `/etc/thal/svc/<name>/run` directories — drop one in and thal
    discovers it with `getdents64` (max 100 services total);
* each service gets its own **session/process group** (`setsid`), so stopping
  a service kills all of its children too;
* zombies are reaped and dead services are respawned after one second;
* service stdout/stderr is captured to `/var/log/thal/<name>.log`; prefix a
  services-file line with `@` or add a `nolog` file to a service directory to
  keep a shell/getty on the console;
* live status in `/run/thal/<name>.status`, read by `thl status`;
* signals: **SIGINT → reboot**, **SIGTERM → poweroff**, **SIGUSR1 → halt**;
* shutdown stops service groups (TERM then KILL), runs stage3, `sync`s, then
  calls `reboot(2)`.

## Source layout

| file | what it is |
| ---- | ---------- |
| `hex/elf64.hex` | hand-written raw HEX ELF64 header + one `PT_LOAD` program header (speck-style) |
| `thal.asm` | freestanding NASM assembly, including raw-HEX syscall/sigreturn stubs |
| `build.py` | combines them into `thal.hex` (speck-style, 32 bytes per line) and `thal` |
| `tools/ctl.s` | `halt` / `poweroff` / `reboot` / `shutdown` (448-byte static binary) |
| `tools/thl.s` | service control: `ignite` / `halt` / `reignite` / `status` |
| `test/` | QEMU demo initramfs with services, a service directory and a self-test |

## Configuration

| path | format | purpose |
| ---- | ------ | ------- |
| `/etc/thal/services` | `program [args...]` per line; `@` prefix = no log | flat service list |
| `/etc/thal/svc/<name>/run` | executable | runit-style service; add `nolog` to disable logging |
| `/etc/thal/fstab` | `device mountpoint fstype options dump pass` | extra mounts; `#` comments, swap skipped |
| `/etc/hostname` | one line | hostname (fallback `thal`) |
| `/etc/thal/stage1` | executable | one-time boot setup, before services |
| `/etc/thal/stage3` | executable | one-time shutdown script |
| `/etc/thal/control` | internal | one-shot commands from `thl` |

**fstab options:** `defaults`, `ro`, `nosuid`, `nodev`, `noexec`, `sync`,
`remount`, `bind` become mount flags; other `key=value` options are passed as
mount data. Example:

```
/dev/sda2  none   swap    sw                    0 0
tmpfs      /tmp   tmpfs   defaults,nosuid,nodev 0 0
/dev/sdb1  /home  ext4    defaults,nosuid      0 2
```

## Service control

```sh
make tools
install -m 755 tools/ctl /sbin/ctl
for n in halt poweroff reboot shutdown; do ln -s ctl /sbin/$n; done
install -m 755 tools/thl /sbin/thl
```

* `thl ignite <name>` — start a stopped service;
* `thl halt <name>` — stop it (no respawn);
* `thl reignite <name>` — restart it;
* `thl status <name>` — print `up <pid>` or `down`.

`<name>` is the basename of the program for flat services, or the directory
name for `/etc/thal/svc/<name>`. Reversed argument order is accepted. Plain
`halt` (no `thl`) is the **system halt** command.

## Build and install

Installed binary needs no compiler, just `xxd` (like speck):

```sh
make                       # xxd -r -p thal.hex thal && chmod +x thal
make tools
sudo install -m 755 thal /sbin/thal
sudo install -m 755 tools/ctl tools/thl /sbin/
for n in halt poweroff reboot shutdown; do sudo ln -sf ctl /sbin/$n; done
sudo mkdir -p /etc/thal/svc /var/log/thal
printf '/sbin/getty 38400 tty1\n/sbin/sshd -D\n' | sudo tee /etc/thal/services
```

Regenerate from source (needs `nasm` + `python3`): `make hex`.

Add `init=/sbin/thal` to the kernel command line (`/etc/default/grub` +
`update-grub`). If you boot via an initramfs, either make thal `/init` and
list the real root in fstab, or let the initramfs `switch_root` into a root
filesystem that contains `/sbin/thal` and `/etc/thal`. thal does not do fsck,
module loading or networking — use `stage1` for that.

## Try it in QEMU

```sh
sh test/mkinitramfs.sh
sh test/runqemu.sh
```

The demo boots, runs `stage1`, mounts fstab entries, starts flat services and
a `/etc/thal/svc/heart` service, then a self-test prints:

```
T1 status: up 143
T2 status: down
T3 status: up 158
T4 loglines: 6
stage3: shutdown script ran
reboot: Power down
```

For interactive use, remove `@/sbin/testctl` from the demo services file and
type `thl status heart`, `thl halt heart`, `thl ignite heart`, `poweroff` in
the guest shell.

## Design notes

* One `ET_EXEC` image, one RWX `PT_LOAD` at `0x400000`, entry `0x400078`
  (right after the 120-byte HEX header); no section headers or relocations.
* `ORG 0x400078` makes labels equal `0x400000 + file_offset`.
* `p_filesz == p_memsz`; state lives in the file, stack comes from the kernel.
* Syscalls use `syscall` directly; `rcx` and `r11` are clobbered by it, so
  long-lived indices use `rbx`/`rbp`/`r14`.
* Reboot magic: `(0xfee1dead, 0x28121969, CMD, NULL)` with `CMD` =
  `0x01234567` (restart), `0x4321fedc` (power off), `0xcdef0123` (halt).

## Limits

100 services × 8 args, 8 KiB service config, 2 KiB fstab, no dependency
ordering, no built-in log rotation. Deliberately minimal. Raising the cap
further is a one-line `%define MAX_SVC` change followed by `make hex`.
