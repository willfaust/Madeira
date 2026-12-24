%ifdef CONFIG
{
  "RegData": {
    "RAX": "0x8000",
    "RBX": "0x80000000",
    "RCX": "0x0",
    "RDX": "0x80000000",
    "RSI": "0x80000000",
    "RDI": "0x8000",
    "RBP": "0xfffffffe"
  },
  "Mode": "32BIT"
}
%endif

; fist/fistp of a number that does not fit (or is no number) stores the "integer indefinite" value.
fninit
lea esi, [rel .data]
fld dword [esi]          ; NaN
fist word [esi + 32]
fist dword [esi + 36]
fistp qword [esi + 40]
fld dword [esi + 4]      ; 1e10
fistp dword [esi + 48]
fld dword [esi + 8]      ; 70000
fistp word [esi + 52]
fld dword [esi + 12]     ; -2.5, rounds to even
fistp dword [esi + 56]
movzx eax, word [esi + 32]
mov ebx, [esi + 36]
mov ecx, [esi + 40]
mov edx, [esi + 44]
movzx edi, word [esi + 52]
mov ebp, [esi + 56]
mov esi, [esi + 48]
hlt

align 64
.data:
dd 0x7fc00000, 0x501502f9, 0x4788b800, 0xc0200000
times 16 dd 0x11111111
