; thal.asm - extremely minimalist PID 1 / service supervisor for x86-64 Linux
; ===========================================================================
; x86-64 Linux, no libc, no runtime dependencies.  Hybrid source: readable
; NASM assembly + hand-encoded raw HEX blobs; the ELF header itself is written
; in raw HEX in hex/elf64.hex.  Build with build.py (nasm + python3).
;
; Boot flow (runit-inspired, still tiny):
;   1. virtual filesystems, device nodes, symlinks
;   2. /etc/thal/fstab mounts + /etc/hostname
;   3. console setup
;   4. /etc/thal/stage1 (one-shot boot script), waited for
;   5. /etc/thal/services -> fork + execve, supervise with wait4, respawn
;   6. signals: SIGINT -> reboot, SIGTERM -> poweroff, SIGUSR1 -> halt
;   7. /etc/thal/stage3 (one-shot shutdown script), waited for, then reboot
;
; Build: python3 build.py     Install: xxd -r -p thal.hex thal && chmod +x thal
; ===========================================================================

BITS 64
ORG 0x400078                    ; code starts at file offset 0x78

; ---- syscall numbers -------------------------------------------------------
%define SYS_read          0
%define SYS_write         1
%define SYS_open          2
%define SYS_close         3
%define SYS_lseek         8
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
%define SYS_mknod       133
%define SYS_sync        162
%define SYS_mount       165
%define SYS_reboot      169
%define SYS_sethostname 170
%define SYS_setsid     112
%define SYS_getdents64 217
%define DT_DIR          4
%define O_APPEND      0x400

; ---- constants -------------------------------------------------------------
%define SIGINT        2
%define SIGUSR1      10
%define SIGTERM      15
%define SIGKILL       9
%define SA_RESTORER   0x04000000
%define EINTR        -4
%define O_RDWR        2
%define O_WRONLY      1
%define O_CREAT       0x40
%define O_TRUNC       0x200
%define MS_RDONLY     1
%define MS_NOSUID     2
%define MS_NODEV      4
%define MS_NOEXEC     8
%define MS_SYNC       0x10
%define MS_REMOUNT    0x20
%define MS_BIND       0x1000
%define DEVMODE       0x21b6          ; 0666 | S_IFCHR
%define MAX_SVC      16
%define MAX_ARG       8
%define SHUT_REBOOT   1
%define SHUT_POWEROFF 2
%define SHUT_HALT     3

section .text
global _start

