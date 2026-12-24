#!/usr/bin/env python3
"""Checks that a Voile release's steamclient.so has the layout madeira-steam-guest.c is written for. Run it
whenever the pinned Linux runtime changes. Needs: pip install pyelftools capstone.

    python3 -I check-layout.py <voile>/linux/steam/linux64/steamclient.so

The vtable comes from the class's own type name (IClientUserMap), and each method is identified by the name its
wrapper refers to, so a pass means the numbers in the C file are the right methods, not only the same addresses.
"""
import re, sys
from pathlib import Path
from capstone import CS_ARCH_X86, CS_MODE_64, Cs
from elftools.elf.elffile import ELFFile

NAMES = {"LOGON": "LogOn", "LOGGED_ON": "BLoggedOn", "CONNECTED": "BConnected", "TOKEN": "SetLoginToken",
         "UPDATE_TICKET": "BUpdateAppOwnershipTicket", "TICKET_LENGTH": "GetAppOwnershipTicketLength",
         "SUBSCRIBED": "BIsSubscribedApp", "SUBSCRIPTIONS": "GetSubscribedApps"}
source = (Path(__file__).resolve().parent / "madeira-steam-guest.c").read_text()
slots = {k: int(re.search(rf"\b{k} = (\d+)", source)[1]) for k in NAMES}
rvas = {k: int(v, 16) for k, v in re.findall(r"\{([A-Z_]+), (0x[0-9a-f]+)\}", source)}
vtable = int(re.search(r"USER_VTABLE (0x[0-9a-f]+)u", source)[1], 16)

data = Path(sys.argv[1]).read_bytes()
with open(sys.argv[1], "rb") as handle:
    elf = ELFFile(handle)
    segments = [(s["p_vaddr"], s["p_offset"], s["p_filesz"]) for s in elf.iter_segments() if s["p_type"] == "PT_LOAD"]
    relative = {r["r_offset"]: r["r_addend"] for s in elf.iter_sections() if s["sh_type"] == "SHT_RELA"
                for r in s.iter_relocations() if r["r_info_type"] == 8}

def offset(address):
    return next((address - a + o for a, o, n in segments if a <= address < a + n), None)

def text(address):
    at = offset(address)
    return data[at:at + 200].split(b"\0")[0].decode("latin1") if at is not None else ""

def names(function):
    found, at = [], offset(function)
    for ins in Cs(CS_ARCH_X86, CS_MODE_64).disasm(data[at:at + 900], function):
        m = re.search(r"\[rip ([+-]) (0x[0-9a-f]+)\]", ins.op_str)
        if ins.mnemonic == "lea" and m:
            found.append(text(ins.address + ins.size + (1 if m[1] == "+" else -1) * int(m[2], 16)))
        if ins.mnemonic == "ret":
            break
    return found

bad = 0
owner = text(relative.get(relative.get(vtable - 8, 0) + 8, 0))
if "IClientUserMap" not in owner:
    print(f"FAIL vtable {vtable:#x} belongs to {owner or 'nothing'}"); bad += 1
for key, name in NAMES.items():
    function = relative.get(vtable + 8 * slots[key], 0)
    ok = function == rvas[key] and any(re.search(rf"(^|::){name}$", n) for n in names(function))
    print("ok  " if ok else "FAIL", f"slot {slots[key]} {name}")
    bad += not ok
print("PASS" if not bad else f"FAIL {bad}")
sys.exit(bool(bad))
