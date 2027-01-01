// OX Launcher. Copyright (c) 2026 OX. Licensed under the Apache License 2.0 (see LICENSE and NOTICE).
// OX Launcher - native host. A borderless WinForms window with a WebView2 page (ui\index.html).
// The page talks to this host with JSON messages: {id, cmd, args} -> {id, ok, data | error}.
// Host-initiated events: {event, data}.
//
// Built with the C# 5 compiler that ships with Windows (.NET Framework 4.8), see build.ps1.
// So: no string interpolation, no ?. operator, no nameof.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using System.Windows.Forms;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.WinForms;

namespace OXLauncher
{
    static class Program
    {
        [STAThread]
        static int Main(string[] args)
        {
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            if (args.Length == 3 && args[0] == "--apply-update") return UpdateSwap.Run(args[1], args[2]);      // see Updater.cs
            int uf = Array.IndexOf(args, "--update-failed");
            if (uf >= 0)
                MessageBox.Show("The update couldn't be copied. Close other OX Launcher windows and open the launcher again (it tries the update again), or download the new version from GitHub." +
                    (uf + 1 < args.Length && args[uf + 1] != "" ? "\n\nStuck file: " + args[uf + 1] : ""),
                    "OX Launcher", MessageBoxButtons.OK, MessageBoxIcon.Warning);
            Application.Run(new MainForm());
            return 0;
        }
    }

    public partial class MainForm : Form
    {
        public const string Version = "0.3.35";
        const string GameExe = "PortalWars2-Win64-Shipping";
        const string SteamAppId = "2918300";

        readonly WebView2 web = new WebView2();
        readonly JavaScriptSerializer json = new JavaScriptSerializer { MaxJsonLength = 64 * 1024 * 1024 };
        readonly string appDir = AppDomain.CurrentDomain.BaseDirectory;
        readonly string dataDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "OXLauncher");
        Dictionary<string, object> settings = new Dictionary<string, object>();
        Timer poll = new Timer { Interval = 2000 };
        Timer music = new Timer { Interval = 500 };
        bool lastRunning;
        bool busy;