_start:
    call setup_signals              ; do this first: shutdown must always work

    call make_dirs
    call make_nodes
    call mount_base                 ; proc, sysfs, devtmpfs
    call make_dirs                  ; recreate /dev/pts + /dev/shm in devtmpfs
    call make_links                 ; /dev/fd, /dev/stdin... (proc is mounted now)
    call mount_fstab                ; /etc/thal/fstab (real hardware)
    call make_dirs                  ; re-create /run/thal inside the tmpfs on /run
    call read_hostname              ; /etc/hostname, fallback "thal"

    call setup_console
    lea rsi, [banner]
    call puts

    call run_stage1                 ; boot script (may be absent)

    call load_services
    call scan_svcdir                ; also scan /etc/thal/svc/*/run (runit-style)

    ; spawn every configured service once
    mov r13, [svc_cnt]
    test r13, r13
    jz .supervise
    xor r14, r14
.spawn_all:
    cmp r14, r13
    jae .supervise
    cmp byte [svc_down+r14], 0
    jne .skip_spawn
    mov rax, [svc_argv + r14*8]
    mov r12, rax                    ; argv for spawn_service (and its child)
    mov rbx, rax                    ; argv for the "starting" message
    mov rax, [svc_name + r14*8]
    mov [spawn_name], rax
    lea rsi, [s_starting]
    call puts
    mov rsi, [rbx]
    call puts
    lea rsi, [newline]
    call puts
    mov al, [svc_nolog+r14]
    mov [spawn_nolog], al
    call spawn_service
    mov [svc_pid + r14*8], rax
.skip_spawn:
    inc r14
    jmp .spawn_all

; ---------------------------------------------------------------------------
; supervise: process thl commands, wait4() until a service dies or a signal
; ---------------------------------------------------------------------------
.supervise:
    cmp byte [shutdown_mode], 0
    jne .shutdown
    call check_control              ; one-shot commands from the thl tool

    ; WNOHANG: never block here, otherwise `thl` commands would be ignored
    ; whenever all services are alive and none exits.
    mov edi, -1                     ; wait for any child
    lea rsi, [wait_status]
    mov edx, 1                      ; WNOHANG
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
    cmp byte [svc_down+r14], 0      ; thl halt: deliberately stopped
    jne .supervise
    call sleep_1s                   ; don't spin on a broken service
    mov r12, [svc_argv + r14*8]
    mov rax, [svc_name + r14*8]
    mov [spawn_name], rax
    mov al, [svc_nolog+r14]
    mov [spawn_nolog], al
    call spawn_service
    mov [svc_pid + r14*8], rax
    jmp .supervise

.idle:
    call sleep_1s
    jmp .supervise

; ---------------------------------------------------------------------------
; shutdown: stop children, run stage3, then reboot / poweroff / halt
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
    call kill_pg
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
    call kill_pg
.kill_next:
    inc r14
    jmp .kill_loop
.kill_done:

    lea rdi, [script3]
    lea r14, [script_argv3]
    call run_script                 ; shutdown script, waited for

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
; === raw HEX: syscall ; ret ===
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
    xor edx, edx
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
; rsi = NUL-terminated string -> stdout; preserves rbx and r12
puts:
    xor eax, eax
.len:
    cmp byte [rsi+rax], 0
    je .do
    inc rax
    jmp .len
.do:
    mov edi, 1
    mov rdx, rax                    ; length
    mov eax, SYS_write
    call syscall_ret
    ret

; rax = unsigned number -> stderr (execve errno)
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

; rsi, rdi = NUL-terminated strings; eax = 1 if equal
streq:
.loop:
    mov al, [rsi]
    cmp al, [rdi]
    jne .false
    test al, al
    jz .true
    inc rsi
    inc rdi
    jmp .loop
.true:
    mov eax, 1
    ret
.false:
    xor eax, eax
    ret

; rsi = source, rdi = destination; leaves rdi on the NUL so it can be appended to
strcpy:
.loop:
    mov al, [rsi]
    mov [rdi], al
    inc rsi
    inc rdi
    test al, al
    jnz .loop
    dec rdi
    ret

; rax = unsigned number, rdi = output buffer; returns rax = length
num_to_buf:
    lea r10, [num_tmp+11]
    mov ecx, 10
.loop:
    xor edx, edx
    div ecx
    add dl, '0'
    dec r10
    mov [r10], dl
    test eax, eax
    jnz .loop
    lea r11, [num_tmp+11]
    sub r11, r10                ; length
    mov r9, r11
.copy:
    mov dl, [r10]
    mov [rdi], dl
    inc r10
    inc rdi
    dec r9
    jnz .copy
    mov rax, r11
    ret

; rdi = pid, esi = signal -> kill process group (-pid)
kill_pg:
    neg rdi
    mov eax, SYS_kill
    syscall
    ret

; rax = service name -> build /var/log/thal/<name>.log in log_path
set_log_path:
    push rax                        ; strcpy clobbers al
    lea rdi, [log_path]
    lea rsi, [log_prefix]
    call strcpy
    pop rsi
    call strcpy
    lea rsi, [log_suffix]
    call strcpy
    ret

; rax = service name -> build /run/thal/<name>.status in status_path
set_status_path:
    push rax
    lea rdi, [status_path]
    lea rsi, [status_prefix]
    call strcpy
    pop rsi
    call strcpy
    lea rsi, [status_suffix]
    call strcpy
    ret

; rbp = service index -> write "up <pid>\n" or "down\n" to status file
write_status:
    mov rax, [svc_name+rbp*8]
    call set_status_path
    mov eax, SYS_open
    lea rdi, [status_path]
    mov esi, O_WRONLY | O_CREAT | O_TRUNC
    mov edx, 0x1a4              ; 0644
    syscall
    test rax, rax
    js .done
    mov r12, rax
    lea r8, [status_buf]            ; end pointer
    cmp byte [svc_down+rbp], 0
    jne .down
    mov byte [r8], 'u'
    mov byte [r8+1], 'p'
    mov byte [r8+2], ' '
    add r8, 3
    lea rdi, [r8]
    mov rax, [svc_pid+rbp*8]
    call num_to_buf                 ; rax = length, r8 preserved
    add r8, rax
    mov byte [r8], 10
    inc r8
    jmp .write
.down:
    mov byte [r8], 'd'
    mov byte [r8+1], 'o'
    mov byte [r8+2], 'w'
    mov byte [r8+3], 'n'
    mov byte [r8+4], 10
    add r8, 5
.write:
    mov eax, SYS_write
    mov rdi, r12
    lea rsi, [status_buf]
    mov rdx, r8
    sub rdx, rsi
    syscall
    mov rdi, r12
    mov eax, SYS_close
    syscall
.done:
    ret

; scan /etc/thal/svc/<name>/run and append to the service table
scan_svcdir:
    mov eax, SYS_open
    lea rdi, [svcdir_path]
    xor esi, esi
    xor edx, edx
    syscall
    test rax, rax
    js .done
    mov r12, rax
.read:
    mov eax, SYS_getdents64
    mov rdi, r12
    lea rsi, [svcdir_buf]
    mov edx, 4096
    syscall
    test rax, rax
    jle .close
    mov r13, rax                    ; bytes returned
    xor r14d, r14d                  ; offset in buffer
.entry:
    cmp r14, r13
    jae .read
    lea r15, [svcdir_buf+r14]
    cmp byte [r15+18], DT_DIR       ; struct linux_dirent64.d_type
    jne .next
    cmp byte [r15+19], '.'          ; skip "." and ".."
    je .next
    mov rax, [svc_cnt]
    cmp rax, MAX_SVC
    jae .close
    mov rcx, rax                    ; service index
    mov rbx, rcx                    ; syscalls clobber rcx - keep index in rbx
    lea r10, [svc_paths]            ; room for MAX_SVC paths of 128 bytes
    mov rdx, rcx
    shl rdx, 7                      ; 128 bytes per path
    add r10, rdx
    mov rdi, r10
    lea rsi, [svcdir_prefix]
    call strcpy
    lea rsi, [r15+19]
    call strcpy
    lea rsi, [svcdir_suffix]
    call strcpy
    ; only register directories that actually contain a "run" file
    mov eax, SYS_open
    mov rdi, r10
    xor esi, esi
    xor edx, edx
    syscall
    test rax, rax
    js .next
    mov rdi, rax
    mov eax, SYS_close
    syscall
    lea r11, [rbx*8]
    shl r11, 3
    add r11, argvs
    mov [svc_argv+rbx*8], r11
    mov [r11], r10                  ; argv[0] = <dir>/<name>/run
    mov qword [r11+8], 0            ; argv[1] = NULL
    lea rax, [r15+19]
    mov [svc_name+rbx*8], rax       ; service name = directory name
    ; a "nolog" file in the service directory disables log capture
    lea rdi, [nolog_path]
    lea rsi, [svcdir_prefix]
    call strcpy
    lea rsi, [r15+19]
    call strcpy
    lea rsi, [nolog_suffix]
    call strcpy
    mov eax, SYS_open
    lea rdi, [nolog_path]
    xor esi, esi
    xor edx, edx
    syscall
    test rax, rax
    js .no_nolog
    mov byte [svc_nolog+rbx], 1
    mov rdi, rax
    mov eax, SYS_close
    syscall
.no_nolog:
    inc qword [svc_cnt]
.next:
    movzx rdx, word [r15+16]        ; d_reclen
    add r14, rdx
    jmp .entry
.close:
    mov rdi, r12
    mov eax, SYS_close
    syscall
.done:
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
    ; common block devices (devtmpfs normally creates these for us)
    lea rdi, [d_sda]
    mov esi, DEVMODE
    mov edx, 0x0800                 ; 8,0
    call mknod_call
    lea rdi, [d_sda1]
    mov esi, DEVMODE
    mov edx, 0x0801                 ; 8,1
    call mknod_call
    lea rdi, [d_vda]
    mov esi, DEVMODE
    mov edx, 0xfd00                 ; 253,0
    call mknod_call
    lea rdi, [d_vda1]
    mov esi, DEVMODE
    mov edx, 0xfd01                 ; 253,1
    call mknod_call
    lea rdi, [d_nvme]
    mov esi, DEVMODE
    mov edx, 0x10300                ; major 259 (0x103), minor 0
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
    lea rdi, [fs_proc]
    lea rsi, [p_proc]
    lea rdx, [fs_proc]
    xor ecx, ecx
    xor r8d, r8d
    call mount_call
    lea rdi, [fs_sysfs]
    lea rsi, [p_sys]
    lea rdx, [fs_sysfs]
    xor ecx, ecx
    xor r8d, r8d
    call mount_call
    lea rdi, [fs_devtmpfs]
    lea rsi, [p_dev]
    lea rdx, [fs_devtmpfs]
    xor ecx, ecx
    xor r8d, r8d
    call mount_call
    ret

mount_rest:
    lea rdi, [fs_devpts]
    lea rsi, [p_pts]
    lea rdx, [fs_devpts]
    xor ecx, ecx
    lea r8, [opt_devpts]
    call mount_call
    lea rdi, [fs_tmpfs]
    lea rsi, [p_shm]
    lea rdx, [fs_tmpfs]
    xor ecx, ecx
    lea r8, [opt_1777]
    call mount_call
    lea rdi, [fs_tmpfs]
    lea rsi, [p_run]
    lea rdx, [fs_tmpfs]
    mov ecx, MS_NOSUID | MS_NODEV
    lea r8, [opt_755]
    call mount_call
    lea rdi, [fs_tmpfs]
    lea rsi, [p_tmp]
    lea rdx, [fs_tmpfs]
    mov ecx, MS_NOSUID | MS_NODEV
    lea r8, [opt_1777]
    call mount_call
    ret

; ---------------------------------------------------------------------------
; /etc/thal/fstab: "device mountpoint fstype options [dump] [pass]"
; Recognised options: defaults, ro, nosuid, nodev, noexec, sync, remount,
; bind.  Others containing '=' are passed as mount data (e.g. mode=1777).
; ---------------------------------------------------------------------------
mount_fstab:
    mov eax, SYS_open
    lea rdi, [fstab_path]
    xor esi, esi
    xor edx, edx
    syscall
    test rax, rax
    js .skip_rest               ; no fstab: still need the standard tmpfs
    mov r12, rax
    mov eax, SYS_read
    mov rdi, r12
    lea rsi, [fstab_buf]
    mov edx, 2047
    syscall
    test rax, rax
    jle .close_fstab
    mov byte [fstab_buf+rax], 0
    call parse_fstab
.close_fstab:
    mov rdi, r12
    mov eax, SYS_close
    syscall
.skip_rest:
    call mount_rest
    ret

parse_fstab:
    lea r14, [fstab_buf]
.next_line:
    ; copy one line into line_buf (so field delimiters can be NUL'd safely)
    lea r13, [line_buf]
    xor r12d, r12d                  ; line length
.copy_line:
    cmp byte [r14], 0
    je .done
    mov al, [r14]
    cmp al, 10
    je .line_end
    cmp al, 13
    je .line_end
    inc r14
    mov [r13+r12], al
    inc r12
    cmp r12d, 255
    jb .copy_line
.line_end:
    cmp byte [r14], 13              ; swallow CR / LF
    jne .skip_lf
    inc r14
.skip_lf:
    cmp byte [r14], 10
    jne .line_ready
    inc r14
.line_ready:
    mov byte [r13+r12], 0
    mov al, [r13]
    test al, al
    jz .next_line                   ; blank line
    cmp al, '#'
    je .next_line                   ; comment
    ; tokenize into fields[]: device, mountpoint, fstype, options
    lea r9, [fields]
    xor r10d, r10d
    mov r8, r13
.tok:
    mov al, [r8]
    cmp al, ' '
    je .tws
    cmp al, 9
    je .tws
    jmp .tstart
.tws:
    inc r8
    jmp .tok
.tstart:
    test al, al
    jz .have_fields
    cmp r10d, 4
    jae .have_fields
    mov [r9+r10*8], r8
    inc r10
.tadv:
    mov al, [r8]
    test al, al
    jz .have_fields
    cmp al, ' '
    je .tdelim
    cmp al, 9
    je .tdelim
    inc r8
    jmp .tadv
.tdelim:
    mov byte [r8], 0
    inc r8
    jmp .tok
.have_fields:
    cmp r10d, 4
    jb .next_line
    mov rsi, [fields+16]            ; fstype
    lea rdi, [fs_swap]
    call streq
    test eax, eax
    jnz .next_line                  ; skip swap
    mov rsi, [fields+24]            ; options
    call parse_opts                 ; -> ecx flags, r8 data
    mov rdi, [fields]               ; device
    mov rsi, [fields+8]             ; mountpoint
    mov rdx, [fields+16]            ; fstype
    call mount_call
    jmp .next_line
.done:
    ret

; rsi = options string; returns ecx = flag bits, r8 = cleaned data string
parse_opts:
    xor ecx, ecx
    lea r9, [fstab_data]
    xor r10d, r10d                  ; data length
.po_loop:
    cmp byte [rsi], 0
    jz .po_done
    mov r14, rsi                    ; token start (r11 will scan to the delimiter)
    mov r11, rsi
.po_scan:
    cmp byte [r11], 0
    je .po_token
    cmp byte [r11], ','
    je .po_token
    inc r11
    jmp .po_scan
.po_token:
    mov al, [r11]
    mov rbp, rax                    ; save delimiter (streq clobbers al)
    mov byte [r11], 0               ; temporary NUL
    ; look option up in table
    lea r13, [opt_table]
.opt_loop:
    mov rax, [r13]
    test rax, rax
    jz .opt_unknown
    mov rsi, r14                    ; token start, not the delimiter
    mov rdi, rax
    call streq
    test eax, eax
    jnz .opt_known
    add r13, 16
    jmp .opt_loop
.opt_known:
    or ecx, [r13+8]
    jmp .opt_next
.opt_unknown:
    ; options with '=' are filesystem data
    mov rax, r14
.has_eq:
    cmp byte [rax], 0
    je .opt_next
    cmp byte [rax], '='
    je .append_data
    inc rax
    jmp .has_eq
.append_data:
    mov rax, r14
.copy_data:
    mov dl, [rax]
    test dl, dl
    jz .copy_done
    mov [r9+r10], dl
    inc r10
    inc rax
    jmp .copy_data
.copy_done:
    mov byte [r9+r10], ','
    inc r10
.opt_next:
    mov byte [r11], bpl             ; restore delimiter
    cmp bpl, 0
    je .po_done
    lea rsi, [r11+1]
    jmp .po_loop
.po_done:
    ; strip trailing comma and NUL-terminate
    cmp r10d, 0
    je .po_ret
    cmp byte [r9+r10-1], ','
    jne .po_nocomma
    dec r10
.po_nocomma:
    mov byte [r9+r10], 0
.po_ret:
    lea r8, [fstab_data]
    ret

; ---------------------------------------------------------------------------
; hostname
; ---------------------------------------------------------------------------
read_hostname:
    mov eax, SYS_open
    lea rdi, [hostname_path]
    xor esi, esi
    xor edx, edx
    syscall
    test rax, rax
    js .fallback
    mov r12, rax
    mov eax, SYS_read
    mov rdi, r12
    lea rsi, [hostname_buf]
    mov edx, 255
    syscall
    test rax, rax
    jle .close
    mov rcx, rax
.strip:
    test rcx, rcx
    jz .set
    dec rcx
    cmp byte [hostname_buf+rcx], 10
    je .strip
    cmp byte [hostname_buf+rcx], 13
    je .strip
    inc rcx
.set:
    test rcx, rcx
    jz .fallback_close
    mov eax, SYS_sethostname
    lea rdi, [hostname_buf]
    mov rsi, rcx
    syscall
.close:
    mov rdi, r12
    mov eax, SYS_close
    syscall
    ret
.fallback_close:
    mov rdi, r12
    mov eax, SYS_close
    syscall
.fallback:
    mov eax, SYS_sethostname
    lea rdi, [def_hostname]
    mov esi, 4
    syscall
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
; one-shot scripts: rdi = path, r14 = argv array; wait for completion
; ---------------------------------------------------------------------------
run_stage1:
    lea rdi, [script1]
    lea r14, [script_argv1]
    call run_script
    ret

run_script:
    mov r13, rdi                    ; script path
    mov eax, SYS_open
    xor esi, esi
    xor edx, edx
    syscall
    test rax, rax
    js .done
    mov rdi, rax
    mov eax, SYS_close
    syscall
    mov eax, SYS_fork
    syscall
    test rax, rax
    jnz .parent
    mov rdi, r13
    mov rsi, r14
    lea rdx, [environ]
    mov eax, SYS_execve
    syscall
    mov edi, 126
    mov eax, SYS_exit
    syscall
.parent:
    mov edi, eax
    lea rsi, [wait_status]
    xor edx, edx
    xor r10d, r10d
    mov eax, SYS_wait4
    syscall
.done:
    ret

; ---------------------------------------------------------------------------
; config parser: fill svc_argv[] / svc_name[] / svc_cnt from services file
; ---------------------------------------------------------------------------
load_services:
    mov eax, SYS_open
    lea rdi, [s_services]
    xor esi, esi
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
    mov byte [svc_buf+rax], 0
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
    lea r10, [r9*8]
    shl r10, 3                      ; 64 bytes per argv array
    add r10, argvs
    mov [svc_argv + r9*8], r10
    xor r11, r11                    ; argc
.token:
    cmp r11, MAX_ARG-1
    jae .token_done
    ; leading '@' disables log capture (for shells/getties)
    cmp r11, 0
    jne .token_store
    cmp byte [r8], '@'
    jne .token_store
    mov byte [svc_nolog+r9], 1
    inc r8
.token_store:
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
    ; basename of argv[0] becomes the service name for `thl`
    cmp r11, 1
    jne .name_done
    mov rax, [r10]
    mov rdx, rax
.basename:
    cmp byte [rax], 0
    je .basename_end
    cmp byte [rax], '/'
    jne .basename_inc
    lea rdx, [rax+1]
.basename_inc:
    inc rax
    jmp .basename
.basename_end:
    mov [svc_name + r9*8], rdx
.name_done:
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
; one-shot control file: lines "<name> <ignite|reignite|halt>" written by `thl`
; ---------------------------------------------------------------------------
check_control:
    mov eax, SYS_open
    lea rdi, [control_path]
    xor esi, esi
    xor edx, edx
    syscall
    test rax, rax
    js .done
    mov r12, rax
    mov eax, SYS_read
    mov rdi, r12
    lea rsi, [control_buf]
    mov edx, 1023
    syscall
    mov r13, rax
    mov rdi, r12
    mov eax, SYS_close
    syscall
    test r13, r13
    jle .done
    mov byte [control_buf+r13], 0
    ; consume commands: truncate the file
    mov eax, SYS_open
    lea rdi, [control_path]
    mov esi, O_WRONLY | O_TRUNC     ; flags (not mode!)
    xor edx, edx
    syscall
    test rax, rax
    js .parse
    mov rdi, rax
    mov eax, SYS_close
    syscall
.parse:
    lea r8, [control_buf]
    lea r15, [control_buf+r13]
.next_cmd:
    cmp r8, r15
    jae .done
    mov al, [r8]
    cmp al, 0x20
    jbe .skip_ws
    jmp .name_start
.skip_ws:
    inc r8
    cmp r8, r15
    jb .next_cmd
    jmp .done
.name_start:
    mov r9, r8                      ; name
.adv_name:
    cmp r8, r15
    jae .done
    mov al, [r8]
    cmp al, 0x20
    jbe .name_end
    inc r8
    jmp .adv_name
.name_end:
    mov byte [r8], 0
    inc r8
    ; skip whitespace before command
.skip_ws2:
    cmp r8, r15
    jae .done
    mov al, [r8]
    cmp al, 0x20
    jbe .ws2
    jmp .cmd_start
.ws2:
    inc r8
    jmp .skip_ws2
.cmd_start:
    mov r10, r8                     ; command
.adv_cmd:
    cmp r8, r15
    jae .have_cmd
    mov al, [r8]
    cmp al, 0x20
    jbe .cmd_end
    inc r8
    jmp .adv_cmd
.cmd_end:
    mov byte [r8], 0
.have_cmd:
    ; r11 is clobbered by the syscall instruction, so keep the service index
    ; in rbp across spawn_service / kill calls.
    xor rbp, rbp
.find_svc:
    cmp rbp, [svc_cnt]
    jae .next_cmd2
    mov rax, [svc_name+rbp*8]
    test rax, rax
    jz .svc_next
    mov rsi, r9
    mov rdi, rax
    call streq
    test eax, eax
    jnz .found_svc
.svc_next:
    inc rbp
    jmp .find_svc
.next_cmd2:
    jmp .next_cmd
.found_svc:
    ; thl commands: halt, ignite, reignite, status
    cmp byte [r10], 'h'
    je .cmd_down
    cmp byte [r10], 'i'
    je .cmd_up
    cmp byte [r10], 'r'
    je .cmd_restart
    cmp byte [r10], 's'
    je .cmd_status
    jmp .next_cmd
.cmd_down:
    mov byte [svc_down+rbp], 1
    mov rdi, [svc_pid+rbp*8]
    test rdi, rdi
    jz .next_cmd
    mov esi, SIGTERM
    call kill_pg
    mov qword [svc_pid+rbp*8], 0
    jmp .next_cmd
.cmd_up:
    mov byte [svc_down+rbp], 0
    mov rax, [svc_pid+rbp*8]
    test rax, rax
    jnz .next_cmd
    mov r12, [svc_argv+rbp*8]
    mov rax, [svc_name+rbp*8]
    mov [spawn_name], rax
    mov al, [svc_nolog+rbp]
    mov [spawn_nolog], al
    call spawn_service
    mov [svc_pid+rbp*8], rax
    jmp .next_cmd
.cmd_restart:
    mov byte [svc_down+rbp], 0
    mov rdi, [svc_pid+rbp*8]
    test rdi, rdi
    jz .next_cmd
    mov esi, SIGTERM
    call kill_pg
    mov qword [svc_pid+rbp*8], 0
    call sleep_1s
    mov r12, [svc_argv+rbp*8]
    mov rax, [svc_name+rbp*8]
    mov [spawn_name], rax
    mov al, [svc_nolog+rbp]
    mov [spawn_nolog], al
    call spawn_service
    mov [svc_pid+rbp*8], rax
    jmp .next_cmd
.cmd_status:
    call write_status
    jmp .next_cmd
.done:
    ret

; ---------------------------------------------------------------------------
; fork + execve.  r12 = argv[]; parent returns pid in rax, child never returns.
; ---------------------------------------------------------------------------
spawn_service:
    mov eax, SYS_fork
    syscall
    test rax, rax
    jnz .parent
    push r12                        ; keep argv across setup
    mov eax, SYS_setsid             ; every service leads its own process group
    syscall
    ; optional logging: if /var/log/thal exists, send stdout+stderr there
    cmp byte [spawn_nolog], 0
    jne .no_log
    mov rax, [spawn_name]
    test rax, rax
    jz .no_log
    call set_log_path
    mov eax, SYS_open
    lea rdi, [log_path]
    mov esi, O_WRONLY | O_APPEND | O_CREAT
    mov edx, 0x1a4                  ; 0644
    syscall
    test rax, rax
    js .no_log
    mov r12, rax
    mov esi, 1
    mov rdi, r12
    mov eax, SYS_dup2
    syscall
    mov esi, 2
    mov rdi, r12
    mov eax, SYS_dup2
    syscall
    cmp r12, 2
    jbe .no_log
    mov rdi, r12
    mov eax, SYS_close
    syscall
.no_log:
    pop rsi                         ; argv
    mov rdi, [rsi]                  ; filename = argv[0]
    lea rdx, [environ]
    mov eax, SYS_execve
    syscall
    mov rbx, rax                    ; save -errno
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
svcdir_path: db "/etc/thal/svc", 0
svcdir_prefix: db "/etc/thal/svc/", 0
svcdir_suffix: db "/run", 0
nolog_suffix:  db "/nolog", 0
fstab_path:  db "/etc/thal/fstab", 0
log_prefix:  db "/var/log/thal/", 0
log_suffix:  db ".log", 0
status_prefix: db "/run/thal/", 0
status_suffix: db ".status", 0
hostname_path: db "/etc/hostname", 0
control_path:  db "/etc/thal/control", 0
script1:     db "/etc/thal/stage1", 0
script3:     db "/etc/thal/stage3", 0
script_argv1: dq script1
              dq 0
script_argv3: dq script3
              dq 0
newline:     db 10, 0
def_hostname: db "thal", 0

sig_nums:    db SIGINT, SIGTERM, SIGUSR1

dir_list:    db "/proc", 0
             db "/sys", 0
             db "/dev", 0
             db "/dev/pts", 0
             db "/dev/shm", 0
             db "/run", 0
             db "/tmp", 0
             db "/mnt", 0
             db "/etc/thal", 0
             db "/etc/thal/svc", 0
             db "/run/thal", 0
             db "/var", 0
             db "/var/log", 0
             db "/var/log/thal", 0
             db 0

fs_proc:     db "proc", 0
fs_sysfs:    db "sysfs", 0
fs_devtmpfs: db "devtmpfs", 0
fs_devpts:   db "devpts", 0
fs_tmpfs:    db "tmpfs", 0
fs_swap:     db "swap", 0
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

; fstab option table: name pointer + flag bits, terminated by a zero pointer
opt_table:
    dq opt_defaults, 0
    dq opt_ro,       MS_RDONLY
    dq opt_nosuid,   MS_NOSUID
    dq opt_nodev,    MS_NODEV
    dq opt_noexec,   MS_NOEXEC
    dq opt_sync,     MS_SYNC
    dq opt_remount,  MS_REMOUNT
    dq opt_bind,     MS_BIND
    dq 0, 0
opt_defaults: db "defaults", 0
opt_ro:       db "ro", 0
opt_nosuid:   db "nosuid", 0
opt_nodev:    db "nodev", 0
opt_noexec:   db "noexec", 0
opt_sync:     db "sync", 0
opt_remount:  db "remount", 0
opt_bind:     db "bind", 0

d_null:      db "/dev/null", 0
d_zero:      db "/dev/zero", 0
d_full:      db "/dev/full", 0
d_random:    db "/dev/random", 0
d_console:   db "/dev/console", 0
d_tty:       db "/dev/tty", 0
d_ptmx:      db "/dev/ptmx", 0
d_ttyS0:     db "/dev/ttyS0", 0
d_hvc0:      db "/dev/hvc0", 0
d_sda:       db "/dev/sda", 0
d_sda1:      db "/dev/sda1", 0
d_vda:       db "/dev/vda", 0
d_vda1:      db "/dev/vda1", 0
d_nvme:      db "/dev/nvme0n1", 0
l_procself:  db "/proc/self/fd", 0
l_fd:        db "/dev/fd", 0
l_fd0:       db "/dev/fd/0", 0
l_fd1:       db "/dev/fd/1", 0
l_fd2:       db "/dev/fd/2", 0
l_stdin:     db "/dev/stdin", 0
l_stdout:    db "/dev/stdout", 0
l_stderr:    db "/dev/stderr", 0

env_path:    db "PATH=/sbin:/bin:/usr/sbin:/usr/bin", 0
env_term:    db "TERM=dumb", 0
environ:     dq env_path
             dq env_term
             dq 0

; state (file-backed, no .bss section needed)
shutdown_mode: db 0
svc_cnt:       dq 0
spawn_name:    dq 0
wait_status:   dq 0
timespec:      dq 1, 0
svc_argv:      times MAX_SVC dq 0
svc_name:      times MAX_SVC dq 0
svc_pid:       times MAX_SVC dq 0
svc_down:      times MAX_SVC db 0
svc_nolog:     times MAX_SVC db 0
spawn_nolog:   db 0
argvs:         times MAX_SVC*MAX_ARG dq 0
svc_buf:       times 4096 db 0
fstab_buf:     times 2048 db 0
line_buf:      times 256 db 0
fstab_data:    times 256 db 0
hostname_buf:  times 256 db 0
control_buf:   times 1024 db 0
svcdir_buf:    times 4096 db 0
svc_paths:     times MAX_SVC*128 db 0
log_path:      times 128 db 0
status_path:   times 128 db 0
status_buf:    times 32 db 0
num_tmp:       times 12 db 0
nolog_path:    times 128 db 0
fields:        times 4 dq 0
