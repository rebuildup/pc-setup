// FixtureLauncher: launch a child process on a private desktop and record
// what windows exist there while it runs. Diagnostic for pc-setup#520.
// winexe: no console of its own. Writes fixture520-out.txt next to exe.
// Usage: FixtureLauncher.exe <desktopName> <exe> [args...]
using System;
using System.Text;
using System.Runtime.InteropServices;
using System.Collections.Generic;
using System.IO;
using System.Threading;

public static class FixtureLauncher
{
    private const uint DESKTOP_ALL_ACCESS = 0x000F01FF;
    private const uint INFINITE = 0xFFFFFFFF;
    private const uint WAIT_OBJECT_0 = 0;

    private delegate bool EnumDesktopWindowsProc(IntPtr hWnd, IntPtr lParam);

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
    private static IntPtr _desktop;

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
        string outPath = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "fixture520-out.txt");
        try
        {
            if (args.Length < 2) { Log("usage: FixtureLauncher <desktop> <exe> [args...]"); }
            else
            {
                string desk = args[0];
                _desktop = OpenDesktopW(desk, 0, false, DESKTOP_ALL_ACCESS);
                if (_desktop == IntPtr.Zero)
                    _desktop = CreateDesktopW(desk, IntPtr.Zero, IntPtr.Zero, 0, DESKTOP_ALL_ACCESS, IntPtr.Zero);
                Log("desktop " + desk + " handle=" + _desktop.ToInt64() + " err=" + Marshal.GetLastWin32Error());
                if (_desktop == IntPtr.Zero) throw new Exception("no desktop");

                var cmd = new StringBuilder();
                for (int i = 1; i < args.Length; i++) { if (i > 1) cmd.Append(' '); cmd.Append(QuoteArg(args[i])); }
                var si = new STARTUPINFO();
                si.cb = Marshal.SizeOf(typeof(STARTUPINFO));
                si.lpDesktop = "WinSta0\\" + desk;
                PROCESS_INFORMATION pi;
                // flags=0: child is a console app with no inherited console ->
                // it will allocate a console; it must land on `desk`.
                bool ok = CreateProcessW(null, cmd, IntPtr.Zero, IntPtr.Zero, false, 0,
                                         IntPtr.Zero, null, ref si, out pi);
                Log("CreateProcess ok=" + ok + " err=" + Marshal.GetLastWin32Error() + " pid=" + pi.dwProcessId);
                if (ok)
                {
                    CloseHandle(pi.hThread);
                    // Poll the desktop's windows while the child runs (~child sleeps).
                    for (int i = 0; i < 30; i++)
                    {
                        Thread.Sleep(500);
                        Log("--- poll " + i);
                        EnumDesktopWindows(_desktop, Cb, IntPtr.Zero);
                        if (WaitForSingleObject(pi.hProcess, 0) == WAIT_OBJECT_0) break;
                    }
                    uint code;
                    GetExitCodeProcess(pi.hProcess, out code);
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