        [DllImport("dwmapi.dll")] static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int val, int size);

        public MainForm()
        {
            Text = "OX Launcher";
            FormBorderStyle = FormBorderStyle.None;
            StartPosition = FormStartPosition.CenterScreen;
            ClientSize = new Size(1200, 740);
            MinimumSize = new Size(1000, 640);
            BackColor = Color.FromArgb(10, 11, 15);
            ApplyUserIcon();
            web.Dock = DockStyle.Fill;
            web.DefaultBackgroundColor = BackColor;
            Controls.Add(web);
            LoadSettings();
            RankStart();                                      // shared ranks: one RP for everyone (SharedRank.cs)
            PresenceStart();                                  // Discord status while the game runs (DiscordPresence.cs)
            Load += async (s, e) => await InitWeb();
            poll.Tick += (s, e) =>
            {
                bool r = GameRunning();
                if (r != lastRunning) { lastRunning = r; OnGameRunningChanged(r); Emit("game", new Dictionary<string, object> { { "running", r } }); }
            };
        }

        protected override void OnHandleCreated(EventArgs e)
        {
            base.OnHandleCreated(e);
            try { int round = 2; DwmSetWindowAttribute(Handle, 33, ref round, 4); } catch { }   // Win11 rounded corners
            try { int dark = 1; DwmSetWindowAttribute(Handle, 20, ref dark, 4); } catch { }
        }

        // Borderless: let the edges resize the window. WebView2 covers the client area, so we pad 1px
        // and let WM_NCHITTEST return the resize zones around it.
        protected override void WndProc(ref Message m)
        {
            const int WM_NCHITTEST = 0x84;
            base.WndProc(ref m);
            if (m.Msg == WM_NCHITTEST && WindowState == FormWindowState.Normal)
            {
                Point p = PointToClient(new Point(m.LParam.ToInt32() & 0xFFFF, m.LParam.ToInt32() >> 16));
                int g = 6; bool l = p.X < g, r = p.X >= ClientSize.Width - g, t = p.Y < g, b = p.Y >= ClientSize.Height - g;
                if (t && l) m.Result = (IntPtr)13; else if (t && r) m.Result = (IntPtr)14;
                else if (b && l) m.Result = (IntPtr)16; else if (b && r) m.Result = (IntPtr)17;
                else if (l) m.Result = (IntPtr)10; else if (r) m.Result = (IntPtr)11;
                else if (t) m.Result = (IntPtr)12; else if (b) m.Result = (IntPtr)15;
            }
        }

        async Task InitWeb()
        {
            Padding = new Padding(4);
            try
            {
                Directory.CreateDirectory(dataDir);
                // songs a friend queues start without a click here, and keep going while the window is minimized
                var opts = new CoreWebView2EnvironmentOptions("--autoplay-policy=no-user-gesture-required --disable-background-timer-throttling --disable-renderer-backgrounding --disable-features=CalculateNativeWinOcclusion");
                var env = await CoreWebView2Environment.CreateAsync(null, Path.Combine(dataDir, "WebView2"), opts);
                await web.EnsureCoreWebView2Async(env);
            }
            catch (Exception ex)
            {
                MessageBox.Show("OX Launcher needs the Microsoft Edge WebView2 Runtime (built into Windows 11).\n\n" + ex.Message,
                    "OX Launcher", MessageBoxButtons.OK, MessageBoxIcon.Error);
                Close(); return;
            }
            var core = web.CoreWebView2;
            core.Settings.IsNonClientRegionSupportEnabled = true;   // CSS app-region: drag = title bar
            core.Settings.AreDefaultContextMenusEnabled = false;
            core.Settings.IsStatusBarEnabled = false;
            core.Settings.AreBrowserAcceleratorKeysEnabled = Debugger.IsAttached || File.Exists(Path.Combine(appDir, "devtools.txt"));
            core.Settings.AreDevToolsEnabled = core.Settings.AreBrowserAcceleratorKeysEnabled;
            core.SetVirtualHostNameToFolderMapping("ox.launcher", Path.Combine(appDir, "ui"), CoreWebView2HostResourceAccessKind.Deny);
            Directory.CreateDirectory(CustomDir);   // the user's own hero art; never shipped
            core.SetVirtualHostNameToFolderMapping("ox.user", CustomDir, CoreWebView2HostResourceAccessKind.Allow);
            core.NewWindowRequested += (s, e) => { e.Handled = true; OpenUrl(e.Uri); };
            core.WebMessageReceived += OnMessage;
            // 2026-12-18 (a friend on 0.3.15 had no SEND LOG button): after an update the page could come from the old cache.
            // A new launcher version clears the page cache once before showing the page (saved logins and settings stay).
            try
            {
                string uiv = settings.ContainsKey("uiCacheVersion") ? settings["uiCacheVersion"] as string : null;
                if (uiv != Version)
                {
                    await core.Profile.ClearBrowsingDataAsync(CoreWebView2BrowsingDataKinds.DiskCache);
                    settings["uiCacheVersion"] = Version; SaveSettings();
                }
            }
            catch { }
            core.Navigate("https://ox.launcher/index.html");
            UpdateSwap.CleanUp(dataDir);
            lastRunning = GameRunning();
            poll.Start();
            music.Tick += (s, e) => { try { MusicTick(); } catch { } };
            music.Start();
        }

        // ---------------------------------------------------------------- lobby music
        // OXMusic (in the game) writes yt.txt "seq|video|volume|started"; the page plays it in YouTube's own player and reports back.
        string musicLast = "", musicState = "0|idle|";
        DateTime musicBeat = DateTime.MinValue;
        void MusicTick()
        {
            string mods = ModsDir, now = "";
            string dir = mods == null ? null : Path.Combine(mods, @"OXMusic\_runtime");
            if (lastRunning && dir != null && Directory.Exists(Path.Combine(mods, "OXMusic")))
            {
                Directory.CreateDirectory(dir);
                string f = Path.Combine(dir, "yt.txt");
                if (File.Exists(f) && (DateTime.UtcNow - File.GetLastWriteTimeUtc(f)).TotalHours < 2)
                    using (var fs = new FileStream(f, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
                    using (var sr = new StreamReader(fs)) now = sr.ReadToEnd().Trim();
                if ((DateTime.UtcNow - musicBeat).TotalSeconds >= 2) WriteMusicState(dir);
            }
            if (now != musicLast) { musicLast = now; Emit("yt", now); }
        }
        void WriteMusicState(string dir)
        {
            musicBeat = DateTime.UtcNow;
            File.WriteAllText(Path.Combine(dir, "yt_status.txt"), DateTimeOffset.UtcNow.ToUnixTimeSeconds() + "|" + musicState);
        }
        // "!play song name": YouTube's normal search page, opened once per typed name. Returns the first videos of 1 to 15 minutes;
        // the page plays the first one that may be shown outside YouTube.
        void FindVideos(object id, string q)
        {
            q = (q ?? "").Trim();
            if (q.Length < 2) { Reply(id, true, new string[0], null); return; }
            if (q.Length > 100) q = q.Substring(0, 100);
            Task.Run(() =>
            {
                try
                {
                    System.Net.ServicePointManager.SecurityProtocol |= System.Net.SecurityProtocolType.Tls12;
                    string html;
                    using (var wc = new System.Net.WebClient { Encoding = Encoding.UTF8 })
                    {
                        wc.Headers["Accept-Language"] = "en-US,en";
                        wc.Headers["Cookie"] = "SOCS=CAI";
                        html = wc.DownloadString("https://www.youtube.com/results?hl=en&gl=US&search_query=" + Uri.EscapeDataString(q));
                    }
                    Reply(id, true, VideosIn(html), null);
                }
                catch (Exception ex) { Reply(id, false, null, "YouTube search failed: " + ex.Message); }
            });
        }
        static string[] VideosIn(string html)
        {
            var found = new List<string>();
            var parts = html.Split(new[] { "\"videoRenderer\":{\"videoId\":\"" }, StringSplitOptions.None);
            for (int i = 1; i < parts.Length && found.Count < 5; i++)
            {
                var v = Regex.Match(parts[i], "^([A-Za-z0-9_-]{11})\"");
                var t = Regex.Match(parts[i], "\"lengthText\":\\{.{0,200}?\"simpleText\":\"(\\d+):(\\d\\d)\"");        // no length = live, h:mm:ss = too long
                if (!v.Success || !t.Success || found.Contains(v.Groups[1].Value)) continue;
                int s = int.Parse(t.Groups[1].Value) * 60 + int.Parse(t.Groups[2].Value);
                if (s >= 60 && s <= 900) found.Add(v.Groups[1].Value);
            }
            return found.ToArray();
        }
        object MusicState(string s)
        {
            musicState = (s ?? "").Replace("\r", " ").Replace("\n", " ");
            musicBeat = DateTime.MinValue;       // written at the next tick
            return null;
        }

        // ---------------------------------------------------------------- messaging
        void OnMessage(object sender, CoreWebView2WebMessageReceivedEventArgs e)
        {
            if (!(e.Source ?? "").StartsWith("https://ox.launcher/", StringComparison.OrdinalIgnoreCase)) return;   // our own page only
            if (!e.Source.StartsWith("https://ox.launcher/")) return;
            Dictionary<string, object> msg;
            try { msg = json.Deserialize<Dictionary<string, object>>(e.WebMessageAsJson); } catch { return; }
            object id = msg.ContainsKey("id") ? msg["id"] : null;
            string cmd = msg.ContainsKey("cmd") ? msg["cmd"] as string : null;
            var args = (msg.ContainsKey("args") ? msg["args"] : null) as Dictionary<string, object> ?? new Dictionary<string, object>();
            try
            {
                object data = Dispatch(cmd, args, id);
                if (data is NoReply) return;
                Reply(id, true, data, null);
            }
            catch (Exception ex) { Reply(id, false, null, ex.Message); }
        }

        class NoReply { }

        void Reply(object id, bool ok, object data, string error)
        {
            var r = new Dictionary<string, object> { { "id", id }, { "ok", ok }, { "data", data }, { "error", error } };
            Post(json.Serialize(r));
        }

        void Emit(string ev, object data)
        {
            Post(json.Serialize(new Dictionary<string, object> { { "event", ev }, { "data", data } }));
        }

        void Post(string s)
        {
            if (InvokeRequired) { BeginInvoke(new Action(() => Post(s))); return; }
            if (web.CoreWebView2 != null) web.CoreWebView2.PostWebMessageAsJson(s);
        }

        static string Str(Dictionary<string, object> a, string k) { return a.ContainsKey(k) && a[k] != null ? a[k].ToString() : ""; }

        object Dispatch(string cmd, Dictionary<string, object> a, object id)
        {
            switch (cmd)
            {
                case "state": return State();
                case "readMod": return ReadModFile(Str(a, "path"));
                case "setMod": SetModEnabled(Str(a, "name"), Str(a, "on") == "True"); return State();
                case "install": RunInstall(id); return new NoReply();
                case "launch": return Launch();
                case "yt.find": FindVideos(id, Str(a, "q")); return new NoReply();
                case "yt.status": return MusicState(Str(a, "state"));
                case "openFolder": return OpenFolder(Str(a, "which"));
                case "browseGame": return BrowseGame();
                case "setSetting": settings[Str(a, "key")] = a.ContainsKey("value") ? a["value"] : null; SaveSettings(); return settings;
                case "writeMod": WriteModFile(Str(a, "path"), Str(a, "text")); return null;
                case "item.image.get": return ItemImageGet(Str(a, "file"));
                case "item.image.set": ItemImageSet(Str(a, "file"), Str(a, "data")); return null;
                case "host.key": HostKeySet(id, Str(a, "key")); return new NoReply();
                case "log.send": SendLog(id, Str(a, "note")); return new NoReply();
                case "tourney.state": return TourneyState();
                case "tourney.check": TourneyCheck(id, Str(a, "code")); return new NoReply();
                case "tourney.api": TourneyApi(id, a); return new NoReply();
                case "tourney.key": TourneyKey(id, Str(a, "key")); return new NoReply();
                case "tourney.stop": tyCode = null; return null;
                case "tourney.host": TourneyHost(id, Str(a, "code")); return new NoReply();
                case "update.check": CheckUpdate(id); return new NoReply();
                case "update.apply": ApplyUpdate(id); return new NoReply();
                case "update.notes": return LocalNotes();
                case "update.seen": settings["lastSeenVersion"] = Version; SaveSettings(); return null;
                case "hero.pick": { var u = PickHero(); ApplyUserIcon(); return u; }
                case "hero.clear": foreach (var f in Directory.GetFiles(CustomDir, "hero.*")) File.Delete(f); ApplyUserIcon(); return null;
                case "custom.get": return CustomState();
                case "custom.set": return CustomSet(Str(a, "key"), Str(a, "value"));
                case "custom.pick": return CustomPick(Str(a, "what"));
                case "custom.clear": CustomClear(Str(a, "what")); return CustomState();
                case "packs.list": return PacksList();
                case "packs.catalog": PacksCatalog(id); return new NoReply();
                case "packs.install": PacksInstallCatalog(id, Str(a, "id")); return new NoReply();
                case "packs.installFile": PacksInstallFile(id); return new NoReply();
                case "packs.remove": return PacksRemove(Str(a, "id"));
                case "packs.export": return PacksExport(a);
                case "loader.set": return SetLoader(Str(a, "on") == "True");
                case "game.ack": return AckBuild();
                case "presence": return PresenceSet(Str(a, "name"), Str(a, "rank"));
                case "win":
                    string w = Str(a, "action");
                    if (w == "min") WindowState = FormWindowState.Minimized;
                    else if (w == "max") WindowState = WindowState == FormWindowState.Maximized ? FormWindowState.Normal : FormWindowState.Maximized;
                    else if (w == "close") Close();
                    return null;
            }
            throw new Exception("unknown command " + cmd);
        }

        // ---------------------------------------------------------------- settings
        string SettingsPath { get { return Path.Combine(dataDir, "settings.json"); } }
        void LoadSettings()
        {
            try { if (File.Exists(SettingsPath)) settings = json.Deserialize<Dictionary<string, object>>(File.ReadAllText(SettingsPath)); } catch { }
            if (settings == null) settings = new Dictionary<string, object>();
        }
        void SaveSettings()
        {
            Directory.CreateDirectory(dataDir);
            File.WriteAllText(SettingsPath, json.Serialize(settings));
        }

        // ---------------------------------------------------------------- game paths
        string GameDir()
        {
            object o;
            if (settings.TryGetValue("gameDir", out o) && o != null && IsGameDir(o.ToString())) return o.ToString();
            foreach (var c in GameCandidates()) if (IsGameDir(c)) return c;
            return null;
        }
        static bool IsGameDir(string d) { return !string.IsNullOrEmpty(d) && Directory.Exists(Path.Combine(d, @"PortalWars2\Binaries\Win64")); }

        static IEnumerable<string> GameCandidates()
        {
            var list = new List<string>();
            try
            {
                using (var k = Microsoft.Win32.Registry.CurrentUser.OpenSubKey(@"Software\Valve\Steam"))
                {
                    string steam = k == null ? null : k.GetValue("SteamPath") as string;
                    if (steam != null)
                    {
                        string vdf = Path.Combine(steam, @"steamapps\libraryfolders.vdf");
                        if (File.Exists(vdf))
                            foreach (Match m in Regex.Matches(File.ReadAllText(vdf), "\"path\"\\s+\"([^\"]+)\""))
                                list.Add(Path.Combine(m.Groups[1].Value.Replace(@"\\", @"\"), @"steamapps\common\Splitgate 2"));
                    }
                }
            }
            catch { }
            list.Add(@"C:\Program Files (x86)\Steam\steamapps\common\Splitgate 2");
            return list;
        }

        string Win64 { get { var g = GameDir(); return g == null ? null : Path.Combine(g, @"PortalWars2\Binaries\Win64"); } }
        string ModsDir { get { var w = Win64; return w == null ? null : Path.Combine(w, @"ue4ss\Mods"); } }
        string PayloadDir { get { return Path.Combine(appDir, "payload"); } }

        static bool GameRunning() { return Process.GetProcessesByName(GameExe).Length > 0; }

        // ---------------------------------------------------------------- state
        static readonly string[] OxMods = { "HostTools", "MatchReporter", "PerfBoost", "LeaderboardUI", "OXPass", "OXComp", "OXQueue", "OXDiscord" };

        object State()
        {
            var s = new Dictionary<string, object>();
            string g = GameDir(), w = Win64, mods = ModsDir;
            s["version"] = Version;
            s["gameDir"] = g;
            s["gameFound"] = g != null;
            s["running"] = GameRunning();
            s["ue4ss"] = w != null && File.Exists(Path.Combine(w, @"ue4ss\UE4SS.dll")) && File.Exists(Path.Combine(w, "dwmapi.dll"));
            s["gcfix"] = w != null && File.Exists(Path.Combine(w, @"ue4ss\UE4SS.dll.pre-gcfix"));
            s["oxInstalled"] = ReadOr(mods == null ? null : Path.Combine(mods, @"shared\OXCommon\ox_version.txt"), null);
            s["ue4ssBundled"] = Directory.Exists(Path.Combine(PayloadDir, "UE4SS"));
            s["oxBundled"] = ReadOr(Path.Combine(PayloadDir, "version.txt"), null);
            s["oxPresent"] = mods != null && OxMods.Any(m => Directory.Exists(Path.Combine(mods, m)));
            s["settings"] = settings;
            s["repo"] = BuildInfo.Repo;
            s["hero"] = HeroUrl();
            s["lastSeenVersion"] = settings.ContainsKey("lastSeenVersion") ? settings["lastSeenVersion"] : null;
            var list = new List<object>();
            var owners = PackOwners();
            if (mods != null && Directory.Exists(mods))
            {
                var enabled = ReadModsTxt(mods);
                var names = new HashSet<string>(enabled.Keys, StringComparer.OrdinalIgnoreCase);
                foreach (var d in Directory.GetDirectories(mods))
                {
                    string n = Path.GetFileName(d);
                    if (n == "shared" || n.StartsWith("_")) continue;
                    if (Directory.Exists(Path.Combine(d, "Scripts")) || Directory.Exists(Path.Combine(d, "dlls")) || names.Contains(n)) names.Add(n);
                }
                foreach (var n in names.OrderBy(x => x))
                {
                    bool present = Directory.Exists(Path.Combine(mods, n));
                    bool on = enabled.ContainsKey(n) && enabled[n];
                    if (!present) continue;
                    list.Add(new Dictionary<string, object> { { "name", n }, { "on", on }, { "ox", OxMods.Contains(n) || n.StartsWith("OX") }, { "pack", owners.ContainsKey(n) ? owners[n] : null } });
                }
            }
            s["mods"] = list;
            AddPatchState(s);
            return s;
        }

        static string ReadOr(string path, string dflt)
        {
            try { return path != null && File.Exists(path) ? File.ReadAllText(path).Trim() : dflt; } catch { return dflt; }
        }

        static Dictionary<string, bool> ReadModsTxt(string mods)
        {
            var r = new Dictionary<string, bool>(StringComparer.OrdinalIgnoreCase);
            string p = Path.Combine(mods, "mods.txt");
            if (!File.Exists(p)) return r;
            foreach (var line in File.ReadAllLines(p))
            {
                var m = Regex.Match(line, @"^\s*([^;:\s][^:]*?)\s*:\s*([01])\s*$");
                if (m.Success) r[m.Groups[1].Value] = m.Groups[2].Value == "1";
            }
            return r;
        }

        void SetModEnabled(string name, bool on)
        {
            if (GameRunning()) throw new Exception("Close Splitgate 2 first.");
            string mods = ModsDir;
            if (mods == null) throw new Exception("Game not found.");
            if (!Regex.IsMatch(name, @"^[A-Za-z0-9_\- ]+$") || !Directory.Exists(Path.Combine(mods, name))) throw new Exception("No such mod.");
            string p = Path.Combine(mods, "mods.txt");
            var lines = File.Exists(p) ? File.ReadAllLines(p).ToList() : new List<string>();
            var rx = new Regex(@"^\s*" + Regex.Escape(name) + @"\s*:", RegexOptions.IgnoreCase);
            bool found = false;
            for (int i = 0; i < lines.Count; i++) if (rx.IsMatch(lines[i])) { lines[i] = name + " : " + (on ? "1" : "0"); found = true; }
            if (!found) lines.Add(name + " : " + (on ? "1" : "0"));
            File.WriteAllLines(p, lines, Encoding.ASCII);
        }

        // Read-only access for the page: files under ue4ss\Mods only.
        string SafeModPath(string rel)
        {
            string mods = ModsDir;
            if (mods == null) throw new Exception("Game not found.");
            string full = Path.GetFullPath(Path.Combine(mods, rel));
            if (!full.StartsWith(Path.GetFullPath(mods) + "\\", StringComparison.OrdinalIgnoreCase)) throw new Exception("Path outside Mods.");
            return full;
        }
        object ReadModFile(string rel)
        {
            string p = SafeModPath(rel);
            if (!File.Exists(p)) return null;
            using (var fs = new FileStream(p, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
            using (var sr = new StreamReader(fs)) return sr.ReadToEnd();
        }
        object ListModDir(string rel)
        {
            string p = SafeModPath(rel);
            if (!Directory.Exists(p)) return new string[0];
            return Directory.GetFiles(p).Select(Path.GetFileName).OrderBy(x => x).ToArray();
        }
        // Pictures of own Battle Royale items: small PNGs in HostTools\item_images, nothing else.
        string ItemImagePath(string file)
        {
            if (!System.Text.RegularExpressions.Regex.IsMatch(file, @"^[A-Za-z0-9_-]{1,60}\.png\z")) throw new Exception("Bad picture name.");
            return SafeModPath(@"HostTools\item_images\" + file);
        }
        object ItemImageGet(string file)
        {
            string p = ItemImagePath(file);
            if (!File.Exists(p) || new FileInfo(p).Length > 2000000) return null;
            return "data:image/png;base64," + Convert.ToBase64String(File.ReadAllBytes(p));
        }
        void ItemImageSet(string file, string data)
        {
            string p = ItemImagePath(file);
            byte[] b = Convert.FromBase64String(data), sig = { 137, 80, 78, 71, 13, 10, 26, 10 };
            if (b.Length < 64 || b.Length > 2000000 || !b.Take(8).SequenceEqual(sig)) throw new Exception("Not a small PNG.");
            Directory.CreateDirectory(Path.GetDirectoryName(p));
            File.WriteAllBytes(p, b);
        }
        // Writes are limited to a few config files the page edits.
        static readonly string[] Writable = { @"OXDiscord\config.txt", @"MatchReporter\testmode.txt", BrSettings, BrItems, BrEffects, ZoneColor, BannedSongs, OthersSkins, TpFov, TpSide, TpWall, WelcomeText };
        const string WelcomeText = @"MatchReporter\welcome.txt";   // the host's chat line when players join (2027-01-01); "off" = none
        const string TpSide = @"OXSkins\tpside.txt", TpWall = @"OXSkins\tpwall.txt";   // F6 shoulder + swap key, wall camera (2026-12-20)
        const string BrEffects = @"HostTools\effects.txt", ZoneColor = @"HostTools\zonecolor.txt", BannedSongs = @"OXMusic\banned_songs.txt";
        static readonly string[] WritableInGame = { BrSettings, BrItems, BrEffects, ZoneColor, BannedSongs, OthersSkins, TpFov, TpSide, TpWall, WelcomeText };
        const string TpFov = @"OXSkins\tpfov.txt";          // third-person field of view (OXSkins reads it every second while F6 is on)
        const string OthersSkins = @"OXSkins\others.txt";     // "off" = other players' OX looks hidden (OXSkins, from the next match)
        const string BrItems = @"HostTools\items.txt";
        const string BrSettings = @"HostTools\brsettings.txt";      // the mod reads it when a match begins, so it may change while the game runs
        void WriteModFile(string rel, string text)
        {
            if (!Writable.Contains(rel, StringComparer.OrdinalIgnoreCase)) throw new Exception("Not writable from the launcher.");
            if (!WritableInGame.Contains(rel, StringComparer.OrdinalIgnoreCase) && GameRunning()) throw new Exception("Close Splitgate 2 first.");
            File.WriteAllText(SafeModPath(rel), text);
        }

        // ---------------------------------------------------------------- hero art (local only)
        string CustomDir { get { return Path.Combine(dataDir, "custom"); } }
        static readonly string[] HeroExt = { ".png", ".jpg", ".jpeg", ".webp", ".gif" };
        string HeroUrl()
        {
            if (!Directory.Exists(CustomDir)) return null;
            var f = Directory.GetFiles(CustomDir, "hero.*").FirstOrDefault(x => HeroExt.Contains(Path.GetExtension(x).ToLowerInvariant()));
            return f == null ? null : "https://ox.user/" + Path.GetFileName(f) + "?v=" + File.GetLastWriteTimeUtc(f).Ticks;
        }
        object PickHero()
        {
            using (var d = new OpenFileDialog { Title = "Choose hero art", Filter = "Images|*.png;*.jpg;*.jpeg;*.webp;*.gif" })
            {
                if (d.ShowDialog(this) != DialogResult.OK) return null;
                string ext = Path.GetExtension(d.FileName).ToLowerInvariant();
                if (!HeroExt.Contains(ext)) throw new Exception("Pick a PNG, JPG, WEBP or GIF.");
                if (new FileInfo(d.FileName).Length > 30L * 1024 * 1024) throw new Exception("That image is over 30 MB.");
                Directory.CreateDirectory(CustomDir);
                foreach (var f in Directory.GetFiles(CustomDir, "hero.*")) File.Delete(f);
                File.Copy(d.FileName, Path.Combine(CustomDir, "hero" + ext));
            }
            return HeroUrl();
        }

        // ---------------------------------------------------------------- actions
        object Launch()
        {
            if (GameRunning()) return "running";
            // 0.3.5: friends' PLAY did nothing when the steam:// link handler was broken; fall back to steam.exe itself.
            try { OpenUrl("steam://rungameid/" + SteamAppId); }
            catch
            {
                string steam = null;
                try { steam = Microsoft.Win32.Registry.GetValue(@"HKEY_CURRENT_USER\Software\Valve\Steam", "SteamExe", null) as string; } catch { }
                if (string.IsNullOrEmpty(steam) || !File.Exists(steam)) steam = @"C:\Program Files (x86)\Steam\steam.exe";
                if (!File.Exists(steam)) throw new Exception("Couldn't start Steam. Open Steam and start Splitgate from your library.");
                Process.Start(new ProcessStartInfo(steam, "-applaunch " + SteamAppId) { UseShellExecute = false });
            }
            object after;
            if (settings.TryGetValue("afterLaunch", out after) && after != null)
            {
                if (after.ToString() == "minimize") WindowState = FormWindowState.Minimized;
                else if (after.ToString() == "close") { var t = new Timer { Interval = 1500 }; t.Tick += (s, e) => Close(); t.Start(); }
            }
            return "started";
        }

        object OpenFolder(string which)
        {
            string p = null;
            if (which == "game") p = GameDir();
            else if (which == "mods") p = ModsDir;
            else if (which == "matches") p = ModsDir == null ? null : Path.Combine(ModsDir, @"MatchReporter\matches");
            else if (which == "data") p = dataDir;
            else if (which == "items") p = ModsDir == null ? null : Path.Combine(ModsDir, "HostTools");
            else if (which == "music")          // the songs OXMusic plays
            {
                p = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.MyMusic), "OX");
                Directory.CreateDirectory(p);
            }
            else if (which == "crashes") p = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), @"PortalWars2\.sentry-native\reports");
            if (p == null || !Directory.Exists(p)) throw new Exception("Folder not found.");
            Process.Start("explorer.exe", "\"" + p + "\"");
            return null;
        }

        static void OpenUrl(string url)
        {
            if (url.StartsWith("https://") || url.StartsWith("steam://")) Process.Start(new ProcessStartInfo(url) { UseShellExecute = true });
        }

        object BrowseGame()
        {
            using (var d = new FolderBrowserDialog { Description = "Select the \"Splitgate 2\" folder (the one that contains PortalWars2)" })
            {
                if (d.ShowDialog(this) != DialogResult.OK) return State();
                if (!IsGameDir(d.SelectedPath)) throw new Exception("That folder doesn't contain PortalWars2\\Binaries\\Win64.");
                settings["gameDir"] = d.SelectedPath; SaveSettings();
            }
            return State();
        }

        // ---------------------------------------------------------------- install / update
        // Same rules as tools/host_pack/install_ox.ps1: back up existing OX mods, copy the payload,
        // keep host-edited config files, never ship or touch ratings/bans/pass/match data,
        // enable the mods in mods.txt, apply the UE4SS gc null-check fix.
        // 0.3.2: abilities.txt from 0.3.1 or older (factions on by default, test numbers) is replaced once,
        // so Factions starts OFF with the real numbers. A file written since then (has the marker) is kept.
        static bool IsOldAbilities(string path)
        {
            if (!Path.GetFileName(path).Equals("abilities.txt", StringComparison.OrdinalIgnoreCase)) return false;
            try { return File.ReadAllText(path).IndexOf("REAL 1047 numbers", StringComparison.Ordinal) < 0; }
            catch { return false; }
        }
        // 0.3.11: perf.txt from 0.3.10 or older misses the new CPU savers; replaced once (the old one is in the backup folder).
        static bool IsOldPerf(string path)
        {
            if (!Path.GetFileName(path).Equals("perf.txt", StringComparison.OrdinalIgnoreCase)) return false;
            try { return File.ReadAllText(path).IndexOf("1047.cosmetics.3p.ShadowsMode", StringComparison.Ordinal) < 0; }
            catch { return false; }
        }
        static readonly string[] KeepIfPresent = { "banned_songs.txt", "effects.txt", "custom_items.lua", "custom.txt", "abilities.txt", "rewards.txt", "perf.txt", "br.txt", "hostmode.txt", "tier1.txt", "tier2.txt", "mappass.txt", "hud.txt", "banlist.txt", "config.txt" };

        void RunInstall(object id)
        {
            if (busy || packBusy) { Reply(id, false, null, "An install is already running."); return; }
            busy = true;
            Task.Run(() =>
            {
                try
                {
                    InstallCore();
                    Reply(id, true, State(), null);
                }
                catch (Exception ex) { Log("ERROR: " + ex.Message); Reply(id, false, null, ex.Message); }
                finally { busy = false; }
            });
        }

        void Log(string s) { Emit("log", s); }

        void InstallCore()
        {
            if (GameRunning()) throw new Exception("Close Splitgate 2 first.");
            string w = Win64, mods = ModsDir;
            if (w == null) throw new Exception("Splitgate 2 not found. Set the game folder in Settings.");
            InstallUe4ssIfMissing(w);
            string src = Path.Combine(PayloadDir, "Mods");
            if (!Directory.Exists(src)) throw new Exception("This launcher has no OX payload folder.");

            var names = Directory.GetDirectories(src).Select(Path.GetFileName).Where(n => n != "shared").ToList();
            var had = names.Concat(new[] { @"shared\OXCommon" }).Where(n => Directory.Exists(Path.Combine(mods, n))).ToList();
            if (had.Count > 0)
            {
                string bak = Path.Combine(mods, "_ox_backup_" + DateTime.Now.ToString("yyyyMMdd_HHmmss"));
                foreach (var n in had) CopyDir(Path.Combine(mods, n), Path.Combine(bak, n.Replace('\\', '_')), false);
                Log("Backed up current OX mods to " + Path.GetFileName(bak));
            }

            int copied = 0, kept = 0;
            foreach (var f in Directory.GetFiles(src, "*", SearchOption.AllDirectories))
            {
                string rel = f.Substring(src.Length + 1), dst = Path.Combine(mods, rel);
                Directory.CreateDirectory(Path.GetDirectoryName(dst));
                if (File.Exists(dst) && KeepIfPresent.Contains(Path.GetFileName(f), StringComparer.OrdinalIgnoreCase) && !IsOldAbilities(dst) && !IsOldPerf(dst)) { kept++; continue; }
                File.Copy(f, dst, true); copied++;
            }
            Log("Copied " + copied + " files (" + kept + " of your config files kept)");

            foreach (var n in names) SetModEnabledNoCheck(mods, n);
            Log("Enabled " + string.Join(", ", names));

            string ver = ReadOr(Path.Combine(PayloadDir, "version.txt"), "unknown");
            File.WriteAllText(Path.Combine(mods, @"shared\OXCommon\ox_version.txt"), ver);

            try { Log("UE4SS crash fix: " + Ue4ssFix.Apply(Path.Combine(w, @"ue4ss\UE4SS.dll"))); }
            catch (Exception ex) { throw new Exception("UE4SS crash fix failed: " + ex.Message); }
            Log("Done. OX " + ver + " installed.");
        }

        // UE4SS (the mod loader) ships inside the launcher: if the player has none, put it in place.
        // Never overwrites anything that is already there. If mods are switched off (dwmapi.dll.ox-off),
        // the loader counts as installed and stays off.
        void InstallUe4ssIfMissing(string w)
        {
            bool dll = File.Exists(Path.Combine(w, @"ue4ss\UE4SS.dll"));
            bool loader = File.Exists(Path.Combine(w, "dwmapi.dll")) || File.Exists(Path.Combine(w, "dwmapi.dll.ox-off"));
            if (dll && loader) return;
            string src = Path.Combine(PayloadDir, "UE4SS");
            if (!Directory.Exists(src))
                throw new Exception("UE4SS isn't installed and this launcher doesn't include it. Install it with SGL (Mods tab, enable any mod), then come back.");
            int n = 0;
            foreach (var f in Directory.GetFiles(src, "*", SearchOption.AllDirectories))
            {
                string rel = f.Substring(src.Length + 1), dst = Path.Combine(w, rel);
                if (rel.Equals("dwmapi.dll", StringComparison.OrdinalIgnoreCase) && loader) continue;
                if (File.Exists(dst)) continue;
                Directory.CreateDirectory(Path.GetDirectoryName(dst));
                File.Copy(f, dst, false); n++;
            }
            Directory.CreateDirectory(Path.Combine(w, @"ue4ss\Mods"));
            Log("Installed UE4SS (the mod loader): " + n + " files");
        }

        void SetModEnabledNoCheck(string mods, string name)
        {
            string p = Path.Combine(mods, "mods.txt");
            var lines = File.Exists(p) ? File.ReadAllLines(p).ToList() : new List<string>();
            var rx = new Regex(@"^\s*" + Regex.Escape(name) + @"\s*:", RegexOptions.IgnoreCase);
            bool found = false;
            for (int i = 0; i < lines.Count; i++) if (rx.IsMatch(lines[i])) { lines[i] = name + " : 1"; found = true; }
            if (!found) lines.Add(name + " : 1");
            File.WriteAllLines(p, lines, Encoding.ASCII);
        }

        static void CopyDir(string from, string to, bool overwrite)
        {
            Directory.CreateDirectory(to);
            foreach (var f in Directory.GetFiles(from, "*", SearchOption.AllDirectories))
            {
                string dst = Path.Combine(to, f.Substring(from.Length + 1));
                Directory.CreateDirectory(Path.GetDirectoryName(dst));
                File.Copy(f, dst, overwrite);
            }
        }
    }
}
