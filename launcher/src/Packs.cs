// OX Launcher - mod packs.
// Copyright (c) 2026 OX. Licensed under the Apache License 2.0 (see LICENSE and NOTICE).
//
// A mod pack is a zip of UE4SS mods plus an optional pack.json:
//   pack.json   { "format": 1, "id": "my-pack", "name": "My Pack", "author": "me", "version": "1.0.0",
//                 "description": "...", "keep": ["config.txt"] }
//   Mods/<ModName>/Scripts/main.lua ...     (a "Mods" folder anywhere in the zip, or mod folders at the root)
//   Mods/shared/<LibName>/...               (shared Lua libraries, optional)
// Only files inside the pack's mod folders are written, always under Win64\ue4ss\Mods. Nothing else
// in the game folder is touched (no dlls next to the exe, never UE4SS.dll).
//
// Packs come from:
//   - the OX catalog (packs/catalog.json in the OX repo, signed with the OX release key; every
//     download is checked against the catalog's sha256), or
//   - a zip file the player picks (with a warning: mods run code inside the game).
// Installed packs are recorded in %LOCALAPPDATA%\OXLauncher\packs.json so they can be removed cleanly.
using System;
using System.Collections;
using System.Collections.Generic;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading.Tasks;
using System.Windows.Forms;

namespace OXLauncher
{
    public partial class MainForm
    {
        List<object> verifiedCatalog;   // last catalog that passed the signature check
        bool packBusy;

        string PacksDbPath { get { return Path.Combine(dataDir, "packs.json"); } }
        static string CatalogUrl(string file)
        {
            if (TestBase != null) return TestBase + "/" + file;
            return "https://raw.githubusercontent.com/" + BuildInfo.Repo + "/main/packs/" + file;
        }

        // Files a pack export never includes: player data written by OX and other mods.
        static readonly string[] PlayerData = { "ratings", "leaderboard", "feed.txt", "me.txt", "pass.txt", "state.txt", "banlist.txt", "debug.txt", "UE4SS.log" };
        static readonly Regex IdRx = new Regex(@"^[a-z0-9][a-z0-9\-_.]{1,47}$");
        static readonly Regex ModNameRx = new Regex(@"^[A-Za-z0-9_\- ]{1,64}$");

        // ------------------------------------------------------------------ db
        Dictionary<string, object> LoadPacksDb()
        {
            try { if (File.Exists(PacksDbPath)) return json.Deserialize<Dictionary<string, object>>(File.ReadAllText(PacksDbPath)) ?? new Dictionary<string, object>(); }
            catch { }
            return new Dictionary<string, object>();
        }
        void SavePacksDb(Dictionary<string, object> db)
        {
            Directory.CreateDirectory(dataDir);
            File.WriteAllText(PacksDbPath, json.Serialize(db));
        }
        // mod folder -> pack id, for the Mods page
        Dictionary<string, string> PackOwners()
        {
            var r = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            foreach (var kv in LoadPacksDb())
            {
                var p = kv.Value as Dictionary<string, object>;
                if (p == null || !(p.ContainsKey("folders") && p["folders"] is ArrayList)) continue;
                foreach (var f in (ArrayList)p["folders"]) r[f.ToString()] = kv.Key;
            }
            return r;
        }

        object PacksList()
        {
            var installed = new List<object>();
            foreach (var kv in LoadPacksDb())
            {
                var p = kv.Value as Dictionary<string, object>;
                if (p == null) continue;
                var copy = new Dictionary<string, object>(p);
                copy["id"] = kv.Key;
                installed.Add(copy);
            }
            return new Dictionary<string, object> { { "installed", installed }, { "catalog", verifiedCatalog } };
        }

