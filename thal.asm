; thal.asm - an extremely minimalist PID 1 / service supervisor
; ===========================================================================
; x86-64 Linux, no libc, no runtime dependencies.  Writes the syscall layer
; itself; the whole filesystem image is built by build.py from this source
; plus the hand-written raw HEX header in hex/elf64.hex.
;
; Like runit, thal:
;   * brings up /proc, /sys, /dev, /dev/pts, tmpfs mounts,
;   * reads /etc/thal/services (whitespace separated argv, '#' = comment),
;   * forks and execve()s every service,
;   * reaps children and respawns a dead service after one second,
;   * reacts to SIGINT -> reboot, SIGTERM -> poweroff, SIGUSR1 -> halt.
;
; Build: python3 build.py     Install: xxd -r -p thal.hex thal && chmod +x thal
; ===========================================================================

BITS 64
ORG 0x400078                    ; code starts at file offset 0x78

; ---- syscall numbers -------------------------------------------------------
%define SYS_read         0
%define SYS_write        1
%define SYS_open         2
%define SYS_close        3
%define SYS_rt_sigaction 13
%define SYS_dup2         33
%define SYS_nanosleep    35
%define SYS_getpid       39
%define SYS_fork         57
%define SYS_execve       59
%define SYS_exit         60
%define SYS_wait4        61
%define SYS_kill         62
%define SYS_mkdir        83
%define SYS_symlink      88
%define SYS_mknod        133
%define SYS_sync         162
%define SYS_mount        165
%define SYS_reboot       169
%define SYS_sethostname  170

; ---- constants -------------------------------------------------------------
%define SIGINT       2
%define SIGUSR1     10
%define SIGTERM     15
%define SIGKILL      9
%define SA_RESTORER  0x04000000
%define EINTR       -4
%define O_RDWR       2
%define MS_NOSUID    2
%define MS_NODEV     4
%define DEVMODE      0x21b6          ; 0666 | S_IFCHR
%define MAX_SVC     16
%define MAX_ARG      8
%define ARG_STRIDE   (MAX_ARG*8)     ; bytes per service's argv array
%define SHUT_REBOOT  1
%define SHUT_POWEROFF 2
%define SHUT_HALT    3

section .text
global _start

_start:
    call setup_signals              ; do this first: shutdown must always work

    call make_dirs
    call make_nodes
    call mount_base                 ; proc, sysfs, devtmpfs
    call make_dirs                  ; recreate /dev/pts + /dev/shm in devtmpfs
    call make_links                 ; /dev/fd, /dev/stdin... (proc is mounted now)
    call mount_rest                 ; devpts, shm, /run, /tmp

    ; hostname
    mov eax, SYS_sethostname
    lea rdi, [hostname]
    mov esi, 4
    syscall

    call setup_console
    lea rsi, [banner]
    call puts

    call load_services

    ; spawn every configured service once
    mov r13, [svc_cnt]
    test r13, r13
    jz .supervise
    xor r14, r14
.spawn_all:
    cmp r14, r13
    jae .supervise
    mov rax, [svc_argv + r14*8]
    mov r12, rax                    ; argv for spawn_service (and its child)
    mov rbx, rax
    lea rsi, [s_starting]
    call puts
    mov rsi, [rbx]
    call puts
    lea rsi, [newline]
    call puts
    call spawn_service
    mov [svc_pid + r14*8], rax
    inc r14
    jmp .spawn_all

; ---------------------------------------------------------------------------
; supervise: wait4() until a service dies or a signal arrives
; ---------------------------------------------------------------------------
.supervise:
    cmp byte [shutdown_mode], 0
    jne .shutdown

    mov edi, -1                     ; wait for any child
    lea rsi, [wait_status]
    xor edx, edx
    xor r10d, r10d
    mov eax, SYS_wait4
    syscall

    cmp rax, EINTR
    je .supervise                   ; signal handler already set the flag
    test rax, rax
    jle .idle

    mov r15, rax                    ; exited pid - look it up
    xor r14, r14
