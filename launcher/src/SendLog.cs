// OX Launcher - the "Send log" button (2026-12-18).
// Copyright (c) 2026 OX. Licensed under the Apache License 2.0 (see LICENSE and NOTICE).
//
// When something breaks for a player, OX can only fix it from that player's log. This sends the end of
// Win64\ue4ss\UE4SS.log (what the OX mods wrote) plus, when the game crashed, the crash lines of the game's own
// log, to the OX brain (POST /v1/log). Before it leaves the PC the Windows user name and user folder are cut out;
// the brain strips mail addresses, IPs, keys and long ids again and stores no IP. Only OX staff can read it,
// and the brain deletes it after 14 days. Nothing is sent unless the player presses the button.
using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading.Tasks;

namespace OXLauncher
{
    public partial class MainForm
    {
        const string BrainUrl = "https://ox-brain.oxclient.workers.dev";
        const int LogTail = 150 * 1024, CrashPart = 30 * 1024;

        // the end of a text file the game may still be writing
        static string Tail(string path, int max)
        {
            using (var f = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
            {
                long start = Math.Max(0, f.Length - max);
                f.Seek(start, SeekOrigin.Begin);
                var buf = new byte[f.Length - start];
                int got = 0, n;
                while (got < buf.Length && (n = f.Read(buf, got, buf.Length - got)) > 0) got += n;
                string t = Encoding.UTF8.GetString(buf, 0, got);
                if (start > 0) { int nl = t.IndexOf('\n'); if (nl >= 0) t = t.Substring(nl + 1); }     // start on a whole line
                return t;
            }
        }

        // 2026-12-20 (Dubl's log: 2749 "[OXCrumb]" crash markers in 10 s filled the whole 150 KB, no match left in it): read a
        // bigger piece, drop the markers except the last one (it names the mod a crash happened in), then keep the newest 150 KB.
        static string QuietTail(string path, int max)
        {
            string t = Tail(path, max * 10);
            var lines = t.Split('\n');
            int lastCrumb = -1;
            for (int i = lines.Length - 1; i >= 0; i--) if (lines[i].Contains("[OXCrumb]")) { lastCrumb = i; break; }
            var sb = new StringBuilder();
            for (int i = 0; i < lines.Length; i++)
                if (i == lastCrumb || !lines[i].Contains("[OXCrumb]")) { sb.Append(lines[i]); if (i < lines.Length - 1) sb.Append('\n'); }
            string q = sb.ToString();
            if (q.Length > max) { q = q.Substring(q.Length - max); int nl = q.IndexOf('\n'); if (nl >= 0) q = q.Substring(nl + 1); }
            return q;
        }

        // the game's own newest log: only the lines around a crash, if there was one
        static string CrashLines()
        {
            try
            {
                string dir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), @"PortalWars2\Saved\Logs");
                if (!Directory.Exists(dir)) return "";
                var newest = new DirectoryInfo(dir).GetFiles("PortalWars2*.log").OrderByDescending(x => x.LastWriteTimeUtc).FirstOrDefault();
                if (newest == null || (DateTime.UtcNow - newest.LastWriteTimeUtc).TotalHours > 24) return "";
                string t = Tail(newest.FullName, 4 * 1024 * 1024);
                int at = t.IndexOf("Critical error", StringComparison.Ordinal);
                if (at < 0) at = t.IndexOf("Unhandled Exception", StringComparison.Ordinal);
                if (at < 0) return "";
                int from = Math.Max(0, t.LastIndexOf('\n', Math.Max(0, at - 2000)) + 1);
                string part = t.Substring(from, Math.Min(CrashPart, t.Length - from));
                return "\n\n===== GAME CRASH (" + newest.Name + ", " + newest.LastWriteTime.ToString("yyyy-MM-dd HH:mm") + ") =====\n" + part;
            }
            catch { return ""; }
        }

