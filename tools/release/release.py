"""Make a signed OX Launcher release in dist/release/<version>/.

  1. Bump Version in launcher/src/Program.cs and add a matching entry at the top of launcher/ui/patchnotes.json.
  2. python tools/release/release.py
  3. Upload the 3 files to a GitHub release tagged v<version> (the script prints the steps).

Copyright (c) 2026 OX. Apache-2.0.
"""
import os, sys, json, re, hashlib, shutil, subprocess, datetime

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
L = os.path.join(REPO, "launcher")
version = re.search(r'Version = "([^"]+)"', open(os.path.join(L, "src", "Program.cs"), encoding="utf-8").read()).group(1)
notes = json.load(open(os.path.join(L, "ui", "patchnotes.json"), encoding="utf-8"))
if not notes or notes[0].get("version") != version:
    sys.exit(f"patchnotes.json must start with an entry for {version} - add your patch notes first")
cfg = json.load(open(os.path.join(L, "release.json"), encoding="utf-8"))
if cfg["repo"].startswith("OWNER/"):
    sys.exit("set your GitHub repo in launcher/release.json first (e.g. yourname/OX)")
if not os.path.exists(os.path.join(L, "ox_release_public.xml")):
    sys.exit("no release key yet - run: powershell -ExecutionPolicy Bypass -File tools\release\keygen.ps1")

r = subprocess.run([sys.executable, os.path.join(L, "build.py")] + sys.argv[1:])
if r.returncode:
    sys.exit("build failed")
zname = f"OXLauncher-{version}.zip"
zsrc = os.path.join(REPO, "dist", zname)
out = os.path.join(REPO, "dist", "release", version)
os.makedirs(out, exist_ok=True)
shutil.copy(zsrc, out)
data = open(zsrc, "rb").read()
ox = open(os.path.join(REPO, "dist", "OXLauncher", "payload", "version.txt")).read().strip()
manifest = {"version": version, "ox": ox, "date": datetime.date.today().isoformat(), "zip": zname,
            "sha256": hashlib.sha256(data).hexdigest(), "size": len(data), "notes": notes}
mp = os.path.join(out, "manifest.json")
with open(mp, "w", encoding="utf-8", newline="\n") as f:
    json.dump(manifest, f, indent=1, ensure_ascii=False)
r = subprocess.run(["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File",
                    os.path.join(REPO, "tools", "release", "sign.ps1"), "-File", mp])
if r.returncode:
    sys.exit("signing failed")
print(f"""
Release v{version} ready in {out}:
  {zname}
  manifest.json
  manifest.json.sig

Publish it:
  1. Commit and push your changes.
  2. GitHub -> {cfg['repo']} -> Releases -> Draft a new release
  3. Tag: v{version}   Title: OX Launcher {version}   (paste the patch notes as the description)
  4. Drag in the 3 files above, then Publish release.
Every OX Launcher that opens after that sees the update and its patch notes.
""")
