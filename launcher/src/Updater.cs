// OX Launcher - signed self-updater.
// Copyright (c) 2026 OX. Licensed under the Apache License 2.0 (see LICENSE and NOTICE).
//
// Every GitHub release carries three assets:
//   manifest.json      { version, ox, date, zip, sha256, size, notes: [ {version, date, title, items[]} ] }
//   manifest.json.sig  base64 RSA-SHA256 (PKCS#1 v1.5) signature over the exact manifest bytes
//   OXLauncher-<v>.zip the build
// The launcher only trusts a manifest signed by the OX release key (public half in BuildInfo.cs;
// the private half never leaves the owner's PC). The zip is then checked against the signed sha256.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Threading.Tasks;

namespace OXLauncher
{
    // The second half of an update. Runs from the unpacked new version, in a small window that says what it does.
    static class UpdateSwap
    {
        public static int Run(string oldPid, string dst)
        {
            string src = AppDomain.CurrentDomain.BaseDirectory.TrimEnd('\\'), exe = Path.Combine(dst, "OXLauncher.exe");
            if (!File.Exists(exe) || string.Equals(Path.GetFullPath(dst).TrimEnd('\\'), src, StringComparison.OrdinalIgnoreCase)) return 2;
            bool ok = false;
            using (var f = new System.Windows.Forms.Form { Text = "OX Launcher", Width = 340, Height = 120, ControlBox = false, TopMost = true,
                FormBorderStyle = System.Windows.Forms.FormBorderStyle.FixedDialog, StartPosition = System.Windows.Forms.FormStartPosition.CenterScreen })
            {
                f.Controls.Add(new System.Windows.Forms.Label { Text = "Installing the update...", Dock = System.Windows.Forms.DockStyle.Fill, TextAlign = System.Drawing.ContentAlignment.MiddleCenter });
                f.Shown += async (s, e) =>
                {
                    ok = await Task.Run(() =>
                    {
                        int pid;
                        try { if (int.TryParse(oldPid, out pid)) using (var p = Process.GetProcessById(pid)) p.WaitForExit(30000); } catch { }      // already gone
                        return CopyOver(src, dst, 30);   // 2026-12-19 (kup): 10 s was not enough once; antivirus / WebView2 closing
                    });
                    f.Close();
                };
                System.Windows.Forms.Application.Run(f);
            }
            Process.Start(new ProcessStartInfo(exe, ok ? "--updated" : "--update-failed \"" + (LastStuck ?? "").Replace("\"", "'") + "\"") { UseShellExecute = false, WorkingDirectory = dst });
            return ok ? 0 : 1;
        }

        public static string LastStuck;    // the file that couldn't be replaced and why (shown in the failure message)
        // Copies every file; one that is still in use is tried again once a second. Files only the old version had stay.
        public static bool CopyOver(string src, string dst, int tries)
        {
            foreach (var f in Directory.GetFiles(src, "*", SearchOption.AllDirectories))
            {
                string to = Path.Combine(dst, f.Substring(src.Length + 1));
                for (int i = 1; ; i++)
                {
                    try { Directory.CreateDirectory(Path.GetDirectoryName(to)); File.Copy(f, to, true); break; }
                    catch (Exception e) { if (i >= tries) { LastStuck = f.Substring(src.Length + 1) + ": " + e.Message; return false; } System.Threading.Thread.Sleep(1000); }
                }
            }
            return true;
        }

        // Unpacked updates (about 100 MB each) and the PowerShell script that versions up to 0.3.12 used.
        public static void CleanUp(string dataDir)
        {
            Task.Run(() =>
            {
                System.Threading.Thread.Sleep(8000);       // the swap above may still be closing
                try { string d = Path.Combine(dataDir, "staging"); if (Directory.Exists(d)) Directory.Delete(d, true); } catch { }
                try { File.Delete(Path.Combine(dataDir, "apply_update.ps1")); } catch { }
            });
        }
    }

    public partial class MainForm
    {
        Dictionary<string, object> verifiedManifest;
        bool updating;

