// FixtureWinsta: launch a child on a PRIVATE window station and record windows.
// Tests whether console allocations stay inside a non-interactive winsta.
// winexe. Writes fixturewsta-out.txt next to exe.
// Usage: FixtureWinsta.exe <winstaName> <exe> [args...]
using System;
using System.Text;
using System.Runtime.InteropServices;
using System.IO;
using System.Threading;

public static class FixtureWinsta
{
    private const uint WINSTA_ALL_ACCESS = 0x000F037F;
    private const uint DESKTOP_ALL_ACCESS = 0x000F01FF;
    private const uint INFINITE = 0xFFFFFFFF;
    private const uint WAIT_OBJECT_0 = 0;

    private delegate bool EnumDesktopWindowsProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateWindowStationW(string lpWinStaName, uint dwFlags, IntPtr lpsa);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr OpenWindowStationW(string lpszWinSta, bool fInherit, uint dwDesiredAccess);
    [DllImport("user32.dll")] private static extern bool CloseWindowStation(IntPtr hWinSta);
    [DllImport("user32.dll")] private static extern bool SetProcessWindowStation(IntPtr hWinSta);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateDesktopW(string lpDesktop, IntPtr lpszDevice, IntPtr pDevmode, uint dwFlags, uint dwDesiredAccess, IntPtr lpsa);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr OpenDesktopW(string lpszDesktop, uint dwFlags, bool fInherit, uint dwDesiredAccess);
    [DllImport("user32.dll")] private static extern bool CloseDesktop(IntPtr hDesktop);
    [DllImport("user32.dll")] private static extern bool EnumDesktopWindows(IntPtr hDesktop, EnumDesktopWindowsProc cb, IntPtr lParam);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetClassNameW(IntPtr hWnd, StringBuilder s, int n);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetWindowTextW(IntPtr hWnd, StringBuilder s, int n);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CreateProcessW(string lpApplicationName, StringBuilder lpCommandLine,
        IntPtr lpProcessAttributes, IntPtr lpThreadAttributes, bool bInheritHandles,
        uint dwCreationFlags, IntPtr lpEnvironment, string lpCurrentDirectory,
        ref STARTUPINFO lpStartupInfo, out PROCESS_INFORMATION lpProcessInformation);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern uint WaitForSingleObject(IntPtr hHandle, uint dwMilliseconds);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool GetExitCodeProcess(IntPtr hProcess, out uint lpExitCode);
    [DllImport("kernel32.dll")] private static extern bool CloseHandle(IntPtr hObject);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct STARTUPINFO
    {
        public int cb; public string lpReserved; public string lpDesktop; public string lpTitle;
        public int dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute, dwFlags;
        public short wShowWindow, cbReserved2;
        public IntPtr lpReserved2, hStdInput, hStdOutput, hStdError;
    }
    [StructLayout(LayoutKind.Sequential)]
    private struct PROCESS_INFORMATION { public IntPtr hProcess; public IntPtr hThread; public int dwProcessId; public int dwThreadId; }

    private static readonly StringBuilder Report = new StringBuilder();
    private static void Log(string s) { Report.AppendLine(DateTime.Now.ToString("HH:mm:ss.fff") + " " + s); }

    private static bool Cb(IntPtr h, IntPtr l)
    {
        var cls = new StringBuilder(128); GetClassNameW(h, cls, cls.Capacity);
        var ttl = new StringBuilder(512); GetWindowTextW(h, ttl, ttl.Capacity);
        uint pid; GetWindowThreadProcessId(h, out pid);
        string pn = "";
        try { pn = System.Diagnostics.Process.GetProcessById((int)pid).ProcessName; } catch { }
        Log(string.Format("  win hwnd=0x{0:X} vis={1} cls={2} pid={3} proc={4} title={5}",
            h.ToInt64(), IsWindowVisible(h) ? 1 : 0, cls, pid, pn, ttl));
        return true;
    }

    private static string QuoteArg(string arg)
    {
        if (arg.Length > 0 && arg.IndexOfAny(new[] { ' ', '\t', '"' }) < 0) return arg;
        var sb = new StringBuilder("\"");
        int bs = 0;
        foreach (char c in arg)
        {
            if (c == '\\') { bs++; continue; }
            if (c == '"') { sb.Append('\\', bs * 2 + 1); sb.Append('"'); bs = 0; continue; }
            if (bs > 0) { sb.Append('\\', bs); bs = 0; }
            sb.Append(c);
        }
        if (bs > 0) sb.Append('\\', bs * 2);
        sb.Append('"');
        return sb.ToString();
    }

    public static int Main(string[] args)
    {
        string outPath = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "fixturewsta-out.txt");
        try
        {
            if (args.Length < 2) { Log("usage: FixtureWinsta <winsta> <exe> [args...]"); }
            else
            {
                string ws = args[0];
                IntPtr hws = OpenWindowStationW(ws, false, WINSTA_ALL_ACCESS);
                if (hws == IntPtr.Zero)
                    hws = CreateWindowStationW(ws, 0, IntPtr.Zero);
                Log("winsta " + ws + " handle=" + hws.ToInt64() + " err=" + Marshal.GetLastWin32Error());
                if (hws == IntPtr.Zero) throw new Exception("no winsta");
                if (!SetProcessWindowStation(hws)) Log("SetProcessWindowStation failed err=" + Marshal.GetLastWin32Error());

                // ensure a desktop named Default exists in this winsta
                IntPtr desk = OpenDesktopW("Default", 0, false, DESKTOP_ALL_ACCESS);
                if (desk == IntPtr.Zero)
                    desk = CreateDesktopW("Default", IntPtr.Zero, IntPtr.Zero, 0, DESKTOP_ALL_ACCESS, IntPtr.Zero);
                Log("desktop Default handle=" + desk.ToInt64() + " err=" + Marshal.GetLastWin32Error());

                var cmd = new StringBuilder();
                for (int i = 1; i < args.Length; i++) { if (i > 1) cmd.Append(' '); cmd.Append(QuoteArg(args[i])); }
                var si = new STARTUPINFO();
                si.cb = Marshal.SizeOf(typeof(STARTUPINFO));
                si.lpDesktop = ws + "\\Default";
                PROCESS_INFORMATION pi;
                bool ok = CreateProcessW(null, cmd, IntPtr.Zero, IntPtr.Zero, false, 0,
                                         IntPtr.Zero, null, ref si, out pi);
                Log("CreateProcess ok=" + ok + " err=" + Marshal.GetLastWin32Error() + " pid=" + pi.dwProcessId);
                if (ok)
                {
                    CloseHandle(pi.hThread);
                    for (int i = 0; i < 30; i++)
                    {
                        Thread.Sleep(500);
                        Log("--- poll " + i);
                        // re-open desktop each poll (may have been recreated)
                        IntPtr d2 = OpenDesktopW("Default", 0, false, DESKTOP_ALL_ACCESS);
                        if (d2 != IntPtr.Zero) { EnumDesktopWindows(d2, Cb, IntPtr.Zero); CloseDesktop(d2); }
                        else Log("  OpenDesktop(Default) failed err=" + Marshal.GetLastWin32Error());
                        if (WaitForSingleObject(pi.hProcess, 0) == WAIT_OBJECT_0) break;
                    }
                    uint code; GetExitCodeProcess(pi.hProcess, out code);
                    Log("child exit=" + code);
                    CloseHandle(pi.hProcess);
                }
            }
        }
        catch (Exception ex) { Log("EX " + ex); }
        File.WriteAllText(outPath, Report.ToString());
        return 0;
    }
}
