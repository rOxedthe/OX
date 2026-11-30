"""
UE4SS v4.0.0 (Splitgate build) - add the missing null check to the AActor __gc metamethod.

Crash (2026-11-30 02:39 and 03:13, identical): EXCEPTION_ACCESS_VIOLATION reading 0x0 at
UE4SS.dll+0x2BE223 = LuaMadeSimple::Lua::new_metatable<LuaType::AActor> __gc lambda:
    auto* userdata = static_cast<ObjectType*>(lua_touserdata(L, 1));   // NULL if not userdata
    userdata->~ObjectType();                                           // no null check -> crash
Fix: the 5 bytes after the lua_touserdata call jump to a cave in .text's unused tail that does
the same work behind `test rax,rax / jz`. Valid objects: identical behaviour. NULL: return 0.

Usage:  python patch_gc_nullcheck.py <UE4SS.dll>          (makes UE4SS.dll.pre-gcfix first)
        python patch_gc_nullcheck.py <UE4SS.dll> --check  (report only)
Undo:   copy UE4SS.dll.pre-gcfix back over UE4SS.dll
"""
import sys, os, shutil, struct

SITE = 0x2BE21E                    # rva: 33 D2 48 8B C8 4C 8B 00 41 FF 10 33 C0 48 83 C4 28 C3
SITE_BYTES = bytes.fromhex("33D2488BC84C8B0041FF1033C04883C428C3")
CAVE_OFF_IN_TEXT = 0xD1FCF0        # inside .text raw data, past VirtualSize 0xD1FCE1
CAVE = bytes.fromhex(
    "4885C0"      # test rax, rax
    "740B"        # jz  skip
    "33D2"        # xor edx, edx
    "488BC8"      # mov rcx, rax
    "4C8B00"      # mov r8, [rax]
    "41FF10"      # call [r8]          (the destructor, as before)
    "33C0"        # skip: xor eax, eax
    "4883C428"    # add rsp, 28h
    "C3")         # ret

def sections(d):
    pe = struct.unpack_from("<I", d, 0x3C)[0]
    nsec = struct.unpack_from("<H", d, pe + 6)[0]
    opt = struct.unpack_from("<H", d, pe + 20)[0]
    base = pe + 24 + opt
    out = []
    for i in range(nsec):
        o = base + i * 40
        name = d[o:o + 8].rstrip(b"\0").decode()
        vsize, va, rawsize, rawptr = struct.unpack_from("<IIII", d, o + 8)
        out.append(dict(name=name, hdr=o, vsize=vsize, va=va, rawsize=rawsize, rawptr=rawptr))
    return out

def main():
    path = sys.argv[1]; check = "--check" in sys.argv
    d = bytearray(open(path, "rb").read())
    text = [s for s in sections(d) if s["name"] == ".text"][0]
    f_site = text["rawptr"] + (SITE - text["va"])
    f_cave = text["rawptr"] + CAVE_OFF_IN_TEXT
    cave_rva = text["va"] + CAVE_OFF_IN_TEXT
    jmp = b"\xE9" + struct.pack("<i", cave_rva - (SITE + 5))
    cur = bytes(d[f_site:f_site + len(SITE_BYTES)])
    if cur[:5] == jmp and bytes(d[f_cave:f_cave + len(CAVE)]) == CAVE:
        print("already patched"); return 0
    if cur != SITE_BYTES:
        print("REFUSED: bytes at the crash site are not the expected UE4SS v4.0.0 code:", cur.hex()); return 2
    if CAVE_OFF_IN_TEXT + len(CAVE) > text["rawsize"] or any(d[f_cave:f_cave + len(CAVE) + 8]):
        print("REFUSED: the cave area is not free"); return 2
    if check:
        print("not patched yet; patch would apply cleanly"); return 0
    bak = path + ".pre-gcfix"
    if not os.path.exists(bak): shutil.copy2(path, bak)
    d[f_cave:f_cave + len(CAVE)] = CAVE
    d[f_site:f_site + 5] = jmp
    newv = max(text["vsize"], CAVE_OFF_IN_TEXT + len(CAVE))
    struct.pack_into("<I", d, text["hdr"] + 8, newv)          # .text VirtualSize covers the cave
    open(path, "wb").write(d)
    print("patched: jmp at rva 0x%X -> cave rva 0x%X, .text vsize 0x%X -> 0x%X (backup %s)"
          % (SITE, cave_rva, text["vsize"], newv, os.path.basename(bak)))
    return 0

sys.exit(main())
