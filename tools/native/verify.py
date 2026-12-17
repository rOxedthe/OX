"""Checks that the two DLLs OX ships were built from the source in this folder.

Builds both again and compares the machine code (.text). The rest of a DLL holds addresses that the
compiler picks from the output path, so whole files never match.
Needs g++ 16.2 from w64devkit (https://github.com/skeeto/w64devkit) on PATH; another version makes other code.
Usage:  python tools/native/verify.py
"""
import os, struct, subprocess, sys, tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
MODS = os.path.join(HERE, "..", "..", "mods")
FLAGS = ["-O2", "-std=c++17", "-shared", "-static", "-s"]
DLLS = [("oxnative", "HostTools", []),
        ("oxmusic", "OXMusic", ["-lole32", "-lmfplay", "-luuid", "-lshell32", "-luser32"])]

def code(path):
    d = open(path, "rb").read()
    pe = struct.unpack_from("<I", d, 60)[0]
    first = pe + 24 + struct.unpack_from("<H", d, pe + 20)[0]
    assert d[first:first + 5] == b".text"
    size, at = struct.unpack_from("<II", d, first + 16)
    return d[at:at + size]

bad = 0
with tempfile.TemporaryDirectory() as tmp:
    for name, mod, libs in DLLS:
        out = os.path.join(tmp, name + ".dll")
        subprocess.run(["g++", *FLAGS, os.path.join(HERE, name + ".cpp"), "-o", out, *libs], check=True)
        same = code(out) == code(os.path.join(MODS, mod, name + ".dll"))
        bad += not same
        print(name + ".dll:", "same code as the source" if same else "DIFFERENT from the source")
sys.exit(1 if bad else 0)
