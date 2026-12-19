# Is OX safe?

OX is open source, so you don't have to take our word for it. This page says what the launcher does on your PC, why Windows warns about it, and how to check a download yourself. It describes version 0.3.13 and later.

## Why Windows shows a warning

The first time you open `OXLauncher.exe`, Windows may say **"Windows protected your PC"** with **Unknown publisher**.

That is Microsoft SmartScreen. It shows this for apps that have no code signing certificate and that few people have downloaded so far. `OXLauncher.exe` has no such certificate. The warning means Windows doesn't know the app yet; it doesn't mean a virus was found. It can come back after an update, because every new version is a new file to Windows.

If you got the zip from [our Releases page](https://github.com/rOxedthe/OX/releases) and want to go on, choose **More info**, then **Run anyway**. You can check the file first, see below.

- **Smart App Control** (some Windows 11 PCs) can block unsigned apps completely, with no "Run anyway". Then OX won't run on that PC. We don't recommend turning Windows security off for OX.
- **If your antivirus names a threat**, that is a different message. Don't run the file. [Open an issue](https://github.com/rOxedthe/OX/issues) with the name it shows and the OX version. It may be a false alarm, because game mods load code into a game, and some malware does that too. We want to check it either way.

Microsoft explains the warning here: [SmartScreen reputation](https://learn.microsoft.com/windows/apps/package-and-deploy/smartscreen-reputation).

## Check your download

1. Every file on the Releases page has a `sha256` next to it.
2. In PowerShell, in the folder with the zip: `Get-FileHash .\OXLauncher-<version>.zip`
3. The two must be the same. If they aren't, delete the file.

You can also upload the zip to [VirusTotal](https://www.virustotal.com), which scans it with many antivirus programs.

## What the launcher does on your PC

| | |
| --- | --- |
| **Game folder** | Copies UE4SS (the mod loader) and the OX mods into `Splitgate 2\PortalWars2\Binaries\Win64`, and turns them on in `mods.txt`. The game's own files are not changed. |
| **UE4SS.dll** | Adds one missing check that could crash the game ([source](launcher/src/Ue4ssFix.cs)). The original stays next to it as `UE4SS.dll.pre-gcfix`. |
| **Its own data** | Settings, your pictures and unpacked updates, in `%LOCALAPPDATA%\OXLauncher`. |
| **Music folder** | Makes a folder named `OX` in your Music folder if you open it from the launcher. |
| **Registry** | Reads where Steam is installed. Writes nothing. |
| **Administrator rights** | Never asks for them. |
| **Windows startup** | Adds nothing. No service, no scheduled task. |

## What goes over the internet

| Where | When | What |
| --- | --- | --- |
| GitHub | When it looks for updates and mod packs, and when it downloads them | A normal download request with the launcher version |
| YouTube | When a song is asked for with `!play` or in the launcher | The song name that was typed; the video plays in YouTube's own player |
| OX server (`ox-brain.oxclient.workers.dev`) | When the launcher starts, and every 10 minutes while it is open | Nothing about you: it only downloads the list of songs that are banned from lobby music. Like any website, the server and its host, Cloudflare, see your IP address. |
| Discord | Only if you paste your own webhook in Settings | Match results, with the names of the players in them |
| Discord app on your PC | While Splitgate 2 is running, if the Discord app is open and "Show OX on my Discord status" is on (Settings) | Your Discord status: "Playing Splitgate 2 with OX", your OX rank, and the map and player count while you host. It goes to the Discord app through its local connection, and Discord shows it on your profile. The status has two buttons that link to the OX leaderboard (`ox-brain.oxclient.workers.dev`) and the OX Discord invite (`discord.gg`); the OX picture is loaded by Discord from the OX server. Turn it off in Settings and it is cleared. |

OX has no ads and no usage tracking, and doesn't ask for a password. The page is shown with Microsoft Edge WebView2, which is part of Windows 11 and follows your Windows privacy settings.

Match history, ratings and bans are files on the host's own PC.

## What runs in the background

- **The game mods** run inside Splitgate 2, and only while it is open.
- **One hidden PowerShell script** runs if, and only if, you set a Discord webhook: [sender.ps1](mods/OXDiscord/sender.ps1), about 40 lines. Game mods can't reach the internet themselves, so it posts the match results. It stops about 30 seconds after you close the game.
- **Nothing else.** Up to version 0.3.12 the launcher also used short hidden PowerShell scripts to install updates and the UE4SS fix. From 0.3.13 the launcher does both itself, and shows a small window while it installs an update.

## How updates are protected

Every release has a manifest signed with the OX release key, which only the owner has. The launcher ignores an update if the signature is wrong or if the zip isn't exactly the file in the manifest ([source](launcher/src/Updater.cs)). This is our own signature. Windows doesn't know it, so it doesn't stop the SmartScreen warning.

## The programs in the download

| File | Where it comes from |
| --- | --- |
| `OXLauncher.exe` | Built from [launcher/src](launcher/src) |
| `oxnative.dll` | Built from [oxnative.cpp](tools/native/oxnative.cpp): a crash fix for hosts, window title and icon. Changes the running game's memory, not its files. |
| `oxmusic.dll` | Built from [oxmusic.cpp](tools/native/oxmusic.cpp): plays your own songs |
| `UE4SS.dll`, `dwmapi.dll` | [SGL's](https://github.com/SGLifers/SGL) Splitgate build of [UE4SS](https://github.com/UE4SS-RE/RE-UE4SS), an open source mod loader |
| `Microsoft.Web.WebView2.*.dll`, `WebView2Loader.dll` | Microsoft, with Microsoft's signature |

`python tools/native/verify.py` builds the two OX DLLs again and checks that the code is the same. `python launcher/build.py` builds the launcher.

## What you should know

- OX is an **unofficial** mod project. 1047 Games doesn't make or support it, and we can't promise how they treat mods.
- **Mods are code.** Packs in the launcher's catalog are signed by OX. A pack you install from a zip file isn't, so only use one from somebody you trust.

## Remove OX

1. Close the game and the launcher.
2. In `Splitgate 2\PortalWars2\Binaries\Win64`, delete `dwmapi.dll` (or `dwmapi.dll.ox-off`) and the `ue4ss` folder. **This removes all your UE4SS mods, not only OX**, and your match history and ratings.
3. Delete the launcher's folder and `%LOCALAPPDATA%\OXLauncher`.

To only play without mods for a while, use the mods switch on the Play page.

## Found a security problem?

Use **Security > Report a vulnerability** on GitHub if it's there. Otherwise [open an issue](https://github.com/rOxedthe/OX/issues) that says you found one, without the details, and we'll arrange how to send them.
