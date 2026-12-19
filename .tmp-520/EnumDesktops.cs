// EnumDesktops: list desktop names on the caller's window station.
// winexe, writes desktops-out.txt next to exe.
using System;
using System.Text;
using System.Runtime.InteropServices;
using System.Collections.Generic;

public static class EnumDesktops
{
    private delegate bool EnumProc(IntPtr hDesktop, IntPtr lParam);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern bool EnumDesktopsW(IntPtr hWinSta, EnumProc cb, IntPtr lParam);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern bool GetUserObjectInformationW(IntPtr hObj, int nIndex, StringBuilder pvInfo, uint nLength, out uint lpnLengthNeeded);
    [DllImport("user32.dll")] private static extern IntPtr GetProcessWindowStation();

    private static readonly List<string> Names = new List<string>();
    private static bool Cb(IntPtr h, IntPtr l)
    {
        var sb = new StringBuilder(256); uint need;
        if (GetUserObjectInformationW(h, 2 /*UOI_NAME*/, sb, (uint)sb.Capacity * 2, out need))
            Names.Add(sb.ToString());
        return true;
    }

    public static int Main()
    {
        string outPath = System.IO.Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "desktops-out.txt");
        bool ok = EnumDesktopsW(GetProcessWindowStation(), Cb, IntPtr.Zero);
        Names.Add("ENUM_OK=" + ok);
        System.IO.File.WriteAllText(outPath, string.Join("\n", Names.ToArray()) + "\nTOTAL=" + Names.Count);
        return 0;
    }
}
