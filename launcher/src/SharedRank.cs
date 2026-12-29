// OX Launcher - one RP for everyone (2026-12-29).
// Copyright (c) 2026 OX. Licensed under the Apache License 2.0 (see LICENSE and NOTICE).
//
// Every PC used to keep its own ranks. Now the OX server's leaderboard is the truth:
//  - while the game runs, its three boards are saved to MatchReporter\shared-<ladder>.txt, where the MatchReporter mod reads them;
//  - a host that OX staff gave a host key sends the results of the matches they host (MatchReporter\outbox\*.json).
// A PC with the OXBrain mod does both by itself, so this stays off there.
using System;
using System.Collections;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

namespace OXLauncher
{
    public partial class MainForm
    {
        System.Windows.Forms.Timer rankTimer;
        int rankBusy;
        DateTime rankNext = DateTime.MinValue;

        void RankStart()
        {
            rankTimer = new System.Windows.Forms.Timer { Interval = 10000 };
            rankTimer.Tick += (s, e) => RankTick();
            rankTimer.Start();
            RankTick();
        }

        void RankTick()
        {
            string mods = ModsDir, mr = mods == null ? null : Path.Combine(mods, "MatchReporter");
            if (mr == null || !Directory.Exists(mr) || Directory.Exists(Path.Combine(mods, "OXBrain"))) return;
            string key = HostKeyGet(), url = RankUrl();
            bool pull = DateTime.UtcNow >= rankNext && (GameRunning() || rankNext == DateTime.MinValue);
            if (key == null && !pull) return;
            if (Interlocked.Exchange(ref rankBusy, 1) != 0) return;
            if (pull) rankNext = DateTime.UtcNow.AddSeconds(60);
            Task.Run(() =>
            {
                try
                {
                    if (key != null) RankSend(mr, url, key);
                    if (pull) RankPull(mr, url);
                }
                catch { }                                    // offline: tried again later
                finally { Interlocked.Exchange(ref rankBusy, 0); }
            });
        }

        string RankUrl() { return (settings.ContainsKey("brainUrl") && settings["brainUrl"] is string ? (string)settings["brainUrl"] : BrainUrl).TrimEnd('/'); }

        // returns the HTTP status (0 = no connection)
        static int RankCall(string method, string url, byte[] body, string key, out string answer)
        {
            answer = "";
            ServicePointManager.SecurityProtocol = (SecurityProtocolType)3072 | (SecurityProtocolType)12288;
            var req = (HttpWebRequest)WebRequest.Create(url);
            req.Method = method; req.UserAgent = "OX-Launcher/" + Version; req.Timeout = 20000; req.ReadWriteTimeout = 20000;
            if (key != null) req.Headers["Authorization"] = "Bearer " + key;
            try
            {
                if (body != null) { req.ContentType = "application/json; charset=utf-8"; using (var s = req.GetRequestStream()) s.Write(body, 0, body.Length); }
                using (var resp = (HttpWebResponse)req.GetResponse())
                using (var r = new StreamReader(resp.GetResponseStream(), Encoding.UTF8)) { answer = r.ReadToEnd(); return (int)resp.StatusCode; }
            }
            catch (WebException we)
            {
                var hr = we.Response as HttpWebResponse;
                if (hr == null) return 0;
                using (hr) return (int)hr.StatusCode;
            }
        }

        static string OneCell(object o) { return Convert.ToString(o, System.Globalization.CultureInfo.InvariantCulture).Replace('|', '/').Replace('\r', ' ').Replace('\n', ' '); }

        void RankPull(string mr, string url)
        {
            foreach (string ladder in new[] { "br", "team", "ffa" })
            {
                string answer;
                if (RankCall("GET", url + "/v1/leaderboard?limit=500&ladder=" + ladder, null, null, out answer) != 200) continue;
                var d = new System.Web.Script.Serialization.JavaScriptSerializer { MaxJsonLength = 16 * 1024 * 1024 }.Deserialize<Dictionary<string, object>>(answer);
                var rows = d.ContainsKey("players") ? d["players"] as IEnumerable : null;
                if (rows == null) continue;
                var sb = new StringBuilder("# OX shared leaderboard\n# at " + DateTimeOffset.UtcNow.ToUnixTimeSeconds() + (d.ContainsKey("season") ? " season " + OneCell(d["season"]) : "") + "\n");
                int n = 0;
                foreach (object o in rows)
                {
                    var p = o as Dictionary<string, object>;
                    if (p == null || !p.ContainsKey("name") || !p.ContainsKey("rp") || !p.ContainsKey("pos")) continue;
                    sb.Append(OneCell(p["pos"])).Append(" | ").Append(OneCell(p["name"])).Append(" | ").Append(OneCell(p["rp"])).Append(" |\n"); n++;
                }
                if (n == 0 && !d.ContainsKey("season")) continue;      // an empty board is real right after a reset
                string f = Path.Combine(mr, "shared-" + ladder + ".txt"), t = f + ".tmp";
                File.WriteAllText(t, sb.ToString(), new UTF8Encoding(false));
                if (File.Exists(f)) File.Replace(t, f, null); else File.Move(t, f);
            }
        }

        static void RankSend(string mr, string url, string key)
        {
            string box = Path.Combine(mr, "outbox");
            Directory.CreateDirectory(box);                  // the mod only writes results when this folder exists
            foreach (string f in Directory.GetFiles(box, "*.json").OrderBy(x => x))
            {
                if ((DateTime.UtcNow - File.GetLastWriteTimeUtc(f)).TotalSeconds < 3) continue;      // still being written
                string answer;
                int code = RankCall("POST", url + "/v1/match", File.ReadAllBytes(f), key, out answer);
                if (code == 200) File.Delete(f);
                else if (code == 400)                        // the server can't use this one: keep it, don't try again
                {
                    string bad = Path.Combine(box, "refused");
                    Directory.CreateDirectory(bad);
                    string to = Path.Combine(bad, Path.GetFileName(f));
                    if (File.Exists(to)) File.Delete(to);
                    File.Move(f, to);
                }
                else return;                                 // no connection, busy, or the key was taken away: keep them all
            }
        }

        string HostKeyGet()
        {
            try
            {
                string v = settings.ContainsKey("hostKey") ? settings["hostKey"] as string : null;
                return string.IsNullOrEmpty(v) ? null : Encoding.UTF8.GetString(ProtectedData.Unprotect(Convert.FromBase64String(v), null, DataProtectionScope.CurrentUser));
            }
            catch { return null; }
        }

        void HostKeySet(object id, string key)
        {
            key = (key ?? "").Trim();
            if (key == "") { settings.Remove("hostKey"); SaveSettings(); Reply(id, true, new Dictionary<string, object> { { "on", false } }, null); return; }
            string url = RankUrl();
            Task.Run(() =>
            {
                string answer;
                int code = 0;
                try { code = RankCall("POST", url + "/v1/match", Encoding.UTF8.GetBytes("{}"), key, out answer); } catch { }
                if (code != 400)                             // 400 = the key is good, only the empty test result isn't
                {
                    Reply(id, false, null, code == 401 ? "That host key isn't valid. Ask the OX team for a new one." : "No connection to the OX server. Try again in a minute.");
                    return;
                }
                BeginInvoke(new Action(() =>
                {
                    settings["hostKey"] = Convert.ToBase64String(ProtectedData.Protect(Encoding.UTF8.GetBytes(key), null, DataProtectionScope.CurrentUser)); SaveSettings();
                    Reply(id, true, new Dictionary<string, object> { { "on", true } }, null);
                    RankTick();
                }));
            });
        }
    }
}
