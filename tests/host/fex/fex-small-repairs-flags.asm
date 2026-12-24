%ifdef CONFIG
{
  "RegData": {
    "RAX": "0x15",
    "RBX": "0x15",
    "RCX": "0x15",
    "RDX": "0x15",
    "RSI": "0x15",
    "RDI": "0x15"
  },
  "Mode": "32BIT"
}
%endif

; fsin, fcos, fptan, f2xm1, fscale and fprem of a number their fast path leaves to the slow one (2^23)
; do not touch the flags of the main processor.
mov esp, 0xe0000800
%macro one 2
  fninit
  mov dword [esp + 8], 0x4b000000
  fld dword [esp + 8]
  fld dword [esp + 8]
  mov ebp, 1
  sub ebp, 2              ; CF = 1, ZF = 0, SF = 1
  %1
  setc byte [esp]
  setz byte [esp + 1]
  sets byte [esp + 2]
  setnz byte [esp + 3]
  movzx %2, byte [esp]
  movzx ebp, byte [esp + 1]
  lea %2, [%2 + ebp * 2]
  movzx ebp, byte [esp + 2]
  lea %2, [%2 + ebp * 4]
  movzx ebp, byte [esp + 3]
  shl ebp, 4
  or %2, ebp
%endmacro
one fsin, eax
one fcos, ebx
one fscale, ecx
one f2xm1, edx
one fptan, esi
one fprem, edi
hlt