        // ------------------------------------------------------------------ catalog
        void PacksCatalog(object id)
        {
            Task.Run(() =>
            {
                try
                {
                    if (!RepoConfigured) { Reply(id, true, new Dictionary<string, object> { { "configured", false } }, null); return; }
                    byte[] cat = Fetch(CatalogUrl("catalog.json"), null);
                    string sig = Encoding.ASCII.GetString(Fetch(CatalogUrl("catalog.json.sig"), null));
                    if (!VerifySignature(cat, sig)) throw new Exception("The pack catalog isn't signed by the OX release key. Ignored.");
                    var root = json.Deserialize<Dictionary<string, object>>(Encoding.UTF8.GetString(cat));
                    var list = new List<object>();
                    if (root != null && root.ContainsKey("packs") && root["packs"] is ArrayList)
                        foreach (var o in (ArrayList)root["packs"])
                        {
                            var d = o as Dictionary<string, object>;
                            if (d != null && IdRx.IsMatch(Str(d, "id")) && (Str(d, "url").StartsWith("https://") || (TestBase != null && Str(d, "url").StartsWith(TestBase + "/"))) && Str(d, "sha256").Length == 64) list.Add(d);
                        }
                    verifiedCatalog = list;
                    Reply(id, true, new Dictionary<string, object> { { "configured", true }, { "packs", list } }, null);
                }
                catch (Exception ex) { Reply(id, true, new Dictionary<string, object> { { "configured", true }, { "error", ex.Message } }, null); }
            });
        }

        void PacksInstallCatalog(object id, string packId)
        {
            if (!PackPreflight(id)) return;
            var entry = verifiedCatalog == null ? null : verifiedCatalog.Cast<Dictionary<string, object>>().FirstOrDefault(d => Str(d, "id") == packId);
            if (entry == null) { packBusy = false; Reply(id, false, null, "That pack isn't in the catalog. Refresh and try again."); return; }
            Task.Run(() =>
            {
                try
                {
                    Log("Downloading " + Str(entry, "name") + "…");
                    int last = -1;
                    byte[] zip = Fetch(Str(entry, "url"), (done, total) =>
                    {
                        int pct = total > 0 ? (int)(done * 100 / total) : 0;
                        if (pct / 10 != last) { last = pct / 10; Emit("packs.progress", new Dictionary<string, object> { { "id", packId }, { "pct", pct } }); }
                    });
                    if (Sha256(zip) != Str(entry, "sha256").ToLowerInvariant())
                        throw new Exception("Download doesn't match the catalog checksum. Not installed.");
                    var meta = new Dictionary<string, object> { { "source", "catalog" }, { "url", Str(entry, "url") } };
                    foreach (var k in new[] { "name", "author", "version", "description", "homepage" }) if (entry.ContainsKey(k)) meta[k] = entry[k];
                    var rec = InstallPackZip(zip, packId, meta);
                    Reply(id, true, rec, null);
                }
                catch (Exception ex) { Log("ERROR: " + ex.Message); Reply(id, false, null, ex.Message); }
                finally { packBusy = false; }
            });
        }

        // ------------------------------------------------------------------ local zip
        void PacksInstallFile(object id)
        {
            string path;
            using (var d = new OpenFileDialog { Title = "Install a mod pack", Filter = "Mod pack (*.zip)|*.zip" })
            {
                if (d.ShowDialog(this) != DialogResult.OK) { Reply(id, true, null, null); return; }
                path = d.FileName;
            }
            if (MessageBox.Show(this,
                    "Mods run code inside Splitgate 2 with the same access as the game.\n\nOnly install packs from people you trust. Install \"" + Path.GetFileName(path) + "\"?",
                    "Install mod pack", MessageBoxButtons.YesNo, MessageBoxIcon.Warning) != DialogResult.Yes) { Reply(id, true, null, null); return; }
            if (!PackPreflight(id)) return;
            Task.Run(() =>
            {
                try
                {
                    if (new FileInfo(path).Length > 256L * 1024 * 1024) throw new Exception("That zip is over 256 MB.");
                    byte[] zip = File.ReadAllBytes(path);
                    var meta = new Dictionary<string, object> { { "source", "file" }, { "file", Path.GetFileName(path) } };
                    var rec = InstallPackZip(zip, null, meta);
                    Reply(id, true, rec, null);
                }
                catch (Exception ex) { Log("ERROR: " + ex.Message); Reply(id, false, null, ex.Message); }
                finally { packBusy = false; }
            });
        }

        bool PackPreflight(object id)
        {
            string err = null;
            if (packBusy || busy) err = "Another install is running.";
            else if (GameRunning()) err = "Close Splitgate 2 first.";
            else if (ModsDir == null) err = "Splitgate 2 not found. Set the game folder in Settings.";
            else if (!File.Exists(Path.Combine(Win64, @"ue4ss\UE4SS.dll"))) err = "UE4SS isn't installed yet. Press Install OX first (it installs UE4SS too).";
            if (err != null) { Reply(id, false, null, err); return false; }
            packBusy = true;
            return true;
        }