        // cut the Windows user name / user folder out before anything leaves the PC
        static string Clean(string t)
        {
            t = Regex.Replace(t, @"([A-Za-z]:[\\/]+Users[\\/]+)[^\\/\r\n""']+", "$1<user>", RegexOptions.IgnoreCase);
            string u = Environment.UserName;
            if (!string.IsNullOrEmpty(u) && u.Length >= 3) t = Regex.Replace(t, Regex.Escape(u), "<user>", RegexOptions.IgnoreCase);
            return t.Replace("\r", "");
        }

        string MyGameName()
        {
            try
            {
                string mods = ModsDir;
                string p = mods == null ? null : Path.Combine(mods, @"MatchReporter\me.txt");
                if (p != null && File.Exists(p))
                {
                    string n = File.ReadAllText(p).Trim();
                    if (n.Length > 0 && n.ToLowerInvariant() != "player") return n.Length > 64 ? n.Substring(0, 64) : n;
                }
            }
            catch { }
            return "?";
        }

        // 2026-12-19: which OX mods build is installed, so a log shows when the launcher updated but the mods didn't
        string ModsBuild(string mods)
        {
            string inst = ReadOr(Path.Combine(mods, @"shared\OXCommon\ox_version.txt"), "none");
            string bund = ReadOr(Path.Combine(PayloadDir, "version.txt"), "none");
            return inst + (inst == bund ? "" : " (launcher has " + bund + ")");
        }

        void SendLog(object id, string note)
        {
            string mods = ModsDir;
            string path = mods == null ? null : Path.Combine(Path.GetDirectoryName(mods), "UE4SS.log");
            if (path == null || !File.Exists(path)) { Reply(id, false, null, "No game log found. Start Splitgate with OX once, then try again."); return; }
            string from = MyGameName();
            Task.Run(() =>
            {
                try
                {
                    var fi = new FileInfo(path);
                    string head = "OX Launcher " + Version + " | mods " + ModsBuild(mods) + " | log written " + fi.LastWriteTime.ToString("yyyy-MM-dd HH:mm:ss") +
                                  " | sent " + DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + " | game running: " +
                                  GameRunning() + "\n";
                    string text = Clean(head + QuietTail(path, LogTail) + CrashLines());
                    string body = json.Serialize(new Dictionary<string, object> {
                        { "version", Version }, { "from", from }, { "note", (note ?? "").Trim() }, { "text", text } });
                    ServicePointManager.SecurityProtocol = (SecurityProtocolType)3072 | (SecurityProtocolType)12288;
                    string url = (settings.ContainsKey("brainUrl") && settings["brainUrl"] is string ? (string)settings["brainUrl"] : BrainUrl).TrimEnd('/') + "/v1/log";
                    var req = (HttpWebRequest)WebRequest.Create(url);
                    req.Method = "POST"; req.ContentType = "application/json"; req.UserAgent = "OX-Launcher/" + Version;
                    req.Timeout = 30000; req.ReadWriteTimeout = 60000;
                    byte[] data = Encoding.UTF8.GetBytes(body);
                    using (var s = req.GetRequestStream()) s.Write(data, 0, data.Length);
                    string answer;
                    try { using (var resp = (HttpWebResponse)req.GetResponse()) using (var r = new StreamReader(resp.GetResponseStream())) answer = r.ReadToEnd(); }
                    catch (WebException we)
                    {
                        string why = we.Message;
                        try { using (var r = new StreamReader(we.Response.GetResponseStream())) { var e = json.Deserialize<Dictionary<string, object>>(r.ReadToEnd()); if (e.ContainsKey("error")) why = e["error"] as string; } } catch { }
                        Reply(id, false, null, "The log didn't go through: " + why); return;
                    }
                    var a = json.Deserialize<Dictionary<string, object>>(answer);
                    Reply(id, true, new Dictionary<string, object> { { "id", a.ContainsKey("id") ? a["id"] : "?" }, { "kb", text.Length / 1024 }, { "from", from } }, null);
                }
                catch (Exception ex) { Reply(id, false, null, "The log didn't go through: " + ex.Message); }
            });
        }
    }
}
