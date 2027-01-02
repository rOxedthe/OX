# OX

A free community client for **Splitgate 2** lobby hosts: ranked battle royale, the OX Pass, host tools and hosting performance mods, installed and kept up to date by the **OX Launcher**.

> [!WARNING]
> **OX is in alpha.** New features keep coming and some have not been tried in many real matches yet: expect bugs, crashes and frequent updates. When something breaks, press **Send log** in the launcher and tell us in the [OX Discord](https://discord.gg/u5ZtppYxDP).

## For players and hosts

1. Download `OXLauncher-<version>.zip` from [Releases](../../releases/latest) and extract it somewhere in your user folder (for example `Documents\OXLauncher`).
2. Open `OXLauncher.exe`, press **Install OX**, then **PLAY**. The mod loader (UE4SS) is included.

**Windows says "Windows protected your PC"?** That appears because OX has no paid Windows certificate and is still new to Microsoft, not because a virus was found. [Is OX safe?](SAFETY.md) explains the warning, everything OX does on your PC, and how to check your download.

The launcher updates itself and the OX mods, and shows patch notes when something new ships.
It never overwrites your ratings, bans, OX Pass progress or match history.

- **Mod packs:** install community packs in one click, or bundle your own mods into a pack for your lobby. See [packs/README.md](packs/README.md).
- **Mods are optional:** the Play page has a mods on/off switch. Off starts Splitgate vanilla, and nothing is deleted. Players without OX can still join OX lobbies.
- **Game patches:** when Steam updates Splitgate, the launcher warns if OX hasn't been tested on the new build, and tells you if the game crashed with mods on.

| Mod | What it does |
| --- | --- |
| HostTools | Kick, ban, safe `!start` (`!help` in chat) |
| MatchReporter | Ranked BR: RP, tiers, match history, `!top`, `!rank` |
| PerfBoost | Hosting performance: BR profile, auto quality, F11, `!fps` |
| LeaderboardUI | In-game leaderboard, ranked and OX Pass pages (F12) |
| OXPass | 50-level battle pass with titles, badges, banners, name colours |
| OXComp | Comp mode: ready check, Bo3/Bo5, POI claims |
| OXQueue | Serverless queue through custom lobbies (Ctrl+Q) |
| OXDiscord | Posts match results to a Discord webhook |
| OXMusic | Your own songs, and YouTube songs for the lobby (`!play`) |
| OXSkins | Player skins |
| OXFactions | Factions with their own abilities |
| OXShieldWatch | Looks for shields that don't break |
| OXCustom | Your own window title, icon, menu logo and loading screen |

## Building

Windows only. Needs Python 3 and nothing else (the launcher compiles with the C# compiler built into Windows).

```
python launcher/build.py        # -> dist/OXLauncher/ and dist/OXLauncher-<version>.zip
```

Releases are signed: see `tools/release/release.py`. Only the OX owner holds the release key.

## License

Copyright (c) 2026 OX. Code is licensed under the [Apache License 2.0](LICENSE).
The OX name and logo are not; see [TRADEMARKS.md](TRADEMARKS.md).

OX is an unofficial community project, not affiliated with or endorsed by 1047 Games. Splitgate is a trademark of 1047 Games.
