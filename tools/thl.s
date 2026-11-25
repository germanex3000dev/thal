# thl.s - minimal runit-style service control for thal.
# Usage: thl <ignite|reignite|halt|status> <name>
#   ignite   = start a service
#   reignite = restart a service
#   halt     = stop a service (no respawn)
#   status   = print "up <pid>" or "down"
# Appends "<name> <cmd>\n" to /etc/thal/control; thal consumes it next loop.
# Build: as --64 -o thl.o thl.s && ld -s -N -o thl thl.o

.intel_syntax noprefix

SYS_write = 1
SYS_open  = 2
SYS_close = 3
SYS_exit  = 60

O_WRONLY = 1
O_CREAT  = 0x40
O_APPEND = 0x400

.section .text
.global _start
_start:
    cmp qword ptr [rsp], 3
    jl .usage
    mov r12, [rsp+16]           # argv[1]
    mov r13, [rsp+24]           # argv[2]

    # Accept "thl ignite svc" (runit order) and "thl svc ignite".
    # On entry to .ok: r12 = service name, r13 = command.
    mov rsi, r12
    call is_cmd
    test eax, eax
    jnz .swap                   # argv[1] was the command
    mov rsi, r13
    call is_cmd
    test eax, eax
    jz .usage
    jmp .ok
.swap:
    mov rax, r12
    mov r12, r13
    mov r13, rax
.ok:
    mov rbx, r12                    # keep name for `status`
    lea r14, [buf]
    xor r15d, r15d
.copy_name:
    mov al, [r12+r15]
    test al, al
    jz .name_done
    mov [r14+r15], al
    inc r15
    cmp r15, 64
    jb .copy_name
.name_done:
    mov byte ptr [r14+r15], ' '
    inc r15
    xor rcx, rcx
.copy_cmd:
    mov al, [r13+rcx]
    test al, al
    jz .cmd_done
    mov [r14+r15], al
    inc r15
    inc rcx
    cmp rcx, 32
    jb .copy_cmd
.cmd_done:
    mov byte ptr [r14+r15], 10
    inc r15

    mov eax, SYS_open
    lea rdi, [path]
    mov esi, O_WRONLY | O_CREAT | O_APPEND
    mov edx, 0x1a4              # 0644
    syscall
    test rax, rax
    js .fail
    mov r12d, eax
    mov eax, SYS_write
    mov rdi, r12
    lea rsi, [buf]
    mov rdx, r15
    syscall
    mov rdi, r12
    mov eax, SYS_close
    syscall

    # "status": wait one polling cycle, then print the status file
    mov rsi, r13
    lea rdi, [cmd_status]
    call streq
    test eax, eax
    jz .exit_ok
    mov eax, 35                     # nanosleep 1.2s
    lea rdi, [ts]
    xor esi, esi
    syscall
    lea rdi, [stat_path]
    lea rsi, [status_prefix]
    call strcpy
    mov rsi, rbx
    call strcpy
    lea rsi, [status_suffix]
    call strcpy
    mov eax, SYS_open
    lea rdi, [stat_path]
    xor esi, esi
    xor edx, edx
    syscall
    test rax, rax
    js .status_down
    mov r12d, eax
    mov eax, 0                      # read
    mov rdi, r12
    lea rsi, [outbuf]
    mov edx, 63
    syscall
    mov r13, rax                    # length
    mov rdi, r12
    mov eax, SYS_close
    syscall
    test r13, r13
    jle .status_down
    mov eax, SYS_write
    mov edi, 1
    lea rsi, [outbuf]
    mov rdx, r13
    syscall
    jmp .exit_ok
.status_down:
    mov eax, SYS_write
    mov edi, 1
    lea rsi, [down_msg]
    mov edx, 5
    syscall
.exit_ok:
    xor edi, edi
    mov eax, SYS_exit
    syscall

# rsi -> rdi, copies NUL
strcpy:
.cloop:
    mov al, [rsi]
    mov [rdi], al
    inc rsi
    inc rdi
    test al, al
    jnz .cloop
    dec rdi
    ret

# rsi = candidate command string; eax = 1 if it is a valid command
is_cmd:
    mov r10, rsi
    lea rdi, [cmd_ignite]
    call streq
    test eax, eax
    jnz .yes
    mov rsi, r10
    lea rdi, [cmd_reignite]
    call streq
    test eax, eax
    jnz .yes
    mov rsi, r10
    lea rdi, [cmd_halt]
    call streq
    test eax, eax
    jnz .yes
    mov rsi, r10
    lea rdi, [cmd_status]
    call streq
    test eax, eax
    jnz .yes
    xor eax, eax
    ret
.yes:
    mov eax, 1
    ret

# rsi, rdi = NUL-terminated strings; eax = 1 if equal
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

.usage:
    mov eax, SYS_write
    mov edi, 2
    lea rsi, [usage]
    mov edx, 48
    syscall
    mov edi, 1
    jmp .exit
.fail:
    mov edi, 1
.exit:
    mov eax, SYS_exit
    syscall

.section .data
path:         .asciz "/etc/thal/control"
cmd_ignite:   .asciz "ignite"
cmd_reignite: .asciz "reignite"
cmd_halt:     .asciz "halt"
cmd_status:   .asciz "status"
usage:        .ascii "usage: thl <ignite|reignite|halt|status> <name>\n"
status_prefix:.asciz "/run/thal/"
status_suffix:.asciz ".status"
down_msg:     .ascii "down\n"
ts:           .quad 1
              .quad 200000000
stat_path:    .skip 128
outbuf:       .skip 64
buf:          .skip 128