        // Testing only: OX_UPDATE_TEST=http://127.0.0.1:<port> serves manifest/sig/zip from a local folder.
        // Localhost only, and the release-key signature is still required.
        static string TestBase
        {
            get
            {
                string t = Environment.GetEnvironmentVariable("OX_UPDATE_TEST");
                return t != null && (t.StartsWith("http://127.0.0.1:") || t.StartsWith("http://localhost:")) ? t.TrimEnd('/') : null;
            }
        }
        static string ReleaseUrl(string file) { return TestBase != null ? TestBase + "/" + file : "https://github.com/" + BuildInfo.Repo + "/releases/latest/download/" + file; }
        static string AssetUrl(string ver, string file) { return TestBase != null ? TestBase + "/" + file : "https://github.com/" + BuildInfo.Repo + "/releases/download/v" + ver + "/" + file; }
        static bool RepoConfigured { get { return BuildInfo.PublicKeyXml.Length > 100 && (TestBase != null || (BuildInfo.Repo.Contains("/") && !BuildInfo.Repo.StartsWith("OWNER/"))); } }

        static byte[] Fetch(string url, Action<long, long> progress)
        {
            ServicePointManager.SecurityProtocol = (SecurityProtocolType)3072 | (SecurityProtocolType)12288;   // TLS 1.2 | 1.3
            var req = (HttpWebRequest)WebRequest.Create(url);
            req.UserAgent = "OX-Launcher/" + Version;
            req.Timeout = 20000; req.ReadWriteTimeout = 60000;
            using (var resp = (HttpWebResponse)req.GetResponse())
            using (var s = resp.GetResponseStream())
            using (var ms = new MemoryStream())
            {
                long total = resp.ContentLength, done = 0; var buf = new byte[65536]; int n;
                while ((n = s.Read(buf, 0, buf.Length)) > 0)
                {
                    ms.Write(buf, 0, n); done += n;
                    if (ms.Length > 512L * 1024 * 1024) throw new Exception("Download too large.");
                    if (progress != null) progress(done, total);
                }
                return ms.ToArray();
            }
        }

        static bool VerifySignature(byte[] data, string sigB64)
        {
            byte[] sig;
            try { sig = Convert.FromBase64String(sigB64.Trim()); } catch { return false; }
            using (var rsa = new RSACng())
            {
                rsa.FromXmlString(BuildInfo.PublicKeyXml);
                return rsa.VerifyData(data, sig, HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1);
            }
        }

        static int CompareVersions(string a, string b)
        {
            Version va, vb;
            if (!System.Version.TryParse(a ?? "", out va)) va = new Version(0, 0);
            if (!System.Version.TryParse(b ?? "", out vb)) vb = new Version(0, 0);
            return va.CompareTo(vb);
        }

        void CheckUpdate(object id)
        {
            Task.Run(() =>
            {
                var r = new Dictionary<string, object> { { "configured", RepoConfigured }, { "current", Version } };
                try
                {
                    if (!RepoConfigured) { Reply(id, true, r, null); return; }
                    byte[] man = Fetch(ReleaseUrl("manifest.json"), null);
                    string sig = Encoding.ASCII.GetString(Fetch(ReleaseUrl("manifest.json.sig"), null));
                    if (!VerifySignature(man, sig)) throw new Exception("The update isn't signed by the OX release key. Ignored.");
                    var m = json.Deserialize<Dictionary<string, object>>(Encoding.UTF8.GetString(man));
                    string latest = m.ContainsKey("version") ? m["version"] as string : null;
                    r["latest"] = latest;
                    r["available"] = CompareVersions(latest, Version) > 0;
                    r["size"] = m.ContainsKey("size") ? m["size"] : null;
                    var notes = new List<object>();
                    if (m.ContainsKey("notes") && m["notes"] is System.Collections.ArrayList)
                        foreach (var o in (System.Collections.ArrayList)m["notes"])
                        {
                            var d = o as Dictionary<string, object>;
                            if (d != null && CompareVersions(d.ContainsKey("version") ? d["version"] as string : null, Version) > 0) notes.Add(d);
                        }
                    r["notes"] = notes;
                    verifiedManifest = m;
                    Reply(id, true, r, null);
                }
                catch (Exception ex) { r["error"] = ex.Message; Reply(id, true, r, null); }
            });
        }