        static string Sha256(byte[] b)
        {
            using (var h = SHA256.Create()) return BitConverter.ToString(h.ComputeHash(b)).Replace("-", "").ToLowerInvariant();
        }

        // ------------------------------------------------------------------ install core
        Dictionary<string, object> InstallPackZip(byte[] zipBytes, string expectId, Dictionary<string, object> meta)
        {
            if (GameRunning()) throw new Exception("Close Splitgate 2 first.");
            string mods = ModsDir;
            using (var za = new ZipArchive(new MemoryStream(zipBytes), ZipArchiveMode.Read))
            {
                var files = za.Entries.Where(e => !e.FullName.EndsWith("/")).ToList();
                // pack.json (top-most one wins)
                var pj = files.Where(e => Path.GetFileName(e.FullName).Equals("pack.json", StringComparison.OrdinalIgnoreCase))
                              .OrderBy(e => e.FullName.Count(c => c == '/')).FirstOrDefault();
                var pack = new Dictionary<string, object>();
                if (pj != null)
                    using (var sr = new StreamReader(pj.Open())) pack = json.Deserialize<Dictionary<string, object>>(sr.ReadToEnd()) ?? pack;

                // mods root: the shallowest folder named "Mods", else the folder holding pack.json, else the zip root
                string rootPrefix = "";
                var modsDirs = new List<string>();
                foreach (var e in za.Entries)
                {
                    var segs = e.FullName.Replace('\\', '/').Split('/');
                    for (int i = 0; i < segs.Length - 1; i++)
                        if (segs[i].Equals("Mods", StringComparison.OrdinalIgnoreCase)) { modsDirs.Add(string.Join("/", segs.Take(i + 1)) + "/"); break; }
                }
                modsDirs = modsDirs.Distinct().OrderBy(p => p.Length).ToList();
                if (modsDirs.Count > 0) rootPrefix = modsDirs[0];
                else if (pj != null) rootPrefix = pj.FullName.Substring(0, pj.FullName.Length - "pack.json".Length);

                // mod folders = first path segment under the root (shared/<lib> counts as one folder)
                var byFolder = new Dictionary<string, List<ZipArchiveEntry>>(StringComparer.OrdinalIgnoreCase);
                foreach (var e in files)
                {
                    string n = e.FullName.Replace('\\', '/');
                    if (!n.StartsWith(rootPrefix, StringComparison.OrdinalIgnoreCase)) continue;
                    string rel = n.Substring(rootPrefix.Length);
                    var parts = rel.Split('/');
                    if (parts.Length < 2) continue;   // loose files at the root (pack.json, readme, mods.txt) are ignored
                    string folder = parts[0];
                    if (folder.Equals("shared", StringComparison.OrdinalIgnoreCase))
                    {
                        if (parts.Length < 3) continue;
                        folder = "shared/" + parts[1];
                    }
                    if (!byFolder.ContainsKey(folder)) byFolder[folder] = new List<ZipArchiveEntry>();
                    byFolder[folder].Add(e);
                }
                // keep only real mods (Scripts/ or dlls/ or enabled.txt), plus shared libraries
                var folders = byFolder.Keys.Where(f => f.StartsWith("shared/", StringComparison.OrdinalIgnoreCase) || byFolder[f].Any(e =>
                {
                    string rel = e.FullName.Replace('\\', '/').Substring(rootPrefix.Length + f.Length + 1);
                    return rel.StartsWith("Scripts/", StringComparison.OrdinalIgnoreCase) || rel.StartsWith("dlls/", StringComparison.OrdinalIgnoreCase) || rel.Equals("enabled.txt", StringComparison.OrdinalIgnoreCase);
                })).ToList();
                var modFolders = folders.Where(f => !f.StartsWith("shared/", StringComparison.OrdinalIgnoreCase)).ToList();
                if (modFolders.Count == 0) throw new Exception("No UE4SS mods in that zip (looked for <Mod>/Scripts or <Mod>/dlls).");

                foreach (var f in folders)
                {
                    string name = f.StartsWith("shared/", StringComparison.OrdinalIgnoreCase) ? f.Substring(7) : f;
                    if (!ModNameRx.IsMatch(name)) throw new Exception("Bad mod folder name in pack: " + f);
                    if (OxMods.Contains(name, StringComparer.OrdinalIgnoreCase) || name.Equals("OXCommon", StringComparison.OrdinalIgnoreCase))
                        throw new Exception("This pack contains \"" + name + "\", which is an OX mod. Packs can't replace OX mods.");
                }

                // id
                string id = expectId ?? Str(pack, "id");
                if (string.IsNullOrEmpty(id)) id = Regex.Replace((Str(pack, "name").Length > 0 ? Str(pack, "name") : Str(meta, "file").Replace(".zip", "")).ToLowerInvariant(), @"[^a-z0-9]+", "-").Trim('-');
                if (id.Length > 48) id = id.Substring(0, 48);
                if (!IdRx.IsMatch(id)) id = "pack-" + Sha256(zipBytes).Substring(0, 8);

                var db = LoadPacksDb();
                var owners = PackOwners();
                foreach (var f in folders)
                {
                    string owner;
                    if (owners.TryGetValue(f, out owner) && owner != id)
                        throw new Exception("\"" + f + "\" is already installed by the pack \"" + owner + "\". Remove that pack first.");
                }

                // back up folders we're about to replace that this pack doesn't already own
                var keep = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { "config.txt", "settings.txt", "config.ini", "settings.ini" };
                if (pack.ContainsKey("keep") && pack["keep"] is ArrayList) foreach (var k in (ArrayList)pack["keep"]) keep.Add(k.ToString());
                var replace = folders.Where(f => Directory.Exists(Path.Combine(mods, f.Replace('/', '\\'))) && !db.ContainsKey(id)).ToList();
                if (replace.Count > 0)
                {
                    string bak = Path.Combine(mods, "_ox_backup_" + DateTime.Now.ToString("yyyyMMdd_HHmmss"));
                    foreach (var f in replace) CopyDir(Path.Combine(mods, f.Replace('/', '\\')), Path.Combine(bak, f.Replace('/', '_')), false);
                    Log("Backed up " + string.Join(", ", replace) + " to " + Path.GetFileName(bak));
                }

                string modsRoot = Path.GetFullPath(mods).TrimEnd('\\') + "\\";
                int copied = 0, kept = 0;
                foreach (var f in folders)
                    foreach (var e in byFolder[f])
                    {
                        string rel = e.FullName.Replace('\\', '/').Substring(rootPrefix.Length);
                        string dst = Path.GetFullPath(Path.Combine(mods, rel.Replace('/', '\\')));
                        if (!dst.StartsWith(modsRoot, StringComparison.OrdinalIgnoreCase)) throw new Exception("Bad path in pack: " + e.FullName);
                        if (File.Exists(dst) && keep.Contains(Path.GetFileName(dst))) { kept++; continue; }
                        Directory.CreateDirectory(Path.GetDirectoryName(dst));
                        e.ExtractToFile(dst, true); copied++;
                    }
                foreach (var m in modFolders) SetModEnabledNoCheck(mods, m);
                Log("Copied " + copied + " files" + (kept > 0 ? " (" + kept + " of your config files kept)" : "") + ". Enabled " + string.Join(", ", modFolders) + ".");

                var rec = new Dictionary<string, object>();
                foreach (var k in new[] { "name", "author", "version", "description", "homepage" }) if (pack.ContainsKey(k)) rec[k] = pack[k];
                foreach (var kv in meta) rec[kv.Key] = kv.Value;   // catalog info wins over the zip's own
                if (!rec.ContainsKey("name")) rec["name"] = id;
                rec["folders"] = folders;
                rec["mods"] = modFolders;
                rec["sha256"] = Sha256(zipBytes);
                rec["installed"] = DateTime.Now.ToString("yyyy-MM-dd HH:mm");
                db[id] = rec;
                SavePacksDb(db);
                Log("Done. Pack \"" + rec["name"] + "\" installed.");
                rec["id"] = id;
                return rec;
            }
        }

