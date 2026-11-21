# thal — Time-Consuming Headache and L 

`thal` is a tiny **PID 1** for x86-64 Linux: a runit-style service supervisor
with no libc, no shell scripts and no runtime dependencies. The whole machine
image is **7,895 bytes**, including the ELF headers.

> This project is extremely stupid. I want this to be like runit later, but rn
> It's nothing more than a toy. 

It is built as a **hybrid** of two source forms:

| file | what it is |
| ---- | ---------- |
| `hex/elf64.hex` | hand-written **raw HEX**: ELF64 header + one `PT_LOAD` program header (with `@FILESZ@`/`@MEMSZ@` slots), exactly the style of [`../speck/speck.hex`](../speck/speck.hex) |
| `thal.asm` | freestanding NASM assembly; the syscall layer also contains hand-encoded raw HEX blobs (`syscall; ret`, the `rt_sigreturn` trampoline) |
| `build.py` | glues them together into `thal.hex`, a complete speck-style hex image |
| `thal.hex` | the finished executable image, 64 hex chars (32 bytes) per line |
| `thal` | decoded by `make` with nothing but `xxd` |

## What it does

At boot (`init=/sbin/thal` on the kernel command line):

1. installs `rt_sigaction` handlers for **SIGINT → reboot**, **SIGTERM → poweroff**,
   **SIGUSR1 → halt** (the same convention runit uses for its control signals);
2. creates `/proc`, `/sys`, `/dev`, `/dev/pts`, `/dev/shm`, `/run`, `/tmp`,
   `/etc/thal` with `mkdir`;
3. `mknod`s the essential device nodes (`/dev/console`, `null`, `zero`, `full`,
   `random`, `tty`, `ptmx`, `ttyS0`, `hvc0`);
4. mounts `proc`, `sysfs`, `devtmpfs`, `devpts`, and tmpfs on `/dev/shm`, `/run`,
   `/tmp` (errors are ignored, so it also runs on minimal kernels);
5. sets the hostname to `thal`;
6. makes `/dev/fd`, `/dev/stdin`, `/dev/stdout`, `/dev/stderr` symlinks and
   duplicates `/dev/console` onto fds 0, 1 and 2;
7. reads `/etc/thal/services`, `fork`s + `execve`s every entry, then loops on
   `wait4(-1, …)`: zombies are reaped and a dead service is **respawned after
   one second**. On shutdown it sends SIGTERM, then SIGKILL, then calls
   `reboot(2)` with the right magic.

If run as a normal process (not PID 1), a shutdown request just prints a
message and exits — it will never reboot your host by accident.

## Service configuration

`/etc/thal/services` is whitespace-separated, one service per line, `#`
starts a comment. Each line becomes `argv` for `execve` (the first word is the
program). Up to **16 services**, **8 arguments** each:

```
# /etc/thal/services
/sbin/svc                       # toy heartbeat service
/bin/sh                         # interactive console shell
/bin/sh -c echo hello           # arguments are supported too
```

## Build

The committed `thal.hex` is the source of the installed binary, so building
needs no compiler — just `xxd` (same as speck):

```sh
make                 # xxd -r -p thal.hex thal && chmod +x thal
make size
```

To regenerate the hex image from the hybrid sources you need `nasm` and
`python3`:

```sh
make hex             # runs build.py: nasm -f bin thal.asm + raw hex header
```

## Install

Copy `thal` to `/sbin/thal` and add `init=/sbin/thal` to your kernel command
line. Create `/etc/thal/services` as shown above.

## Test in QEMU

`test/mkinitramfs.sh` builds a small initramfs (thal, a static assembly toy
service that prints its PID and exits, and a BusyBox shell). Then boot it:

```sh
test/mkinitramfs.sh
test/runqemu.sh
# in the guest shell:
#   mount          # see all the filesystems thal mounted
#   kill -INT 1    # reboot
#   kill -TERM 1   # power off
#   kill -USR1 1   # halt
```

You can also drive it non-interactively:

```sh
(sleep 10; echo 'kill -INT 1') | test/runqemu.sh
```

## Design notes

* One `ET_EXEC` image, one RWX `PT_LOAD` mapped at `0x400000`; entry point
  `0x400078`, which is exactly the first byte after the 120-byte HEX header.
  There are no section headers and no relocations.
* Assembly uses `ORG 0x400078`, so every label address equals
  `0x400000 + file_offset` — the same mapping the ELF program header sets up.
* `p_filesz == p_memsz`: all state (service table, 4 KiB config buffer, argument
  arrays) lives in the file; the stack is supplied by the kernel.
* Syscalls are issued directly (`syscall`); the 4th and 5th arguments use `r10`
  and `r8`. `rt_sigaction` uses a 32-byte `kernel_sigaction` with
  `SA_RESTORER` pointing at the raw-HEX `rt_sigreturn` stub.
* Reboot magic: `(0xfee1dead, 0x28121969, CMD, NULL)` with `CMD` =
  `0x01234567` (restart), `0x4321fedc` (power off) or `0xcdef0123` (halt).

## Limits

16 services × 8 args, 4 KiB of config text, no dependency ordering, no
service pipelines or logging. It is deliberately minimal — just enough init
to bring up a machine and keep a handful of processes alive.


