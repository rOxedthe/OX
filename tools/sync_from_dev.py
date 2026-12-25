"""Copy OX mod source from the dev workspace (~/splitgate-mod) into this repo.

Runs the dev pre-install check (tests/check.py) first. Copies code and shipped config only.
Player data (ratings, leaderboards, match history, ban lists, pass progress) is never copied.
Usage:  python tools/sync_from_dev.py [--no-check]
"""
import os, sys, shutil, subprocess

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEV = os.path.expanduser("~/splitgate-mod")
GAME_MODS = r"C:\Program Files (x86)\Steam\steamapps\common\Splitgate 2\PortalWars2\Binaries\Win64\ue4ss\Mods"

MODS = ["HostTools", "MatchReporter", "PerfBoost", "LeaderboardUI", "OXPass", "OXComp", "OXQueue", "OXDiscord",
        "OXFactions", "OXSkins", "OXCustom", "OXShieldWatch", "OXMusic", "OXSpectate"]
EXTRA = {   # shipped non-code files per mod (relative to the mod folder)
    "HostTools": ["README.txt", "HOW_TO_MAKE_ITEMS.txt", "effects.txt", "custom_items.lua", "oxnative.dll"],   # dll: our native fixes, source in ~/splitgate-mod/native
    "LeaderboardUI": ["hud.txt", "art/"],
    "PerfBoost": ["*.txt"],
    "OXDiscord": ["sender.ps1"],
    "OXMusic": ["oxmusic.dll", "banned_songs.txt"],      # sound engine, built from native/oxmusic.cpp (adapted from Splitgate Reborn)
    "OXFactions": ["abilities.txt"],
    # OXSkins ships in player mode only (no dev.txt): per-player skins from players.txt.
    # The Valk skins, models, profiles, looks.txt and export\ stay on the owner's PC.
    "OXSkins": ["players.txt", "own_skins.txt", "skins/maps.png", "skins/orm_matte.png"],
    # dubl (2026-12-09): fully white + floating black X on back and face. Files from the game folder, see below.
}

if "--no-check" not in sys.argv:
    r = subprocess.run([sys.executable, os.path.join(DEV, "tests", "check.py")], capture_output=True, text=True)
    if r.returncode != 0:
        sys.exit("dev check failed - not syncing\n" + r.stdout[-2000:] + r.stderr[-2000:])

dst_root = os.path.join(REPO, "mods")
if os.path.isdir(dst_root):
    shutil.rmtree(dst_root)

def cp(src, dst):
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    shutil.copy2(src, dst)

n = 0
for m in MODS:
    src = os.path.join(DEV, "mods", m)
    cp(os.path.join(src, "Scripts", "main.lua"), os.path.join(dst_root, m, "Scripts", "main.lua")); n += 1
    for e in EXTRA.get(m, []):
        if e.endswith("/"):
            base = os.path.join(src, e[:-1])
            for dp, _, fs in os.walk(base):
                for f in fs:
                    full = os.path.join(dp, f)
                    cp(full, os.path.join(dst_root, m, os.path.relpath(full, src))); n += 1
        elif e.startswith("*"):
            for f in os.listdir(src):
                if f.endswith(e[1:]) and not f.startswith("ab_"):      # ab_*.txt = our own FPS tests
                    cp(os.path.join(src, f), os.path.join(dst_root, m, f)); n += 1
        else:
            cp(os.path.join(src, e), os.path.join(dst_root, m, e)); n += 1
# OXQueue v3 needs OXBrain and a deployed server (not shipped yet): players keep the v1 queue, with the menu crash fix
cp(os.path.join(DEV, "mods", "OXQueue", "release", "main.lua"), os.path.join(dst_root, "OXQueue", "Scripts", "main.lua"))
# PerfBoost's bot cost settings write to live engine objects and haven't run in a hosted match with bots yet (2026-12-25): off for players
pb = os.path.join(dst_root, "PerfBoost", "Scripts", "main.lua")
with open(pb, encoding="utf-8", newline="") as f: pbs = f.read()
assert pbs.count("on = false, off = false }") == 1, "PerfBoost: BotCost line changed"
with open(pb, "w", encoding="utf-8", newline="") as f: f.write(pbs.replace("on = false, off = false }", "on = false, off = true }"))
cp(os.path.join(DEV, "mods", "shared", "OXCommon", "OXCommon.lua"), os.path.join(dst_root, "shared", "OXCommon", "OXCommon.lua")); n += 1
# the reward track lives in the game folder (edited there); ship the current one
cp(os.path.join(GAME_MODS, "OXPass", "rewards.txt"), os.path.join(dst_root, "OXPass", "rewards.txt")); n += 1
# OXSkins presets: only the presets that players.txt uses (never the owner's Valk presets)
used = set()
with open(os.path.join(DEV, "mods", "OXSkins", "players.txt"), encoding="utf-8") as f:
    for line in f:
        if "|" in line and not line.lstrip().startswith("#"):
            used.add(line.split("|", 1)[1].strip().split()[0])
