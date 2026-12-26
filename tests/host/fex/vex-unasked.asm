%ifdef CONFIG
{
  "HostFeatures": ["AVX"],
  "RegData": {
    "RAX": "0x0",
    "XMM2":  ["0x00000000FFFFFFFF", "0x0000000000000000", "0x0000000000000000", "0x0000000000000000"],
    "XMM3":  ["0x00000000FFFFFFFF", "0x0000000000000000", "0x0000000000000000", "0x0000000000000000"]
  }
}
%endif
; The two compares that stopped SILENT HILL 2 (c5 f8 c2 d1 0e) and Unity (c4 c1 68 c2 d8 0e), byte for byte,
; and the vzeroupper of HARVESTELLA. RAX: CPUID.1:ECX.AVX must still say no.
movaps xmm0, [rel a]
movaps xmm1, [rel b]
db 0xc5, 0xf8, 0xc2, 0xd1, 0x0e
movaps xmm5, xmm2
movaps xmm2, xmm0
movaps xmm8, xmm1
db 0xc4, 0xc1, 0x68, 0xc2, 0xd8, 0x0e
movaps xmm2, xmm5
db 0xc5, 0xf8, 0x77
mov eax, 1
cpuid
shr ecx, 28
and ecx, 1
mov rax, rcx
hlt
align 16
a: dd 4.0, 1.0, 2.0, -1.0
b: dd 3.0, 1.0, 5.0, 0.0
