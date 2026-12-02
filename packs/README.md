# OX mod packs

A **mod pack** is a zip of UE4SS mods that the OX Launcher installs in one click (Mods → Mod packs).

## Making a pack

The easy way: in the launcher, open **Mods → Create a pack**, tick the mods and save the zip.

By hand, the zip looks like this:

```
pack.json
Mods/
  MyMod/Scripts/main.lua
  MyOtherMod/Scripts/main.lua
  shared/MyLib/...          (optional shared Lua libraries)
```

`pack.json`:

```json
{ "format": 1, "id": "my-pack", "name": "My Pack", "author": "you", "version": "1.0.0",
  "description": "What it does", "keep": ["config.txt"] }
```

- `id`: lowercase letters, digits and `-`. It must stay the same between versions.
- `keep`: files the player edits. A pack update never overwrites them. (`config.txt`, `settings.txt`, `config.ini` and `settings.ini` are always kept.)
- Packs can't contain OX mods (HostTools, MatchReporter, …) or `shared/OXCommon`.
- Only files inside the mod folders are installed, always under `Win64\ue4ss\Mods`. Nothing next to the game exe is touched.

Zips without a `pack.json` work too, as long as they have `<Mod>/Scripts` or `<Mod>/dlls` folders (a `Mods` folder anywhere inside is fine).

## Getting a pack listed in the launcher

1. Publish the zip as a GitHub release asset (or another stable https link that never changes).
2. Open a pull request that adds an entry to `packs/catalog.json`:

```json
{ "id": "my-pack", "name": "My Pack", "author": "you", "version": "1.0.0",
  "description": "One line", "homepage": "https://github.com/you/my-pack",
  "url": "https://github.com/you/my-pack/releases/download/v1.0.0/my-pack.zip" }
```

The OX owner reviews the code, then runs `python tools/packs/sign_catalog.py`, which downloads the zip, pins its sha256 and signs the catalog. The launcher only trusts a catalog signed with the OX release key, and refuses any download whose checksum doesn't match. So a pack can't change after it's reviewed: a new version needs a new URL and a new review.

All client mods are optional. Players who don't use OX or a pack can still join the same lobbies.
