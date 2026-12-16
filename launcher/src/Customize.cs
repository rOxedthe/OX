// OX Launcher - the Customize page: writes ue4ss\\Mods\\OXCustom (custom.txt + the player's own pictures).
// Copyright (c) 2026 OX. Licensed under the Apache License 2.0 (see LICENSE and NOTICE).
// The pictures stay on this PC: they are never part of a build, a release or a mod pack.
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.RegularExpressions;
using System.Windows.Forms;

namespace OXLauncher
{
    public partial class MainForm
    {
        static readonly Dictionary<string, string> CustomKeys = new Dictionary<string, string>   // key -> allowed values ("" = any text)
        {
            { "title", "" }, { "framegen", "off|auto|2x|3x|4x" }, { "perf_weapon_anims", "off" }, { "perf_portals", "off" },
            { "perf_lighting", "off" }, { "perf_effects", "off" }, { "perf_background", "off" },
        };
        static readonly string[] CustomArt = { "icon", "logo", "loading" };

        string CustomModDir()
        {
            string mods = ModsDir;
            if (mods == null) throw new Exception("Game not found.");
            string d = Path.Combine(mods, "OXCustom");
            if (!Directory.Exists(Path.Combine(d, "Scripts"))) throw new Exception("Install OX first (Play page).");
            return d;
        }

        Dictionary<string, string> ReadCustom(string dir)
        {
            var r = new Dictionary<string, string>();
            string p = Path.Combine(dir, "custom.txt");
            if (File.Exists(p))
                foreach (var line in File.ReadAllLines(p, Encoding.UTF8))
                {
                    var m = Regex.Match(line, @"^\s*(\w+)\s*=\s*(.*?)\s*$");
                    if (m.Success && CustomKeys.ContainsKey(m.Groups[1].Value)) r[m.Groups[1].Value] = m.Groups[2].Value;
                }
            return r;
        }

        object CustomState()
        {
            var art = new Dictionary<string, object>(); string dir;
            try { dir = CustomModDir(); } catch { return new Dictionary<string, object> { { "installed", false }, { "values", new Dictionary<string, string>() }, { "art", art } }; }
            foreach (var what in CustomArt)
            {
                // previews are small copies in the launcher's own folder (the page can't read the game folder)
                string src = Directory.GetFiles(dir, what + ".*").FirstOrDefault(), prev = Path.Combine(CustomDir, "prev_" + what + ".png");
                art[what] = src != null && File.Exists(prev) ? "https://ox.user/prev_" + what + ".png?v=" + File.GetLastWriteTimeUtc(prev).Ticks : null;
            }
            return new Dictionary<string, object> { { "installed", true }, { "values", ReadCustom(dir) }, { "art", art } };
        }

        object CustomSet(string key, string value)
        {
            string allowed, dir = CustomModDir();
            if (!CustomKeys.TryGetValue(key ?? "", out allowed)) throw new Exception("Unknown setting.");
            value = Regex.Replace(value ?? "", @"[\p{C}]", " ").Trim();
            if (value.Length > 60) value = value.Substring(0, 60);
            if (value != "" && allowed != "" && !allowed.Split('|').Contains(value)) throw new Exception("Unknown value.");
            var v = ReadCustom(dir);
            if (value == "") v.Remove(key); else v[key] = value;
            var sb = new StringBuilder("# OX Customize page (OX Launcher). key = value; a missing line means the default.\n");
            foreach (var kv in v) sb.Append(kv.Key + " = " + kv.Value + "\n");
            File.WriteAllText(Path.Combine(dir, "custom.txt"), sb.ToString(), new UTF8Encoding(false));
            return CustomState();
        }

        object CustomPick(string what)
        {
            if (!CustomArt.Contains(what)) throw new Exception("Unknown picture.");
            string dir = CustomModDir();
            using (var d = new OpenFileDialog { Title = "Choose a picture", Filter = "Images|*.png;*.jpg;*.jpeg" })
            {
                if (d.ShowDialog(this) != DialogResult.OK) return null;
                if (new FileInfo(d.FileName).Length > 30L * 1024 * 1024) throw new Exception("That image is over 30 MB.");
                SaveCustomArt(what, d.FileName, dir);
            }
            return CustomState();
        }

        // Always re-saved, so the game only ever gets a clean, sensibly sized file.
        void SaveCustomArt(string what, string file, string dir)
        {
            using (var ms = new MemoryStream(File.ReadAllBytes(file)))
            using (var src = Image.FromStream(ms))
            {
                int max = what == "loading" ? 1920 : what == "logo" ? 1024 : 256;
                CustomClear(what);
                Directory.CreateDirectory(CustomDir);
                if (what == "icon") WriteIco(src, Path.Combine(dir, "icon.ico"));
                else using (var b = Fit(src, max, max, false)) b.Save(Path.Combine(dir, what + ".png"), ImageFormat.Png);
                using (var b = Fit(src, 216, 132, false)) b.Save(Path.Combine(CustomDir, "prev_" + what + ".png"), ImageFormat.Png);
            }
        }

        void CustomClear(string what)
        {
            if (!CustomArt.Contains(what)) throw new Exception("Unknown picture.");
            foreach (var f in Directory.GetFiles(CustomModDir(), what + ".*")) File.Delete(f);
            string prev = Path.Combine(CustomDir, "prev_" + what + ".png");
            if (File.Exists(prev)) File.Delete(prev);
        }

        // scaled to fit w x h (never enlarged); square = centred on a transparent w x h canvas
        static Bitmap Fit(Image src, int w, int h, bool square)
        {
            double k = Math.Min(Math.Min((double)w / src.Width, (double)h / src.Height), square ? double.MaxValue : 1.0);
            int iw = Math.Max(1, (int)Math.Round(src.Width * k)), ih = Math.Max(1, (int)Math.Round(src.Height * k));
            var b = new Bitmap(square ? w : iw, square ? h : ih, PixelFormat.Format32bppArgb);
            using (var g = Graphics.FromImage(b))
            {
                g.InterpolationMode = InterpolationMode.HighQualityBicubic; g.PixelOffsetMode = PixelOffsetMode.HighQuality;
                g.DrawImage(src, new Rectangle((b.Width - iw) / 2, (b.Height - ih) / 2, iw, ih));
            }
            return b;
        }

        static void WriteIco(Image src, string path)
        {
            int[] sizes = { 256, 64, 48, 32, 16 };
            var png = sizes.Select(s => { using (var b = Fit(src, s, s, true)) using (var m = new MemoryStream()) { b.Save(m, ImageFormat.Png); return m.ToArray(); } }).ToArray();
            using (var w = new BinaryWriter(File.Create(path)))
            {
                w.Write((short)0); w.Write((short)1); w.Write((short)sizes.Length);
                int at = 6 + 16 * sizes.Length;
                for (int i = 0; i < sizes.Length; i++)
                {
                    w.Write((byte)(sizes[i] % 256)); w.Write((byte)(sizes[i] % 256)); w.Write((short)0); w.Write((short)1); w.Write((short)32);
                    w.Write(png[i].Length); w.Write(at); at += png[i].Length;
                }
                foreach (var p in png) w.Write(p);
            }
        }
    }
}
