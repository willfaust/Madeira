%ifdef CONFIG
{
  "RegData": {
    "RAX": "0x3",
    "RCX": "0xc90fdaa2",
    "RDX": "0x4000"
  },
  "Mode": "32BIT"
}
%endif

; A store next to the running code: values on the FPU stack must survive it.
fninit
fldpi
fld1
lea edi, [rel nearby]
mov dword [edi], 5
faddp                    ; pi + 1
fld1
fsubp                    ; pi
mov ebx, 0xe0000000
fistp dword [ebx]
fldpi
mov dword [edi], 6
fstp tword [ebx + 16]
mov ecx, [ebx + 20]
movzx edx, word [ebx + 24]
mov eax, [ebx]
hlt
align 16
nearby: dq 0, 0
