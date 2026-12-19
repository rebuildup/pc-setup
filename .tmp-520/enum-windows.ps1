$ErrorActionPreference = 'Continue'
Add-Type @'
using System;
using System.Text;
using System.Runtime.InteropServices;
using System.Collections.Generic;
public class WinEnum {
    public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumWindowsProc cb, IntPtr lp);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern int GetWindowText(IntPtr hWnd, StringBuilder sb, int max);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
    [DllImport("user32.dll")] public static extern int GetClassName(IntPtr hWnd, StringBuilder sb, int max);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    public static List<string> Rows = new List<string>();
    public static bool Cb(IntPtr h, IntPtr l) {
        var t = new StringBuilder(512); GetWindowText(h, t, 512);
        var c = new StringBuilder(256); GetClassName(h, c, 256);
        uint pid; GetWindowThreadProcessId(h, out pid);
        string p = "";
        try { p = System.Diagnostics.Process.GetProcessById((int)pid).ProcessName; } catch {}
        Rows.Add(string.Format("{0}\tvis={1}\tcls={2}\tpid={3}\tproc={4}\ttitle={5}",
            h.ToString("X"), IsWindowVisible(h)?1:0, c, pid, p, t.ToString().Replace("\t"," ").Replace("\r"," ").Replace("\n"," ")));
        return true;
    }
}
'@
[WinEnum]::Rows.Clear()
[void][WinEnum]::EnumWindows({ param($h,$l) [WinEnum]::Cb($h,$l) }, [IntPtr]::Zero)
$fg = [WinEnum]::GetForegroundWindow()
"FOREGROUND: $fg"
[WinEnum]::Rows | Sort-Object | Out-File -Encoding utf8 'C:\Users\rebui\src\pc-setup\.tmp-520\windows.txt'
"TOTAL: $([WinEnum]::Rows.Count)"