        void ApplyUpdate(object id)
        {
            if (updating) { Reply(id, false, null, "Already updating."); return; }
            var m = verifiedManifest;
            if (m == null) { Reply(id, false, null, "Check for updates first."); return; }
            updating = true;
            Task.Run(() =>
            {
                try
                {
                    string ver = (string)m["version"], zipName = (string)m["zip"], sha = ((string)m["sha256"]).ToLowerInvariant();
                    if (zipName.IndexOfAny(new[] { '/', '\\' }) >= 0 || !zipName.EndsWith(".zip")) throw new Exception("Bad manifest.");
                    // fail early if we can't write next to the exe (e.g. installed under Program Files)
                    string probe = Path.Combine(appDir, ".write-test");
                    try { File.WriteAllText(probe, "x"); File.Delete(probe); }
                    catch { throw new Exception("Can't write to " + appDir + ". Move the OX Launcher folder somewhere in your user folder (e.g. Documents) and try again."); }

                    Emit("update.progress", new Dictionary<string, object> { { "stage", "download" }, { "pct", 0 } });
                    int lastPct = -1;
                    byte[] zip = Fetch(AssetUrl(ver, zipName), (done, total) =>
                    {
                        int pct = total > 0 ? (int)(done * 100 / total) : 0;
                        if (pct != lastPct) { lastPct = pct; Emit("update.progress", new Dictionary<string, object> { { "stage", "download" }, { "pct", pct } }); }
                    });
                    string got;
                    using (var h = SHA256.Create()) got = BitConverter.ToString(h.ComputeHash(zip)).Replace("-", "").ToLowerInvariant();
                    if (got != sha) throw new Exception("Download is corrupted or was tampered with (checksum mismatch).");

                    Emit("update.progress", new Dictionary<string, object> { { "stage", "install" }, { "pct", 100 } });
                    string stage = Path.Combine(dataDir, "staging", ver);
                    if (Directory.Exists(stage)) Directory.Delete(stage, true);
                    Directory.CreateDirectory(stage);
                    string root = Path.GetFullPath(stage) + "\\";
                    using (var za = new ZipArchive(new MemoryStream(zip), ZipArchiveMode.Read))
                        foreach (var e in za.Entries)
                        {
                            string full = Path.GetFullPath(Path.Combine(stage, e.FullName));
                            if (!full.StartsWith(root, StringComparison.OrdinalIgnoreCase)) throw new Exception("Bad archive.");
                            if (e.FullName.EndsWith("/")) { Directory.CreateDirectory(full); continue; }
                            Directory.CreateDirectory(Path.GetDirectoryName(full));
                            e.ExtractToFile(full, true);
                        }
                    string src = Directory.Exists(Path.Combine(stage, "OXLauncher")) ? Path.Combine(stage, "OXLauncher") : stage;
                    if (!File.Exists(Path.Combine(src, "OXLauncher.exe"))) throw new Exception("Update archive has no OXLauncher.exe.");

                    // Swap after we exit: the new launcher (just checked against the signed sha256) copies itself over the old one.
                    var psi = new ProcessStartInfo(Path.Combine(src, "OXLauncher.exe"),
                        "--apply-update " + Process.GetCurrentProcess().Id + " \"" + appDir.TrimEnd('\\') + "\"") { UseShellExecute = false, WorkingDirectory = src };
                    Process.Start(psi);
                    Reply(id, true, "restarting", null);
                    BeginInvoke(new Action(() => { var t = new System.Windows.Forms.Timer { Interval = 600 }; t.Tick += (s, e) => Close(); t.Start(); }));
                }
                catch (Exception ex) { updating = false; Reply(id, false, null, ex.Message); }
            });
        }

        object LocalNotes()
        {
            string p = Path.Combine(appDir, @"ui\patchnotes.json");
            return File.Exists(p) ? json.DeserializeObject(File.ReadAllText(p)) : null;
        }
    }
}
