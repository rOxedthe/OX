"""Check and sign packs/catalog.json so OX Launchers will trust it.

  python tools/packs/sign_catalog.py            # fill in sha256/size for new entries, then sign
  python tools/packs/sign_catalog.py --refresh  # re-download every pack and recompute sha256/size

Each pack is downloaded and checked for a valid layout (<Mod>/Scripts or <Mod>/dlls, no OX mod names)
before its sha256 is pinned. Then commit and push packs/catalog.json and packs/catalog.json.sig.
Only the OX owner can sign (needs %USERPROFILE%\\.ox-signing\\ox_release_private.xml).

Copyright (c) 2026 OX. Apache-2.0.
"""
import os, sys, json, re, hashlib, io, zipfile, subprocess, urllib.request

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
CAT = os.path.join(REPO, "packs", "catalog.json")
OX_MODS = {"matchreporter", "perfboost", "leaderboardui", "oxpass", "oxcomp", "oxqueue", "oxdiscord", "oxcommon", "hosttools"}
refresh = "--refresh" in sys.argv

cat = json.load(open(CAT, encoding="utf-8"))
ids = set()
for p in cat.get("packs", []):
    pid = p.get("id", "")
    if not re.fullmatch(r"[a-z0-9][a-z0-9\-_.]{1,47}", pid): sys.exit(f"bad id: {pid!r}")
    if pid in ids: sys.exit(f"duplicate id: {pid}")
    ids.add(pid)
    for k in ("name", "url", "version"):
        if not p.get(k): sys.exit(f"{pid}: missing {k}")
    if not p["url"].startswith("https://"): sys.exit(f"{pid}: url must be https")
    if p.get("sha256") and not refresh:
        continue
    print("downloading", pid, p["url"])
    data = urllib.request.urlopen(urllib.request.Request(p["url"], headers={"User-Agent": "OX-catalog"})).read()
    z = zipfile.ZipFile(io.BytesIO(data))
    names = [n.replace("\\", "/") for n in z.namelist()]
    mods = {seg[i - 1] for n in names for seg in [n.split("/")] for i in range(1, len(seg)) if seg[i] in ("Scripts", "dlls")}
    if not mods: sys.exit(f"{pid}: no <Mod>/Scripts or <Mod>/dlls in the zip")
    bad = [m for m in mods if m.lower() in OX_MODS]
    if bad: sys.exit(f"{pid}: contains OX mod names {bad}")
    p["sha256"] = hashlib.sha256(data).hexdigest()
    p["size"] = len(data)
    p["mods"] = sorted(mods)
    print("  ok:", ", ".join(sorted(mods)), len(data) // 1024, "KB")

with open(CAT, "w", encoding="utf-8", newline="\n") as f:
    json.dump(cat, f, indent=1, ensure_ascii=False)
    f.write("\n")
r = subprocess.run(["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File",
                    os.path.join(REPO, "tools", "release", "sign.ps1"), "-File", CAT])
if r.returncode: sys.exit("signing failed")
print("\nSigned. Commit and push packs/catalog.json and packs/catalog.json.sig.")