.find:
    cmp r14, [svc_cnt]
    jae .supervise
    cmp r15, [svc_pid + r14*8]
    je .respawn
    inc r14
    jmp .find

.respawn:
    call sleep_1s                   ; don't spin on a broken service
    mov r12, [svc_argv + r14*8]
    call spawn_service
    mov [svc_pid + r14*8], rax
    jmp .supervise

.idle:
    call sleep_1s
    jmp .supervise

; ---------------------------------------------------------------------------
; shutdown: stop children, then reboot / power off / halt
; ---------------------------------------------------------------------------
.shutdown:
    xor r14, r14
.term_loop:
    cmp r14, [svc_cnt]
    jae .term_done
    mov rdi, [svc_pid + r14*8]
    test rdi, rdi
    jz .term_next
    mov esi, SIGTERM
    mov eax, SYS_kill
    syscall
.term_next:
    inc r14
    jmp .term_loop
.term_done:
    call sleep_1s

    xor r14, r14
.kill_loop:
    cmp r14, [svc_cnt]
    jae .kill_done
    mov rdi, [svc_pid + r14*8]
    test rdi, rdi
    jz .kill_next
    mov esi, SIGKILL
    mov eax, SYS_kill
    syscall
.kill_next:
    inc r14
    jmp .kill_loop
.kill_done:

    movzx eax, byte [shutdown_mode]
    cmp eax, SHUT_REBOOT
    je .act_reboot
    cmp eax, SHUT_POWEROFF
    je .act_poweroff
    mov edx, 0xcdef0123             ; RB_HALT_SYSTEM
    jmp .act_common
.act_reboot:
    mov edx, 0x01234567             ; RB_AUTOBOOT
    jmp .act_common
.act_poweroff:
    mov edx, 0x4321fedc             ; RB_POWER_OFF
.act_common:
    mov eax, SYS_getpid
    syscall
    cmp rax, 1
    jne .not_pid1                   ; never reboot the host during local tests

    mov eax, SYS_sync
    syscall
    mov edi, 0xfee1dead             ; LINUX_REBOOT_MAGIC1
    mov esi, 0x28121969             ; LINUX_REBOOT_MAGIC2
    xor r10d, r10d                  ; arg = NULL (4th syscall arg is r10)
    mov eax, SYS_reboot
    syscall
.spin:
    mov eax, 34                     ; pause(); if reboot failed just wait
    syscall
    jmp .spin

.not_pid1:
    lea rsi, [s_not_pid1]
    call puts
    xor edi, edi
    mov eax, SYS_exit
    syscall

; ===========================================================================
; raw HEX blobs - hand encoded machine code, no assembler mnemonics
; ===========================================================================
; === raw HEX: int 0x80-style syscall stub (syscall ; ret) ===
syscall_ret:
    db 0x0f, 0x05, 0xc3
; === end raw HEX ===

; === raw HEX: rt_sigreturn trampoline (mov eax,15 ; syscall) ===
sig_restorer:
    db 0xb8, 0x0f, 0x00, 0x00, 0x00
    db 0x0f, 0x05
; === end raw HEX ===

; ===========================================================================
; signal handling
; ===========================================================================
sig_handler:
    cmp edi, SIGINT
    je .reboot
    cmp edi, SIGTERM
    je .poweroff
    cmp edi, SIGUSR1
    je .halt
    ret
.reboot:
    mov byte [shutdown_mode], SHUT_REBOOT
    ret
.poweroff:
    mov byte [shutdown_mode], SHUT_POWEROFF
    ret
.halt:
    mov byte [shutdown_mode], SHUT_HALT
    ret

setup_signals:
    ; struct kernel_sigaction { handler, flags, restorer, mask[8] }
    sub rsp, 32
    mov qword [rsp],      sig_handler
    mov qword [rsp+8],    SA_RESTORER
    mov qword [rsp+16],   sig_restorer
    mov qword [rsp+24],   0
    mov ebx, 3
    lea r12, [sig_nums]
