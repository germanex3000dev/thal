# svc.s - toy service for the thal demo initramfs
# Prints its PID and exits, so you can watch thal respawn it every second.
# build: as --64 -o svc.o svc.s && ld -s -N -o svc svc.o

.intel_syntax noprefix

.section .text
.global _start
_start:
    mov eax, 39                 # getpid
    syscall
    mov r8d, eax

    mov eax, 1                  # write "thal test service: pid "
    mov edi, 1
    lea rsi, [rip+msg]
    mov edx, 23                 # length of msg (avoid GAS absolute-symbol load)
    syscall

    lea rdi, [rip+buf+11]       # convert pid to decimal, backwards
    mov byte ptr [rdi], 10      # trailing newline
    mov ecx, 10
    mov eax, r8d
.conv:
    xor edx, edx
    div ecx
    add dl, '0'
    dec rdi
    mov [rdi], dl
    test eax, eax
    jnz .conv

    lea rsi, [rip+buf+12]       # include the newline at buf+11
    sub rsi, rdi
    mov rdx, rsi                # length
    mov rsi, rdi
    mov eax, 1
    mov edi, 1
    syscall

    xor edi, edi                # exit(0)
    mov eax, 60
    syscall

.section .data
msg:    .ascii "thal test service: pid "
.equ msg_len, . - msg
buf:    .skip 12
