// OX Launcher - local window icon from the player's own picture.
// Copyright (c) 2026 OX. Licensed under the Apache License 2.0 (see LICENSE and NOTICE).
// If the player has set hero art (Settings > Hero art), the window and taskbar icon become a
// square crop of it. The picture stays on this PC: it's never part of a build or release.
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Windows.Forms;

namespace OXLauncher
{
    public partial class MainForm
    {
        [DllImport("user32.dll")] static extern bool DestroyIcon(IntPtr h);
        IntPtr userIconHandle = IntPtr.Zero;

        void ApplyUserIcon()
        {
            Icon next = null;
            try
            {
                string f = Directory.Exists(CustomDir) ? Directory.GetFiles(CustomDir, "hero.*")
                    .FirstOrDefault(x => new[] { ".png", ".jpg", ".jpeg" }.Contains(Path.GetExtension(x).ToLowerInvariant())) : null;
                if (f != null)
                {
                    using (var src = new Bitmap(f))
                    using (var bmp = new Bitmap(256, 256))
                    using (var g = Graphics.FromImage(bmp))
                    {
                        // square crop around the middle, nudged up a little (faces sit above centre)
                        int side = Math.Min(src.Width, src.Height);
                        int x = (src.Width - side) / 2, y = Math.Max(0, (src.Height - side) / 2 - side / 10);
                        g.InterpolationMode = InterpolationMode.HighQualityBicubic;
                        g.SmoothingMode = SmoothingMode.AntiAlias;
                        using (var path = new GraphicsPath())
                        {
                            path.AddEllipse(0, 0, 255, 255);
                            g.SetClip(path);
                            g.DrawImage(src, new Rectangle(0, 0, 256, 256), new Rectangle(x, y, side, side), GraphicsUnit.Pixel);
                        }
                        IntPtr h = bmp.GetHicon();
                        next = Icon.FromHandle(h);
                        if (userIconHandle != IntPtr.Zero) DestroyIcon(userIconHandle);
                        userIconHandle = h;
                    }
                }
            }
            catch { next = null; }
            if (next == null) { try { next = Icon.ExtractAssociatedIcon(Application.ExecutablePath); } catch { } }
            if (next != null) Icon = next;
        }
    }
}