.sig_loop:
    movzx edi, byte [r12]
    mov eax, SYS_rt_sigaction
    mov rsi, rsp
    xor edx, edx                    ; no old action
    mov r10d, 8                     ; sigsetsize on x86-64
    syscall
    inc r12
    dec ebx
    jnz .sig_loop
    add rsp, 32
    ret

; ===========================================================================
; small helpers
; ===========================================================================
; rsi = NUL-terminated string -> stdout
; preserves rbx (the caller keeps the argv pointer there)
puts:
    xor eax, eax
.len:
    cmp byte [rsi+rax], 0
    je .do
    inc rax
    jmp .len
.do:
    mov edi, 1
    mov rdx, rax                ; length
    mov eax, SYS_write
    call syscall_ret
    ret

; rax = unsigned number -> stderr (used for execve errno)
putnum:
    sub rsp, 16
    lea r8, [rsp+11]
    mov byte [r8], 10
    mov ecx, 10
.loop:
    xor edx, edx
    div ecx
    add dl, '0'
    dec r8
    mov [r8], dl
    test eax, eax
    jnz .loop
    mov eax, SYS_write
    mov edi, 2
    lea rsi, [rsp+11]
    sub rsi, r8
    mov rdx, rsi
    mov rsi, r8
    syscall
    add rsp, 16
    ret

sleep_1s:
    mov qword [timespec], 1
    mov qword [timespec+8], 0
    mov eax, SYS_nanosleep
    lea rdi, [timespec]
    xor esi, esi
    syscall
    ret

; rdi = path, esi = mode, edx = dev
mknod_call:
    mov eax, SYS_mknod
    syscall
    ret

; rdi = source, rsi = target, rdx = type, ecx = flags, r8 = data
mount_call:
    mov r10, rcx                    ; flags are the 4th syscall argument
    mov eax, SYS_mount
    syscall
    ret

make_dirs:
    lea r12, [dir_list]
.dir_next:
    cmp byte [r12], 0
    je .done
    mov rdi, r12
    mov esi, 0x1ed                  ; 0755
    mov eax, SYS_mkdir
    syscall
.skip:
    cmp byte [r12], 0
    je .after
    inc r12
    jmp .skip
.after:
    inc r12
    jmp .dir_next
.done:
    ret

make_nodes:
    lea rdi, [d_null]
    mov esi, DEVMODE
    mov edx, 0x0103                 ; 1,3
    call mknod_call
    lea rdi, [d_zero]
    mov esi, DEVMODE
    mov edx, 0x0105                 ; 1,5
    call mknod_call
    lea rdi, [d_full]
    mov esi, DEVMODE
    mov edx, 0x0107                 ; 1,7
    call mknod_call
    lea rdi, [d_random]
    mov esi, DEVMODE
    mov edx, 0x0108                 ; 1,8
    call mknod_call
    lea rdi, [d_console]
    mov esi, DEVMODE
    mov edx, 0x0501                 ; 5,1
    call mknod_call
    lea rdi, [d_tty]
    mov esi, DEVMODE
    mov edx, 0x0500                 ; 5,0
    call mknod_call
    lea rdi, [d_ptmx]
    mov esi, DEVMODE
    mov edx, 0x0502                 ; 5,2
    call mknod_call
    lea rdi, [d_ttyS0]
    mov esi, DEVMODE
    mov edx, 0x0440                 ; 4,64
    call mknod_call
    lea rdi, [d_hvc0]
    mov esi, DEVMODE
    mov edx, 0xe500                 ; 229,0
    call mknod_call
    ret

make_links:
    lea rdi, [l_procself]
    lea rsi, [l_fd]
    mov eax, SYS_symlink
    syscall
    lea rdi, [l_fd0]
    lea rsi, [l_stdin]
    mov eax, SYS_symlink
    syscall
    lea rdi, [l_fd1]
    lea rsi, [l_stdout]
    mov eax, SYS_symlink
    syscall
    lea rdi, [l_fd2]
    lea rsi, [l_stderr]
    mov eax, SYS_symlink
    syscall
    ret

