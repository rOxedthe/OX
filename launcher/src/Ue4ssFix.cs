// OX Launcher - one small crash fix inside UE4SS.dll (the mod loader), the same one as tools/ue4ss_gcfix.
// Copyright (c) 2026 OX. Licensed under the Apache License 2.0 (see LICENSE and NOTICE).
//
// UE4SS v4.0.0 cleans up a game object without checking that it exists (UE4SS.dll+0x2BE223, reading address 0).
// This adds that check. It only touches a file whose bytes are exactly the expected ones, and keeps the
// original next to it as UE4SS.dll.pre-gcfix.
using System;
using System.IO;
using System.Linq;
using System.Text;

namespace OXLauncher
{
    static class Ue4ssFix
    {
        const int Site = 0x2BE21E, CaveInText = 0xD1FCF0;
        static readonly byte[] SiteBytes = { 0x33, 0xD2, 0x48, 0x8B, 0xC8, 0x4C, 0x8B, 0x00, 0x41, 0xFF, 0x10, 0x33, 0xC0, 0x48, 0x83, 0xC4, 0x28, 0xC3 };
        // test rax,rax / je over the call / the original instructions
        static readonly byte[] Cave = { 0x48, 0x85, 0xC0, 0x74, 0x0B, 0x33, 0xD2, 0x48, 0x8B, 0xC8, 0x4C, 0x8B, 0x00, 0x41, 0xFF, 0x10, 0x33, 0xC0, 0x48, 0x83, 0xC4, 0x28, 0xC3 };

        static bool Same(byte[] d, int at, byte[] b)
        {
            if (at < 0 || at + b.Length > d.Length) return false;
            for (int i = 0; i < b.Length; i++) if (d[at + i] != b[i]) return false;
            return true;
        }

        // Returns what was done; throws when this isn't the UE4SS the fix was written for.
        public static string Apply(string dll)
        {
            if (!File.Exists(dll)) throw new Exception("UE4SS.dll not found.");
            byte[] d = File.ReadAllBytes(dll);
            int pe = BitConverter.ToInt32(d, 0x3C), sections = BitConverter.ToUInt16(d, pe + 6);
            int table = pe + 24 + BitConverter.ToUInt16(d, pe + 20), hdr = -1;
            for (int i = 0; i < sections; i++)
                if (Encoding.ASCII.GetString(d, table + i * 40, 8).TrimEnd('\0') == ".text") hdr = table + i * 40;
            if (hdr < 0) throw new Exception("UE4SS.dll has no code section.");
            int vsize = BitConverter.ToInt32(d, hdr + 8), va = BitConverter.ToInt32(d, hdr + 12);
            int rawSize = BitConverter.ToInt32(d, hdr + 16), raw = BitConverter.ToInt32(d, hdr + 20);
            int site = raw + (Site - va), cave = raw + CaveInText;
            byte[] jump = new byte[] { 0xE9 }.Concat(BitConverter.GetBytes(va + CaveInText - (Site + 5))).ToArray();

            if (Same(d, site, jump) && Same(d, cave, Cave)) return "already there";
            if (!Same(d, site, SiteBytes)) throw new Exception("this isn't the UE4SS v4.0.0 the fix was made for.");
            if (CaveInText + Cave.Length > rawSize || !Same(d, cave, new byte[Cave.Length + 8])) throw new Exception("no free space for it in UE4SS.dll.");

            string backup = dll + ".pre-gcfix";
            if (!File.Exists(backup)) File.Copy(dll, backup);
            Cave.CopyTo(d, cave);
            jump.CopyTo(d, site);
            BitConverter.GetBytes(Math.Max(vsize, CaveInText + Cave.Length)).CopyTo(d, hdr + 8);
            File.WriteAllBytes(dll, d);
            return "added (original kept as " + Path.GetFileName(backup) + ")";
        }
    }
}
