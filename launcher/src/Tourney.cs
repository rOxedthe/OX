// OX Launcher - Tournament page (2026-12-25).
// Copyright (c) 2026 OX. Licensed under the Apache License 2.0 (see LICENSE and NOTICE).
//
// Player: types the personal code from Discord and presses "Check my PC". The launcher gets a list of known cheat and macro programs
// from the OX brain, compares it with the programs running on this PC and sends back only WHICH ENTRIES of that list matched, never the
// names of other programs, files or windows. It repeats that every 5 minutes until the player presses Stop or the tournament is over.
// Nothing is installed, no file is opened except a running program's own version text, nothing runs before the player presses the button.
// Organiser: with the personal code from /tourney launcher the page creates and runs tournaments. The code is stored encrypted for this
// Windows user; what it may do is decided by the OX brain and Discord every time, not here.
// Host: with the host code every finished match report MatchReporter saves (Mods\MatchReporter\matches\*.json) goes to that tournament.
using System;
using System.Collections;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Net;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Threading.Tasks;

namespace OXLauncher
{
    // the comparing, on its own so it can be tested without the launcher
    public static class PcCheck
    {
        delegate bool WndProc(IntPtr h, IntPtr l);
        [DllImport("user32.dll")] static extern bool EnumWindows(WndProc cb, IntPtr l);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr h, StringBuilder s, int max);

        public static bool Hit(string pattern, string name)
        {
            if (string.IsNullOrEmpty(pattern) || string.IsNullOrEmpty(name)) return false;
            return pattern.EndsWith("*") ? pattern.Length > 3 && name.StartsWith(pattern.Substring(0, pattern.Length - 1), StringComparison.OrdinalIgnoreCase)
                                         : string.Equals(pattern, name, StringComparison.OrdinalIgnoreCase);
        }

        // names of what runs: the program's name and, so a renamed one is still seen, the name it was built with
        public static HashSet<string> Programs()
        {
            var set = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach (var p in Process.GetProcesses())
                using (p)
                {
                    try { set.Add(p.ProcessName); } catch { }
                    try
                    {
                        var v = p.MainModule.FileVersionInfo;        // not allowed for Windows' own and admin programs: the name above still counts
                        if (!string.IsNullOrEmpty(v.OriginalFilename)) set.Add(Path.GetFileNameWithoutExtension(v.OriginalFilename.Trim()));
                    }
                    catch { }
                }
            return set;
        }

        public static HashSet<string> WindowKinds()
        {
            var set = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            EnumWindows((h, l) => { var s = new StringBuilder(256); if (GetClassName(h, s, 256) > 0) set.Add(s.ToString()); return true; }, IntPtr.Zero);
            return set;
        }

        static IEnumerable<string> Texts(Dictionary<string, object> r, string k)
        {
            var l = r.ContainsKey(k) ? r[k] as IEnumerable : null;
            return l == null ? new string[0] : l.Cast<object>().Select(x => x as string).Where(x => x != null);
        }

