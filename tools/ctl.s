# ctl.s - halt / poweroff / reboot / shutdown as one tiny static binary.
# Install as /sbin/ctl with symlinks: halt, poweroff, reboot, shutdown.
# The command can also be given as argv[1] (e.g. "ctl poweroff").
# Build: as --64 -o ctl.o ctl.s && ld -s -N -o ctl ctl.o

.intel_syntax noprefix

SYS_kill   = 62
SYS_exit   = 60
SIGINT     = 2          # thal: reboot
SIGTERM    = 15         # thal: poweroff
SIGUSR1    = 10         # thal: halt

.section .text
.global _start
_start:
    mov r12, [rsp+8]            # argv[0]
    cmp qword ptr [rsp], 2
    jl .use_argv0
    mov r12, [rsp+16]           # argv[1]
.use_argv0:
    mov r13, r12
    xor r14d, r14d
.basename:
    cmp byte ptr [r13], 0
    je .have_cmd
    cmp byte ptr [r13], '/'
    jne .inc
    lea r14, [r13+1]
.inc:
    inc r13
    jmp .basename
.have_cmd:
    test r14, r14
    jz .base_done
    mov r12, r14
.base_done:
    mov al, [r12]
    cmp al, 'r'                 # reboot
    je .sigint
    cmp al, 's'                 # shutdown
    je .sigint
    cmp al, 'p'                 # poweroff
    je .sigterm
    cmp al, 'h'                 # halt
    je .sigusr1
    mov al, 'p'                 # default: poweroff
.sigterm:
    mov esi, SIGTERM
    jmp .send
.sigusr1:
    mov esi, SIGUSR1
    jmp .send
.sigint:
    mov esi, SIGINT
.send:
    mov edi, 1                  # PID 1
    mov eax, SYS_kill
    syscall
    xor edi, edi
    mov eax, SYS_exit
    syscall