        // ------------------------------------------------------------------ remove
        object PacksRemove(string id)
        {
            if (GameRunning()) throw new Exception("Close Splitgate 2 first.");
            string mods = ModsDir;
            if (mods == null) throw new Exception("Game not found.");
            var db = LoadPacksDb();
            if (!db.ContainsKey(id)) throw new Exception("That pack isn't installed.");
            var rec = db[id] as Dictionary<string, object>;
            string modsRoot = Path.GetFullPath(mods).TrimEnd('\\') + "\\";
            var folders = rec != null && rec["folders"] is ArrayList ? ((ArrayList)rec["folders"]).Cast<object>().Select(o => o.ToString()).ToList() : new List<string>();
            var lines = File.Exists(Path.Combine(mods, "mods.txt")) ? File.ReadAllLines(Path.Combine(mods, "mods.txt")).ToList() : new List<string>();
            foreach (var f in folders)
            {
                string full = Path.GetFullPath(Path.Combine(mods, f.Replace('/', '\\')));
                if (!full.StartsWith(modsRoot, StringComparison.OrdinalIgnoreCase) || full.TrimEnd('\\').Length <= modsRoot.Length) continue;
                if (Directory.Exists(full)) Directory.Delete(full, true);
                var rx = new Regex(@"^\s*" + Regex.Escape(f) + @"\s*:", RegexOptions.IgnoreCase);
                lines.RemoveAll(l => rx.IsMatch(l));
            }
            if (File.Exists(Path.Combine(mods, "mods.txt"))) File.WriteAllLines(Path.Combine(mods, "mods.txt"), lines, Encoding.ASCII);
            db.Remove(id);
            SavePacksDb(db);
            return PacksList();
        }