        public static List<int> Run(IEnumerable rules, HashSet<string> programs, HashSet<string> windows)
        {
            var found = new List<int>();
            int i = -1;
            foreach (var o in rules)
            {
                i++;
                var r = o as Dictionary<string, object>;
                if (r == null) continue;
                if (Texts(r, "p").Any(p => programs.Any(n => Hit(p, n))) || Texts(r, "w").Any(w => windows.Any(n => Hit(w, n)))) found.Add(i);
            }
            return found;
        }
    }

    public partial class MainForm
    {
        System.Windows.Forms.Timer tyTimer;
        string tyCode;                       // set while the check repeats
        int tyBusy, tyHostBusy;
        DateTime tyNext = DateTime.MinValue;

        class BrainError : Exception { public int Code; public BrainError(int c, string m) : base(m) { Code = c; } }

        Dictionary<string, object> TyCall(string method, string path, string body, string key, int wait = 20000)
        {
            ServicePointManager.SecurityProtocol = (SecurityProtocolType)3072 | (SecurityProtocolType)12288;
            string url = (settings.ContainsKey("brainUrl") && settings["brainUrl"] is string ? (string)settings["brainUrl"] : BrainUrl).TrimEnd('/') + "/v1/tourney/" + path;
            var req = (HttpWebRequest)WebRequest.Create(url);
            req.Method = method; req.UserAgent = "OX-Launcher/" + Version; req.Timeout = wait; req.ReadWriteTimeout = wait;
            if (key != null) req.Headers["Authorization"] = "Bearer " + key;
            try
            {
                if (body != null)
                {
                    req.ContentType = "application/json";
                    byte[] d = Encoding.UTF8.GetBytes(body);
                    using (var s = req.GetRequestStream()) s.Write(d, 0, d.Length);
                }
                using (var resp = (HttpWebResponse)req.GetResponse())
                using (var r = new StreamReader(resp.GetResponseStream())) return json.Deserialize<Dictionary<string, object>>(r.ReadToEnd());
            }
            catch (WebException we)
            {
                var hr = we.Response as HttpWebResponse;
                if (hr == null) throw new BrainError(0, "No connection to the OX server. Try again in a minute.");
                string why = we.Message;
                try { using (var r = new StreamReader(hr.GetResponseStream())) { var e = json.Deserialize<Dictionary<string, object>>(r.ReadToEnd()); if (e.ContainsKey("error")) why = e["error"] as string; } } catch { }
                if (hr.StatusCode == HttpStatusCode.NotFound && why == "not found") why = "Tournaments aren't switched on at the OX server yet. Try again later.";
                throw new BrainError((int)hr.StatusCode, why);
            }
        }

        Dictionary<string, object> TyCheckOnce(string code)
        {
            var info = TyCall("GET", "check?code=" + Uri.EscapeDataString(code), null, null);
            var found = PcCheck.Run((info.ContainsKey("rules") ? info["rules"] as IEnumerable : null) ?? new object[0], PcCheck.Programs(), PcCheck.WindowKinds());
            var r = TyCall("POST", "check", json.Serialize(new Dictionary<string, object> { { "code", code }, { "found", found } }), null);
            r["at"] = DateTime.Now.ToString("HH:mm");
            return r;
        }

        void TyStart()
        {
            if (tyTimer != null) return;
            tyTimer = new System.Windows.Forms.Timer { Interval = 10000 };
            tyTimer.Tick += (s, e) => TyTick();
            tyTimer.Start();
        }

        void TourneyCheck(object id, string code)
        {
            code = (code ?? "").Trim().ToUpperInvariant();
            if (code.Length < 6) throw new Exception("Type your code. In Discord, press My code on the tournament post.");
            Task.Run(() =>
            {
                try
                {
                    var r = TyCheckOnce(code);
                    BeginInvoke(new Action(() =>
                    {
                        bool over = r.ContainsKey("over");
                        tyCode = over ? null : code; tyNext = DateTime.UtcNow.AddMinutes(5);
                        settings["tourneyCode"] = code; SaveSettings();
                        if (!over) TyStart();
                        Reply(id, true, r, null);
                    }));
                }
                catch (Exception ex) { Reply(id, false, null, ex.Message); }
            });
        }

        void TyTick()
        {
            string code = tyCode;
            if (code != null && DateTime.UtcNow >= tyNext && System.Threading.Interlocked.Exchange(ref tyBusy, 1) == 0)
            {
                tyNext = DateTime.UtcNow.AddMinutes(5);
                Task.Run(() =>
                {
                    Dictionary<string, object> r;
                    try { r = TyCheckOnce(code); }
                    catch (Exception ex)
                    {
                        var b = ex as BrainError;
                        r = new Dictionary<string, object> { { "problem", ex.Message }, { "over", b != null && (b.Code == 403 || b.Code == 404) } };
                    }
                    finally { System.Threading.Interlocked.Exchange(ref tyBusy, 0); }
                    try
                    {
                        BeginInvoke(new Action(() =>
                        {
                            if (tyCode != code) return;              // stopped meanwhile
                            if (r.ContainsKey("over") && true.Equals(r["over"])) tyCode = null;
                            Emit("tourney", r);
                        }));
                    }
                    catch (InvalidOperationException) { }            // launcher is closing
                });
            }
            TyHostTick();
        }

        // ---------- host ----------
        string TyHostCode { get { return settings.ContainsKey("tourneyHost") ? settings["tourneyHost"] as string : null; } }

        void TourneyHost(object id, string code)
        {
            code = (code ?? "").Trim();
            if (code == "") { settings.Remove("tourneyHost"); SaveSettings(); Reply(id, true, new Dictionary<string, object> { { "off", true } }, null); return; }
            Task.Run(() =>
            {
                try
                {
                    var r = TyCall("GET", "host", null, code);
                    BeginInvoke(new Action(() =>
                    {
                        if (TyHostCode != code) { settings["tourneyHost"] = code; settings["tourneySent"] = DateTime.UtcNow.ToString("o"); SaveSettings(); }     // only matches from now on
                        TyStart();
                        Reply(id, true, r, null);
                    }));
                }
                catch (Exception ex) { Reply(id, false, null, ex.Message); }
            });
        }

        void TyHostTick()
        {
            string code = TyHostCode, mods = ModsDir;
            if (code == null || mods == null) return;
            string dir = Path.Combine(mods, @"MatchReporter\matches");
            DateTime since;
            if (!Directory.Exists(dir) || !DateTime.TryParse(settings.ContainsKey("tourneySent") ? settings["tourneySent"] as string : null, null, System.Globalization.DateTimeStyles.RoundtripKind, out since)) return;
            // the oldest one not sent yet; 3 s old at least, so the game is done writing it
            var file = new DirectoryInfo(dir).GetFiles("*.json").Where(f => f.LastWriteTimeUtc > since && (DateTime.UtcNow - f.LastWriteTimeUtc).TotalSeconds > 3).OrderBy(f => f.LastWriteTimeUtc).FirstOrDefault();
            if (file == null || System.Threading.Interlocked.Exchange(ref tyHostBusy, 1) != 0) return;
            DateTime stamp = file.LastWriteTimeUtc;
            Task.Run(() =>
            {
                var note = new Dictionary<string, object> { { "file", file.Name } };
                bool done = true;
                try { foreach (var kv in TyCall("POST", "match", File.ReadAllText(file.FullName, Encoding.UTF8), code)) note[kv.Key] = kv.Value; }
                catch (BrainError ex) { note["problem"] = ex.Message; done = ex.Code >= 400 && ex.Code < 500 && ex.Code != 429; note["dead"] = ex.Code == 401; }      // no connection or server trouble: again in 10 s
                catch (Exception ex) { note["problem"] = ex.Message; done = false; }
                finally { System.Threading.Interlocked.Exchange(ref tyHostBusy, 0); }
                try
                {
                    BeginInvoke(new Action(() =>
                    {
                        if (TyHostCode != code) return;
                        if (done) settings["tourneySent"] = stamp.ToString("o");
                        if (note.ContainsKey("dead") && true.Equals(note["dead"])) settings.Remove("tourneyHost");
                        if (done) SaveSettings();
                        Emit("tourneyHost", note);
                    }));
                }
                catch (InvalidOperationException) { }
            });
        }

        // ---------- organiser ----------
        string TyKey
        {
            get
            {
                try { return settings.ContainsKey("tourneyOrg") ? Encoding.UTF8.GetString(ProtectedData.Unprotect(Convert.FromBase64String((string)settings["tourneyOrg"]), null, DataProtectionScope.CurrentUser)) : null; }
                catch { return null; }               // copied from another PC or user: type it again
            }
        }

        void TourneyKey(object id, string key)
        {
            key = (key ?? "").Trim();
            if (key == "") { settings.Remove("tourneyOrg"); SaveSettings(); Reply(id, true, null, null); return; }
            Task.Run(() =>
            {
                try
                {
                    var r = TyCall("GET", "org", null, key);
                    BeginInvoke(new Action(() =>
                    {
                        settings["tourneyOrg"] = Convert.ToBase64String(ProtectedData.Protect(Encoding.UTF8.GetBytes(key), null, DataProtectionScope.CurrentUser)); SaveSettings();
                        Reply(id, true, r, null);
                    }));
                }
                catch (Exception ex) { Reply(id, false, null, ex.Message); }
            });
        }

        // the page's reads and buttons: only these three addresses
        void TourneyApi(object id, Dictionary<string, object> a)
        {
            string what = Str(a, "what"), body = a.ContainsKey("body") && a["body"] != null ? json.Serialize(a["body"]) : null, key = null, path;
            if (what == "view") { path = "view?code=" + Uri.EscapeDataString(Str(a, "code").Trim()); body = null; }
            else if (what == "act" && body != null) path = "act";
            else if (what == "org")
            {
                key = TyKey;
                if (key == null) throw new Exception("Type your organiser code first.");
                path = "org" + (body == null && Str(a, "id") != "" ? "?id=" + Uri.EscapeDataString(Str(a, "id")) : "");
            }
            else throw new Exception("unknown");
            Task.Run(() =>
            {
                try { Reply(id, true, TyCall(body == null ? "GET" : "POST", path, body, key, 90000), null); }
                catch (Exception ex) { Reply(id, false, null, ex.Message); }
            });
        }

        object TourneyState()
        {
            if (TyHostCode != null) TyStart();
            return new Dictionary<string, object> { { "code", settings.ContainsKey("tourneyCode") ? settings["tourneyCode"] : "" }, { "running", tyCode != null }, { "host", TyHostCode != null }, { "org", TyKey != null } };
        }
    }
}