used.add("kup")        # gun colours of Kup's own model (own_skins.txt); "maps" is his recolour
used.discard("valk")   # "valk" = the worn Valk model (below), not a recolour preset
with open(os.path.join(GAME_MODS, "OXSkins", "presets.txt"), encoding="utf-8") as f:
    keep = [l for l in f if l.lstrip().startswith("#") or l.split("|", 1)[0].strip() in used]
with open(os.path.join(dst_root, "OXSkins", "presets.txt"), "w", encoding="utf-8", newline=chr(10)) as f:
    f.writelines(keep)
n += 1
# Valk models (2026-12-08, user: "he doesn't see the valk skin"). players.txt "oxed | valk" makes every OX player
# build the owner's worn Valk on the owner. Ships only the model files the two demos use; nobody else wears them
# (auto-apply is dev-only). profiles.txt maps the worn skin -> Demo 2; Demo 1 = models.txt on the slot skin.
SK = os.path.join(GAME_MODS, "OXSkins")
cp(os.path.join(SK, "profiles.txt"), os.path.join(dst_root, "OXSkins", "profiles.txt")); n += 1
need = {"clear.png", "kup_icon.png", "kup_recolor_icon.png", "plaiz_icon.png"}
# dubl's look (players.txt "dublcrossd isnt live | dubl"): white textures for the dubl preset, models_dubl.txt (the
# floating X on back + face, built on him for everyone). The Rhinok _dubl test textures stay out (dubl.png covers them).
for name in ("white.png", "black.png", "dubl.png"):
    cp(os.path.join(SK, "skins", name), os.path.join(dst_root, "OXSkins", "skins", name)); n += 1
for mf in ("models.txt", "models_vw.txt", "models_dubl.txt", "models_plaiz.txt", "models_kup.txt"):
    cp(os.path.join(SK, mf), os.path.join(dst_root, "OXSkins", mf)); n += 1
    with open(os.path.join(SK, mf), encoding="utf-8") as f:
        for line in f:
            t = line.split("#", 1)[0].split()
            if len(t) >= 3 and t[0] in ("model", "part") and t[1] == "=":
                need.add(t[2] + ".oxm")
for name in sorted(n_ for n_ in need if n_.endswith(".oxm")):
    with open(os.path.join(SK, "models", name), encoding="utf-8") as f:
        for _ in range(5):
            l = f.readline()
            if l.startswith("texture "): need.add(l[8:].strip())
for name in sorted(need):
    cp(os.path.join(SK, "models", name), os.path.join(dst_root, "OXSkins", "models", name)); n += 1
# UEHelpers (UE4SS's own shared Lua helper, MIT) - the bundled UE4SS has no Mods\shared, and without it
# OXCommon used to fail to load on fresh installs (0.3.3: friends saw no OX at all).
cp(os.path.join(GAME_MODS, "shared", "UEHelpers", "UEHelpers.lua"), os.path.join(dst_root, "shared", "UEHelpers", "UEHelpers.lua")); n += 1
# empty ban list template
with open(os.path.join(dst_root, "HostTools", "banlist.txt"), "w", newline="\n") as f:
    f.write("# HostTools ban list. One ban per line:  id | name | reason | date\n"
            "# id blank = name-only ban. Edit while the game is closed, or press F6 in game.\n")
n += 1
os.makedirs(os.path.join(dst_root, "MatchReporter", "matches"), exist_ok=True)
open(os.path.join(dst_root, "MatchReporter", "matches", ".keep"), "w").close()

for sub in ["ue4ss_gcfix"]:
    d = os.path.join(REPO, "tools", sub)
    if os.path.isdir(d): shutil.rmtree(d)
    shutil.copytree(os.path.join(DEV, "tools", sub), d)
os.makedirs(os.path.join(REPO, "tools", "native"), exist_ok=True)      # source of HostTools/oxnative.dll
for f in ("oxnative.cpp", "test_native.cpp", "oxmusic.cpp", "test_music.cpp"):
    shutil.copy2(os.path.join(DEV, "native", f), os.path.join(REPO, "tools", "native", f))
print("synced", n, "mod files into", dst_root)
