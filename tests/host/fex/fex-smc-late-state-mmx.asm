%ifdef CONFIG
{
  "RegData": {
    "RAX": "0x22222222",
    "RBX": "0x4444444444444444"
  },
  "Mode": "64BIT"
}
%endif

; A store next to the running code: MMX registers must survive it.
mov eax, 0x11111111
movd mm0, eax
mov rbx, 0x2222222222222222
movq mm5, rbx
paddb mm0, mm0
paddb mm5, mm5
lea rdi, [rel nearby]
mov dword [rdi], 5
movd eax, mm0
movq rbx, mm5
hlt
align 16
nearby: dq 0, 0
