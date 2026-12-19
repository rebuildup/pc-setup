// WinWatch: passive window/foreground event recorder for pc-setup#520 diagnosis.
// Logs JSONL; never shows, hides, moves, or activates any window.
// Build: csc /target:winexe /out:WinWatch.exe WinWatch.cs
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public static class WinWatch
{
    private const uint EVENT_OBJECT_CREATE = 0x8000;
    private const uint EVENT_OBJECT_SHOW   = 0x8002;
    private const uint EVENT_SYSTEM_FOREGROUND = 0x0003;
    private const uint WINEVENT_OUTOFCONTEXT = 0x0000;
    private const uint OBJID_WINDOW = 0;

    private delegate void WinEventProc(IntPtr hook, uint evt, IntPtr hwnd, int idObj, int idChild, uint tid, uint ms);

    [DllImport("user32.dll")] private static extern IntPtr SetWinEventHook(uint min, uint max, IntPtr mod, WinEventProc cb, uint pid, uint tid, uint flags);
    [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] private static extern int GetClassNameW(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] private static extern int GetWindowTextW(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("kernel32.dll")] private static extern uint GetCurrentThreadId();
    [DllImport("user32.dll")] private static extern bool TranslateMessage(ref MSG m);
    [DllImport("user32.dll")] private static extern IntPtr DispatchMessage(ref MSG m);

    [StructLayout(LayoutKind.Sequential)] private struct MSG { public IntPtr hwnd; public uint message; public IntPtr wParam; public IntPtr lParam; public uint time; public int pt_x; public int pt_y; }

    private static StreamWriter _w;
    private static readonly object _lock = new object();
    private static readonly Dictionary<uint, string> _procCache = new Dictionary<uint, string>();
    private static readonly HashSet<string> _watchClasses = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
    {
        "ConsoleWindowClass", "PseudoConsoleWindow", "CASCADIA_HOSTING_WINDOW_CLASS",
        "PseudoConsoleConsoleWindowClass", "ConsoleWindowClassProxy"
    };

    private static string Json(string s)
    {
        if (s == null) return "null";
        var sb = new StringBuilder(s.Length + 8);
        sb.Append('"');
        foreach (char c in s)
        {
            switch (c)
            {
                case '"': sb.Append("\\\""); break;
                case '\\': sb.Append("\\\\"); break;
                case '\n': sb.Append("\\n"); break;
                case '\r': sb.Append("\\r"); break;
                case '\t': sb.Append("\\t"); break;
                default:
                    if (c < 0x20) sb.Append("\\u").Append(((int)c).ToString("x4"));
                    else sb.Append(c);
                    break;
            }
        }
        sb.Append('"');
        return sb.ToString();
    }

    private static string ProcInfo(uint pid)
    {
        if (pid == 0) return "";
        lock (_procCache)
        {
            string v;
            if (_procCache.TryGetValue(pid, out v)) return v;
        }
        string info = "";
        try
        {
            var p = Process.GetProcessById((int)pid);
            info = p.ProcessName;
            try { info += "|" + p.MainModule.FileName; } catch { }
        }
        catch { info = "<inaccessible>"; }
        lock (_procCache) { if (_procCache.Count < 20000) _procCache[pid] = info; }
        return info;
    }

    private static string WinInfo(IntPtr h)
    {
        var cls = new StringBuilder(128); GetClassNameW(h, cls, cls.Capacity);
        var ttl = new StringBuilder(512); GetWindowTextW(h, ttl, ttl.Capacity);
        uint pid; GetWindowThreadProcessId(h, out pid);
        string vis = IsWindowVisible(h) ? "1" : "0";
        return string.Format("cls={0} vis={1} pid={2} proc={3} title={4} hwnd=0x{5:X}",
            cls, vis, pid, ProcInfo(pid), Json(ttl.ToString()), h.ToInt64());
    }

    private static void Log(string kind, string detail)
    {
        string line = string.Format("{{\"t\":\"{0}\",\"kind\":\"{1}\",\"d\":\"{2}\"}}",
            DateTime.UtcNow.ToString("yyyy-MM-ddTHH:mm:ss.fffZ"), kind,
            detail.Replace("\\", "\\\\").Replace("\"", "\\\""));
        lock (_lock)
        {
            try { _w.WriteLine(line); _w.Flush(); } catch { }
        }
    }

    private static WinEventProc _cb; // keep alive
    private static Timer _heartbeat; // keep alive: an unrooted Timer can be GC'd and silently stop firing

    private static void OnEvent(IntPtr hook, uint evt, IntPtr hwnd, int idObj, int idChild, uint tid, uint ms)
    {
        try
        {
            if (hwnd == IntPtr.Zero || idObj != OBJID_WINDOW || idChild != 0) return;
            if (evt == EVENT_SYSTEM_FOREGROUND)
            {
                Log("foreground", WinInfo(hwnd));
                return;
            }
            var cls = new StringBuilder(128); GetClassNameW(hwnd, cls, cls.Capacity);
            if (!_watchClasses.Contains(cls.ToString())) return;
            Log(evt == EVENT_OBJECT_CREATE ? "win_create" : "win_show", WinInfo(hwnd));
        }
        catch { }
    }

    public static int Main()
    {
        string dir = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "pc-setup", "winwatch");
        Directory.CreateDirectory(dir);
        string path = Path.Combine(dir, "events-" + DateTime.Now.ToString("yyyyMMdd-HHmmss") + ".jsonl");
        _w = new StreamWriter(new FileStream(path, FileMode.Append, FileAccess.Write, FileShare.ReadWrite), Encoding.UTF8);
        Log("start", "pid=" + Process.GetCurrentProcess().Id + " file=" + path);

        _cb = OnEvent;
        // OBJECT_CREATE..OBJECT_SHOW covers create/show/hide/name events for windows.
        SetWinEventHook(EVENT_OBJECT_CREATE, EVENT_OBJECT_SHOW, IntPtr.Zero, _cb, 0, 0, WINEVENT_OUTOFCONTEXT);
        // Foreground changes.
        SetWinEventHook(EVENT_SYSTEM_FOREGROUND, EVENT_SYSTEM_FOREGROUND, IntPtr.Zero, _cb, 0, 0, WINEVENT_OUTOFCONTEXT);

        // Heartbeat every 30 s so certification can verify the observation
        // window was continuously covered (no silent collector gaps).
        _heartbeat = new Timer(delegate { Log("heartbeat", "alive"); }, null, 30000, 30000);

        MSG m;
        while (GetMessage(out m, IntPtr.Zero, 0, 0) > 0)
        {
            TranslateMessage(ref m);
            DispatchMessage(ref m);
        }
        return 0;
    }

    [DllImport("user32.dll")] private static extern int GetMessage(out MSG m, IntPtr h, uint a, uint b);
}
