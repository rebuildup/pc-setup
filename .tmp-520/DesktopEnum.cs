// DesktopEnum: list top-level windows on a named desktop (read-only).
// Build: csc -nologo -target:winexe -out:DesktopEnum.exe DesktopEnum.cs
// Usage: DesktopEnum.exe <desktopName>   e.g. DesktopEnum.exe HerdrHidden
using System;
using System.Text;
using System.Runtime.InteropServices;
using System.Collections.Generic;

public static class DesktopEnum
{
    private const uint DESKTOP_READOBJECTS = 0x0001;
    private const uint DESKTOP_ENUMERATE = 0x0040;
    private const uint OBJID_WINDOW = 0;

    private delegate bool EnumDesktopWindowsProc(IntPtr hWnd, IntPtr lParam);
    private delegate bool EnumProc(IntPtr hDesktop, IntPtr lParam);

    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr OpenDesktopW(string lpszDesktop, uint dwFlags, bool fInherit, uint dwDesiredAccess);
    [DllImport("user32.dll")] private static extern bool CloseDesktop(IntPtr hDesktop);
    [DllImport("user32.dll")] private static extern bool EnumDesktopWindows(IntPtr hDesktop, EnumDesktopWindowsProc cb, IntPtr lParam);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetClassNameW(IntPtr hWnd, StringBuilder s, int n);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetWindowTextW(IntPtr hWnd, StringBuilder s, int n);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
    [DllImport("user32.dll")] private static extern IntPtr GetThreadDesktop(uint dwThreadId);
    [DllImport("kernel32.dll")] private static extern uint GetCurrentThreadId();

    private static readonly List<string> Rows = new List<string>();

    private static bool Cb(IntPtr h, IntPtr l)
    {
        var cls = new StringBuilder(128); GetClassNameW(h, cls, cls.Capacity);
        var ttl = new StringBuilder(512); GetWindowTextW(h, ttl, ttl.Capacity);
        uint pid; GetWindowThreadProcessId(h, out pid);
        string pn = "";
        try { pn = System.Diagnostics.Process.GetProcessById((int)pid).ProcessName; } catch { }
        Rows.Add(string.Format("hwnd=0x{0:X} vis={1} cls={2} pid={3} proc={4} title={5}",
            h.ToInt64(), IsWindowVisible(h) ? 1 : 0, cls, pid, pn, ttl));
        return true;
    }

    public static int Main(string[] args)
    {
        // winexe: no console. Results go to a file next to the exe.
        string outPath = System.IO.Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "deskenum-out.txt");
        var sb = new StringBuilder();
        if (args.Length == 0) { sb.AppendLine("usage: DesktopEnum <desktop>"); }
        else
        {
            IntPtr d = OpenDesktopW(args[0], 0, false, DESKTOP_READOBJECTS | DESKTOP_ENUMERATE);
            if (d == IntPtr.Zero) sb.AppendLine("OpenDesktop failed: " + Marshal.GetLastWin32Error());
            else
            {
                Rows.Clear();
                EnumDesktopWindows(d, Cb, IntPtr.Zero);
                CloseDesktop(d);
                foreach (var r in Rows) sb.AppendLine(r);
                sb.AppendLine("TOTAL=" + Rows.Count);
            }
        }
        System.IO.File.WriteAllText(outPath, sb.ToString());
        return 0;
    }
}
