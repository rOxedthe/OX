// Discord status (2026-12-19, owner: "link the game with Discord"). While Splitgate 2 runs, the launcher tells the Discord app
// on this PC what you're doing: "Playing OX", your rank and RP, and while you host a Battle Royale the map and player count.
// Talks to the local Discord app only (named pipe discord-ipc-N, the official Rich Presence protocol); nothing leaves the PC
// except through Discord itself. No Discord open = nothing happens. Off switch: Settings key "discordStatus" = false.
using System;
using System.Collections.Generic;
using System.IO;
using System.IO.Pipes;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;

namespace OXLauncher
{
    public partial class MainForm
    {
        const string DiscordAppId = "1583782970572144732";
        static readonly JavaScriptSerializer dpJson = new JavaScriptSerializer();
        readonly object dpLock = new object();
        string dpRank = "", dpName = "";
        NamedPipeClientStream dpPipe;
        Thread dpThread;
        long dpStart;
        string dpSent = "";

        // the UI tells us who you are and your rank (Play page player card)
        object PresenceSet(string name, string rank)
        {
            lock (dpLock) { dpName = (name ?? "").Trim(); dpRank = (rank ?? "").Trim(); }
            return null;
        }

        void PresenceStart()
        {
            if (dpThread != null) return;
            dpThread = new Thread(PresenceLoop) { IsBackground = true, Name = "discord-status" };
            dpThread.Start();
        }

        bool PresenceOn()
        {
            object v;
            return !(settings.TryGetValue("discordStatus", out v) && v is bool && !(bool)v);
        }

        void PresenceLoop()
        {
            while (true)
            {
                try
                {
                    bool game = GameRunning() && PresenceOn();
                    if (!game) { if (dpPipe != null) { PresenceClear(); PresenceClose(); } dpStart = 0; }
                    else
                    {
                        if (dpStart == 0) dpStart = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
                        if (dpPipe == null) PresenceConnect();
                        if (dpPipe != null) PresenceSend();
                    }
                }
                catch { PresenceClose(); }
                Thread.Sleep(15000);
            }
        }

        void PresenceConnect()
        {
            for (int i = 0; i < 10; i++)
            {
                var p = new NamedPipeClientStream(".", "discord-ipc-" + i, PipeDirection.InOut, PipeOptions.None);
                try { p.Connect(300); }
                catch { p.Dispose(); continue; }
                dpPipe = p;
                Frame(0, new Dictionary<string, object> { { "v", 1 }, { "client_id", DiscordAppId } });
                ReadFrame();                                        // READY (or an error frame, which closes us below)
                dpSent = "";
                return;
            }
        }

        void PresenceSend()
        {
            string name, rank;
            lock (dpLock) { name = dpName; rank = dpRank; }
            string details = "Playing Splitgate 2 with OX", state = rank.Length > 0 ? rank : "OX Launcher";
            // hosting a Battle Royale: MatchReporter writes OXBrain\live.json every 5 s (and {ended:true} at the end)
            try
            {
                string mods = ModsDir;
                string f = mods == null ? null : Path.Combine(mods, @"OXBrain\live.json");
                if (f != null && File.Exists(f) && (DateTime.Now - File.GetLastWriteTime(f)).TotalSeconds < 30)
                {
                    var live = dpJson.Deserialize<Dictionary<string, object>>(File.ReadAllText(f));
                    object ended, map, players;
                    if (!(live.TryGetValue("ended", out ended) && ended is bool && (bool)ended))
                    {
                        live.TryGetValue("map", out map); live.TryGetValue("players", out players);
                        int n = players is System.Collections.ICollection ? ((System.Collections.ICollection)players).Count : 0;
                        details = "Hosting OX Battle Royale" + (map != null ? " · " + map : "");
                        state = n + " players" + (rank.Length > 0 ? " · " + rank : "");
                    }
                }
            }
            catch { }
            string key = details + "|" + state;
            if (key == dpSent) return;
            var activity = new Dictionary<string, object> {
                { "details", Cut(details, 120) }, { "state", Cut(state, 120) },
                { "timestamps", new Dictionary<string, object> { { "start", dpStart } } },
                { "assets", new Dictionary<string, object> { { "large_image", "https://ox-brain.oxclient.workers.dev/ox.png" }, { "large_text", name.Length > 0 ? name : "OX" } } },
                { "buttons", new object[] {
                    new Dictionary<string, object> { { "label", "OX Leaderboard" }, { "url", "https://ox-brain.oxclient.workers.dev/leaderboard" } },
                    new Dictionary<string, object> { { "label", "Join the OX Discord" }, { "url", "https://discord.gg/u5ZtppYxDP" } } } },
            };
            Frame(1, new Dictionary<string, object> { { "cmd", "SET_ACTIVITY" }, { "nonce", Guid.NewGuid().ToString() },
                { "args", new Dictionary<string, object> { { "pid", System.Diagnostics.Process.GetCurrentProcess().Id }, { "activity", activity } } } });
            ReadFrame();
            dpSent = key;
        }

        void PresenceClear()
        {
            try
            {
                Frame(1, new Dictionary<string, object> { { "cmd", "SET_ACTIVITY" }, { "nonce", Guid.NewGuid().ToString() },
                    { "args", new Dictionary<string, object> { { "pid", System.Diagnostics.Process.GetCurrentProcess().Id } } } });
                ReadFrame();
            }
            catch { }
        }

        void PresenceClose()
        {
            try { if (dpPipe != null) dpPipe.Dispose(); } catch { }
            dpPipe = null; dpSent = "";
        }

        static string Cut(string s, int n) { return s.Length <= n ? s : s.Substring(0, n - 1) + "…"; }

        void Frame(int op, object body)
        {
            byte[] data = Encoding.UTF8.GetBytes(dpJson.Serialize(body));
            byte[] head = new byte[8];
            BitConverter.GetBytes(op).CopyTo(head, 0);
            BitConverter.GetBytes(data.Length).CopyTo(head, 4);
            dpPipe.Write(head, 0, 8);
            dpPipe.Write(data, 0, data.Length);
            dpPipe.Flush();
        }

        void ReadFrame()
        {
            byte[] head = ReadN(8);
            int op = BitConverter.ToInt32(head, 0), len = BitConverter.ToInt32(head, 4);
            if (len < 0 || len > 1 << 20) throw new IOException("bad frame");
            ReadN(len);
            if (op == 2) throw new IOException("discord closed the connection");
        }

        byte[] ReadN(int n)
        {
            byte[] b = new byte[n];
            int got = 0;
            while (got < n)
            {
                int r = dpPipe.Read(b, got, n - got);
                if (r <= 0) throw new IOException("pipe closed");
                got += r;
            }
            return b;
        }
    }
}
