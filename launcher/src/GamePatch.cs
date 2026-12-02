// OX Launcher - Splitgate 2 patch detection and the mod loader switch.
// Copyright (c) 2026 OX. Licensed under the Apache License 2.0 (see LICENSE and NOTICE).
//
// When 1047 ships a game patch, Steam bumps the "buildid" in steamapps\appmanifest_2918300.acf.
// Game patches can move the code UE4SS hooks, so mods that worked yesterday can crash today.
// The launcher compares three builds:
//   gameBuild    - what Steam has installed now
//   testedBuild  - the build this OX release was tested on (payload\game_build.txt, written by build.py)
//   modsBuild    - the last build this PC played with mods without a crash (settings.json)
// If the game build is new to both, the Play page warns and offers "Play without mods".
//
// "Play without mods" renames Win64\dwmapi.dll (the UE4SS proxy) to dwmapi.dll.ox-off, so the game
// starts vanilla. Nothing is deleted; turning mods back on renames it back.
using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.RegularExpressions;

namespace OXLauncher
{
    public partial class MainForm
    {
        DateTime gameStartedAt;
        DateTime crashScanFrom;

        string AppManifestPath()
        {
            string g = GameDir();
            if (g == null) return null;
            // <library>\steamapps\common\Splitgate 2  ->  <library>\steamapps\appmanifest_<id>.acf
            var common = Directory.GetParent(g.TrimEnd('\\'));
            if (common == null || common.Parent == null) return null;
            return Path.Combine(common.Parent.FullName, "appmanifest_" + SteamAppId + ".acf");
        }

        Dictionary<string, string> ReadAppManifest()
        {
            var r = new Dictionary<string, string>();
            try
            {
                string p = AppManifestPath();
                if (p == null || !File.Exists(p)) return r;
                string t = File.ReadAllText(p);
                foreach (var k in new[] { "buildid", "LastUpdated", "StateFlags", "TargetBuildID" })
                {
                    var m = Regex.Match(t, "\"" + k + "\"\\s+\"([^\"]*)\"", RegexOptions.IgnoreCase);
                    if (m.Success) r[k] = m.Groups[1].Value;
                }
            }
            catch { }
            return r;
        }

        string LoaderPath { get { var w = Win64; return w == null ? null : Path.Combine(w, "dwmapi.dll"); } }
        string LoaderOffPath { get { var w = Win64; return w == null ? null : Path.Combine(w, "dwmapi.dll.ox-off"); } }
        bool ModsOff { get { var off = LoaderOffPath; return off != null && File.Exists(off) && !File.Exists(LoaderPath); } }

        void AddPatchState(Dictionary<string, object> s)
        {
            var am = ReadAppManifest();
            string build = am.ContainsKey("buildid") ? am["buildid"] : null;
            string tested = ReadOr(Path.Combine(PayloadDir, "game_build.txt"), null);
            string good = settings.ContainsKey("modsBuild") && settings["modsBuild"] != null ? settings["modsBuild"].ToString() : null;
            s["gameBuild"] = build;
            s["testedBuild"] = tested;
            s["modsBuild"] = good;
            long lu;
            if (am.ContainsKey("LastUpdated") && long.TryParse(am["LastUpdated"], out lu)) s["gameUpdated"] = lu;
            // Steam is downloading a patch right now (TargetBuildID ahead of buildid, or update flags set)
            string target = am.ContainsKey("TargetBuildID") ? am["TargetBuildID"] : null;
            s["gameUpdating"] = target != null && target != "0" && build != null && target != build;
            s["gamePatched"] = build != null && build != tested && build != good && (tested != null || good != null);
            s["modsOff"] = ModsOff;
            s["lastCrash"] = settings.ContainsKey("lastCrash") ? settings["lastCrash"] : null;
        }

        object SetLoader(bool on)
        {
            if (GameRunning()) throw new Exception("Close Splitgate 2 first.");
            string dll = LoaderPath, off = LoaderOffPath;
            if (dll == null) throw new Exception("Game not found.");
            if (on)
            {
                if (File.Exists(off))
                {
                    if (File.Exists(dll)) File.Delete(off);   // something (SGL) reinstalled it meanwhile: keep theirs
                    else File.Move(off, dll);
                }
                if (!File.Exists(dll)) throw new Exception("UE4SS isn't installed yet. Press Install OX first.");
            }
            else
            {
                if (!File.Exists(dll)) return State();
                if (File.Exists(off)) File.Delete(off);
                File.Move(dll, off);
            }
            return State();
        }

        object AckBuild()
        {
            var am = ReadAppManifest();
            if (!am.ContainsKey("buildid")) throw new Exception("Couldn't read the game build from Steam.");
            settings["modsBuild"] = am["buildid"];
            settings.Remove("lastCrash");
            SaveSettings();
            return State();
        }

        // Called by the poll timer when the game starts or stops.
        void OnGameRunningChanged(bool running)
        {
            if (running)
            {
                gameStartedAt = DateTime.Now;
                crashScanFrom = DateTime.Now.AddSeconds(-5);
                return;
            }
            if (gameStartedAt == default(DateTime)) return;
            var played = DateTime.Now - gameStartedAt;
            gameStartedAt = default(DateTime);
            if (ModsOff || !File.Exists(LoaderPath ?? "")) return;   // vanilla run says nothing about mods

            string crash = NewestCrashSince(crashScanFrom);
            if (crash != null)
            {
                settings["lastCrash"] = new Dictionary<string, object> {
                    { "time", DateTime.Now.ToString("yyyy-MM-dd HH:mm") }, { "build", ReadAppManifest().ContainsKey("buildid") ? ReadAppManifest()["buildid"] : "" },
                    { "file", crash }, { "minutes", (int)played.TotalMinutes } };
                SaveSettings();
                Emit("crash", settings["lastCrash"]);
            }
            else if (played.TotalSeconds >= 90)
            {
                // a clean session with mods on: this build is good for this PC
                var am = ReadAppManifest();
                if (am.ContainsKey("buildid")) { settings["modsBuild"] = am["buildid"]; settings.Remove("lastCrash"); SaveSettings(); }
            }
        }

        // Splitgate's crash reporter writes a folder per crash under %LOCALAPPDATA%\PortalWars2\.sentry-native\reports
        static string NewestCrashSince(DateTime since)
        {
            try
            {
                string dir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), @"PortalWars2\.sentry-native\reports");
                if (!Directory.Exists(dir)) return null;
                var hit = Directory.GetFileSystemEntries(dir)
                    .Select(p => new { p, t = File.GetLastWriteTime(p) })
                    .Where(x => x.t >= since).OrderByDescending(x => x.t).FirstOrDefault();
                return hit == null ? null : Path.GetFileName(hit.p);
            }
            catch { return null; }
        }
    }
}