        // ------------------------------------------------------------------ export (make your own pack)
        object PacksExport(Dictionary<string, object> a)
        {
            string mods = ModsDir;
            if (mods == null) throw new Exception("Game not found.");
            string name = Str(a, "name").Trim();
            if (name.Length == 0) throw new Exception("Give the pack a name.");
            var list = a.ContainsKey("mods") && a["mods"] is ArrayList ? ((ArrayList)a["mods"]).Cast<object>().Select(o => o.ToString()).ToList() : new List<string>();
            if (list.Count == 0) throw new Exception("Pick at least one mod.");
            foreach (var m in list)
            {
                if (!ModNameRx.IsMatch(m) || !Directory.Exists(Path.Combine(mods, m))) throw new Exception("No such mod: " + m);
                if (OxMods.Contains(m, StringComparer.OrdinalIgnoreCase)) throw new Exception(m + " is an OX mod. Players get OX mods from the launcher, so leave them out.");
            }
            string id = Regex.Replace(name.ToLowerInvariant(), @"[^a-z0-9]+", "-").Trim('-');
            if (!IdRx.IsMatch(id)) id = "pack-" + DateTime.Now.ToString("yyyyMMddHHmm");

            string outPath;
            using (var d = new SaveFileDialog { Title = "Save mod pack", Filter = "Mod pack (*.zip)|*.zip", FileName = id + ".zip" })
            {
                if (d.ShowDialog(this) != DialogResult.OK) return null;
                outPath = d.FileName;
            }
            var pack = new Dictionary<string, object> {
                { "format", 1 }, { "id", id }, { "name", name }, { "author", Str(a, "author") },
                { "version", Str(a, "version").Length > 0 ? Str(a, "version") : "1.0.0" }, { "description", Str(a, "description") },
                { "mods", list }, { "made", DateTime.Now.ToString("yyyy-MM-dd") } };
            int skipped = 0;
            if (File.Exists(outPath)) File.Delete(outPath);
            using (var za = ZipFile.Open(outPath, ZipArchiveMode.Create))
            {
                var e = za.CreateEntry("pack.json");
                using (var w = new StreamWriter(e.Open(), new UTF8Encoding(false))) w.Write(json.Serialize(pack));
                foreach (var m in list)
                {
                    string dir = Path.Combine(mods, m);
                    foreach (var f in Directory.GetFiles(dir, "*", SearchOption.AllDirectories))
                    {
                        string rel = f.Substring(dir.Length + 1), fn = Path.GetFileName(f);
                        if (PlayerData.Any(p => fn.StartsWith(p, StringComparison.OrdinalIgnoreCase)) || rel.StartsWith("matches\\", StringComparison.OrdinalIgnoreCase)
                            || fn.EndsWith(".log", StringComparison.OrdinalIgnoreCase) || fn.EndsWith(".bak", StringComparison.OrdinalIgnoreCase)) { skipped++; continue; }
                        za.CreateEntryFromFile(f, "Mods/" + m + "/" + rel.Replace('\\', '/'), CompressionLevel.Optimal);
                    }
                }
            }
            return new Dictionary<string, object> { { "path", outPath }, { "skipped", skipped }, { "sha256", Sha256(File.ReadAllBytes(outPath)) } };
        }
    }
}