mount_base:
    ; proc
    lea rdi, [fs_proc]
    lea rsi, [p_proc]
    lea rdx, [fs_proc]
    xor ecx, ecx
    xor r8d, r8d
    call mount_call
    ; sysfs
    lea rdi, [fs_sysfs]
    lea rsi, [p_sys]
    lea rdx, [fs_sysfs]
    xor ecx, ecx
    xor r8d, r8d
    call mount_call
    ; devtmpfs
    lea rdi, [fs_devtmpfs]
    lea rsi, [p_dev]
    lea rdx, [fs_devtmpfs]
    xor ecx, ecx
    xor r8d, r8d
    call mount_call
    ret

mount_rest:
    ; devpts
    lea rdi, [fs_devpts]
    lea rsi, [p_pts]
    lea rdx, [fs_devpts]
    xor ecx, ecx
    lea r8, [opt_devpts]
    call mount_call
    ; /dev/shm
    lea rdi, [fs_tmpfs]
    lea rsi, [p_shm]
    lea rdx, [fs_tmpfs]
    xor ecx, ecx
    lea r8, [opt_1777]
    call mount_call
    ; /run
    lea rdi, [fs_tmpfs]
    lea rsi, [p_run]
    lea rdx, [fs_tmpfs]
    mov ecx, MS_NOSUID | MS_NODEV
    lea r8, [opt_755]
    call mount_call
    ; /tmp
    lea rdi, [fs_tmpfs]
    lea rsi, [p_tmp]
    lea rdx, [fs_tmpfs]
    mov ecx, MS_NOSUID | MS_NODEV
    lea r8, [opt_1777]
    call mount_call
    ret

setup_console:
    mov eax, SYS_open
    lea rdi, [p_console]
    mov esi, O_RDWR
    xor edx, edx
    syscall
    test rax, rax
    js .done
    mov r12, rax
    xor esi, esi
    mov rdi, r12
    mov eax, SYS_dup2
    syscall
    mov esi, 1
    mov rdi, r12
    mov eax, SYS_dup2
    syscall
    mov esi, 2
    mov rdi, r12
    mov eax, SYS_dup2
    syscall
    cmp r12, 2
    jbe .done
    mov rdi, r12
    mov eax, SYS_close
    syscall
.done:
    ret

; ---------------------------------------------------------------------------
; config parser: fill svc_argv[] / svc_cnt from /etc/thal/services
; ---------------------------------------------------------------------------
load_services:
    mov eax, SYS_open
    lea rdi, [s_services]
    xor esi, esi                    ; O_RDONLY
    xor edx, edx
    syscall
    test rax, rax
    js .done
    mov r12, rax
    mov eax, SYS_read
    mov rdi, r12
    lea rsi, [svc_buf]
    mov edx, 4095
    syscall
    test rax, rax
    jle .close
    mov byte [svc_buf + rax], 0
    call parse_services
.close:
    mov rdi, r12
    mov eax, SYS_close
    syscall
.done:
    ret

parse_services:
    lea r8, [svc_buf]
    xor r9, r9                      ; service count
.next_token:
    mov al, [r8]
    test al, al
    jz .finish
    cmp al, 0x20
    jbe .skip_ws
    cmp al, '#'
    je .skip_comment
    cmp r9, MAX_SVC
    jae .finish
    lea r10, [r9*8]                  ; 8 pointers (64 bytes) per service
    shl r10, 3
    add r10, argvs
    mov [svc_argv + r9*8], r10
    xor r11, r11                    ; argc
.token:
    cmp r11, MAX_ARG-1
    jae .token_done
    mov [r10+r11*8], r8
    inc r11
.advance:
    mov al, [r8]
    test al, al
    jz .token_done
    cmp al, 0x20
    ja .advance_inc
    mov byte [r8], 0
    inc r8
    jmp .token_done
.advance_inc:
    inc r8
    jmp .advance
.token_done:
    mov qword [r10+r11*8], 0
    inc r9
    jmp .next_token
.skip_comment:
    cmp byte [r8], 0
    jz .finish
    cmp byte [r8], 10
    je .comment_end
    inc r8
    jmp .skip_comment
.comment_end:
    inc r8
    jmp .next_token
.skip_ws:
    inc r8
    jmp .next_token
.finish:
    mov [svc_cnt], r9
    ret

; ---------------------------------------------------------------------------
; fork + execve.  r12 = argv[]; the parent returns the pid in rax,
; the child never returns.  argv is passed in a register so a later
; spawn cannot race with a forked child that hasn't execve()d yet.
; ---------------------------------------------------------------------------
spawn_service:
    mov eax, SYS_fork
    syscall
    test rax, rax
    jnz .parent
    mov rdi, [r12]                  ; filename = argv[0]
    mov rsi, r12                    ; argv
    lea rdx, [environ]
    mov eax, SYS_execve
    syscall
    mov rbx, rax                ; save -errno
    lea rsi, [s_execfail]
    call puts
    mov eax, ebx
    neg eax
    call putnum
    lea rsi, [s_errtail]
    call puts
    mov edi, 127
    mov eax, SYS_exit
    syscall
.parent:
    ret

; ===========================================================================
; data
; ===========================================================================
section .data

banner:      db "thal 0.1.0 - tiny init for x86_64", 10, 0
s_starting:  db "thal: starting ", 0
s_execfail:  db "thal: execve failed (errno ", 0
s_errtail:   db ")", 10, 0
s_not_pid1:  db "thal: shutdown requested (not PID 1, exiting)", 10, 0
s_services:  db "/etc/thal/services", 0
newline:     db 10, 0
hostname:    db "thal", 0

sig_nums:    db SIGINT, SIGTERM, SIGUSR1

dir_list:    db "/proc", 0
             db "/sys", 0
             db "/dev", 0
             db "/dev/pts", 0
             db "/dev/shm", 0
             db "/run", 0
             db "/tmp", 0
             db "/etc/thal", 0
             db 0

fs_proc:     db "proc", 0
fs_sysfs:    db "sysfs", 0
fs_devtmpfs: db "devtmpfs", 0
fs_devpts:   db "devpts", 0
fs_tmpfs:    db "tmpfs", 0
p_proc:      db "/proc", 0
p_sys:       db "/sys", 0
p_dev:       db "/dev", 0
p_pts:       db "/dev/pts", 0
p_shm:       db "/dev/shm", 0
p_run:       db "/run", 0
p_tmp:       db "/tmp", 0
p_console:   db "/dev/console", 0
opt_devpts:  db "gid=5,mode=620", 0
opt_1777:    db "mode=1777", 0
opt_755:     db "mode=755", 0

d_null:      db "/dev/null", 0
d_zero:      db "/dev/zero", 0
d_full:      db "/dev/full", 0
d_random:    db "/dev/random", 0
d_console:   db "/dev/console", 0
d_tty:       db "/dev/tty", 0
d_ptmx:      db "/dev/ptmx", 0
d_ttyS0:     db "/dev/ttyS0", 0
d_hvc0:      db "/dev/hvc0", 0
l_procself:  db "/proc/self/fd", 0
l_fd:        db "/dev/fd", 0
l_fd0:       db "/dev/fd/0", 0
l_fd1:       db "/dev/fd/1", 0
l_fd2:       db "/dev/fd/2", 0
l_stdin:     db "/dev/stdin", 0
l_stdout:    db "/dev/stdout", 0
l_stderr:    db "/dev/stderr", 0

env_path:    db "PATH=/sbin:/bin:/usr/sbin:/usr/bin", 0
environ:     dq env_path
             dq 0

; state (file-backed, no .bss section needed)
shutdown_mode: db 0
svc_cnt:       dq 0
wait_status:   dq 0
timespec:      dq 1, 0
svc_argv:      times MAX_SVC dq 0
svc_pid:       times MAX_SVC dq 0
argvs:         times MAX_SVC*MAX_ARG dq 0
svc_buf:       times 4096 db 0
