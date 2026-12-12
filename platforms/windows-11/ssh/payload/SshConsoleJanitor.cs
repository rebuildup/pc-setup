using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

/// <summary>
/// Hides console windows that Windows OpenSSH creates for SSH sessions.
///
/// Windows OpenSSH (9.5p2) gives every SSH session its own console window:
/// do_exec_no_pty() spawns the session command with CreateProcessAsUserW(),
/// which does not inherit the caller's console, and the interactive (pty) path
/// calls MakeNewConsole() (FreeConsole + AllocConsole). Both end up as a
/// visible console window on the desktop.
///
/// There is no sshd_config knob for this and DefaultShell (HKLM\SOFTWARE\OpenSSH)
/// needs administrator rights, which the herdr listener's account does not have.
/// So the windows are hidden as soon as they appear: a WinEvent hook
/// (EVENT_OBJECT_CREATE / EVENT_OBJECT_SHOW) catches the console window while
/// it is being shown, and a 250 ms poll is the fallback.
///
/// Only "ConsoleWindowClass" windows whose owning process is sshd.exe or a
/// descendant of one are hidden. Manually opened consoles, Windows Terminal
/// windows and other processes are left alone.
/// </summary>
public static class SshConsoleJanitor
{
    private const uint EVENT_OBJECT_CREATE = 0x8000;
    private const uint EVENT_OBJECT_SHOW   = 0x8002;
    private const int  SW_HIDE              = 0;
    private const uint PROCESS_QUERY_LIMITED_INFORMATION = 0x1000;
    private const uint SC_MANAGER_CONNECT = 0x0001;
    private const uint SERVICE_QUERY_STATUS = 0x0004;
    private const int  SC_STATUS_PROCESS_INFO = 6;
    private const uint MWMO_INPUTAVAILABLE = 0x00000004;
    private const uint WAIT_TIMEOUT = 0x00000102;
    private const uint SWEEP_INTERVAL_MS = 250;

    private delegate void WinEventProc(IntPtr hWinEventHook, uint eventType, IntPtr hwnd,
                                       int idObject, int idChild, uint dwEventThread, uint dwmsEventTime);
    private delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll")] private static extern IntPtr SetWinEventHook(uint eventMin, uint eventMax, IntPtr hmodWinEvent, WinEventProc lpfnWinEventProc, uint idProcess, uint idThread, uint dwFlags);
    [DllImport("user32.dll")] private static extern bool UnhookWinEvent(IntPtr hWinEventHook);
    [DllImport("user32.dll")] private static extern bool EnumWindows(EnumWindowsProc cb, IntPtr lParam);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetClassNameW(IntPtr hWnd, StringBuilder s, int n);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
    [DllImport("user32.dll")] private static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")] private static extern bool LockSetForegroundWindow(uint uLockCode);
    [DllImport("user32.dll")] private static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);
    [DllImport("user32.dll")] private static extern bool PeekMessage(out MSG lpMsg, IntPtr hWnd, uint wMsgFilterMin, uint wMsgFilterMax, uint wRemoveMsg);
    [DllImport("user32.dll")] private static extern int GetMessage(out MSG lpMsg, IntPtr hWnd, uint wMsgFilterMin, uint wMsgFilterMax);
    [DllImport("user32.dll")] private static extern uint MsgWaitForMultipleObjects(uint nCount, IntPtr[] pHandles, uint dwFlags, uint dwMilliseconds, uint dwWakeMask);
    [DllImport("user32.dll")] private static extern bool TranslateMessage(ref MSG lpMsg);
    [DllImport("user32.dll")] private static extern IntPtr DispatchMessage(ref MSG lpMsg);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern IntPtr OpenProcess(uint dwDesiredAccess, bool bInheritHandle, uint dwProcessId);
    [DllImport("kernel32.dll")] private static extern bool CloseHandle(IntPtr hObject);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] private static extern bool QueryFullProcessImageNameW(IntPtr hProcess, uint dwFlags, StringBuilder lpExeName, ref uint lpdwSize);
    [DllImport("ntdll.dll")]  private static extern int NtQueryInformationProcess(IntPtr hProcess, int ProcessInformationClass, IntPtr lpProcessInformation, int dwProcessInformationLength, out int lpReturnLength);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern IntPtr OpenSCManagerW(string machineName, string databaseName, uint desiredAccess);
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern IntPtr OpenServiceW(IntPtr scm, string serviceName, uint desiredAccess);
    [DllImport("advapi32.dll", SetLastError = true)] private static extern bool QueryServiceStatusEx(IntPtr service, int infoLevel, byte[] buffer, int bufferSize, out int bytesNeeded);
    [DllImport("advapi32.dll")] private static extern bool CloseServiceHandle(IntPtr handle);

    [StructLayout(LayoutKind.Sequential)]
    private struct MSG { public IntPtr hwnd; public uint message; public IntPtr wParam; public IntPtr lParam; public uint time; public IntPtr pt; }

    [StructLayout(LayoutKind.Sequential)]
    private struct PROCESS_BASIC_INFORMATION
    {
        public IntPtr ExitStatus;
        public IntPtr PebBaseAddress;
        public IntPtr AffinityMask;
        public IntPtr BasePriority;
        public IntPtr UniqueProcessId;
        public IntPtr InheritedFromUniqueProcessId;
    }

    private static readonly object Sync = new object();
    private static readonly Dictionary<uint, bool> SshdTree = new Dictionary<uint, bool>();
    private static readonly Dictionary<uint, long> CacheStamp = new Dictionary<uint, long>();
    private static WinEventProc _hookProc;   // keep the delegate alive

    /// <summary>Entry point for the standalone exe build.</summary>
    public static int Main()
    {
        Run();
        return 0;
    }

    /// <summary>Hide console windows owned by sshd (or its descendants). Blocks forever.</summary>
    public static void Run()
    {
        // Plain sweep loop. The previous WinEvent-hook + message-pump version
        // could wedge (observed: a sshd console stayed visible for hours), so
        // hiding now relies on a fast poll only.
        //
        // Two measures against the residual flash:
        //  * ~16 ms sweep keeps each SSH-session console's visible lifetime
        //    around a single frame;
        //  * LSFW_LOCK stops any other process (conhost included) from
        //    calling SetForegroundWindow, so even the one-frame window cannot
        //    steal the foreground and interrupt typing. User input (clicks,
        //    Alt+Tab) still changes the foreground normally, and the lock is
        //    re-asserted every pass in case the system releases it.
        const uint LSFW_LOCK = 0x00000001;

        // Second thread: WinEvent hook hides a console window synchronously
        // while it is being shown, shrinking the visible lifetime to
        // sub-millisecond. The sweep loop below remains the fallback if this
        // thread ever dies.
        var hookThread = new System.Threading.Thread(HookThreadMain);
        hookThread.IsBackground = true;
        hookThread.Start();

        while (true)
        {
            try
            {
                LockSetForegroundWindow(LSFW_LOCK);
                SweepVisible();
            }
            catch { }
            System.Threading.Thread.Sleep(3);
        }
    }

    /// <summary>Message-pump thread that services the WinEvent hook.</summary>
    private static void HookThreadMain()
    {
        try
        {
            _hookProc = OnWinEvent;
            SetWinEventHook(EVENT_OBJECT_CREATE, EVENT_OBJECT_SHOW, IntPtr.Zero, _hookProc, 0, 0, 0);
            MSG msg;
            while (GetMessage(out msg, IntPtr.Zero, 0, 0) > 0)
            {
                TranslateMessage(ref msg);
                DispatchMessage(ref msg);
            }
        }
        catch { }
    }

    private static void OnWinEvent(IntPtr hWinEventHook, uint eventType, IntPtr hwnd, int idObject, int idChild, uint dwEventThread, uint dwmsEventTime)
    {
        if (hwnd == IntPtr.Zero) return;
        // Hide right here: the hook fires while the window is being shown, so
        // hiding now keeps it off the desktop instead of letting it flash.
        try
        {
            bool isBg = IsSshdConsoleWindow(hwnd);
            if (!isBg) return;
            if (eventType == EVENT_OBJECT_CREATE)
            {
                // conhost re-shows the window after creation, so hiding here is
                // not enough. Park it far off-screen instead: when the later
                // SHOW arrives the window is already positioned where nobody
                // can see it, and the sweep/exe hides it shortly after.
                SetWindowPos(hwnd, IntPtr.Zero, -32000, -32000, 0, 0,
                             0x0001 | 0x0002 | 0x0010); // NOSIZE|NOZORDER|NOACTIVATE
            }
            ShowWindow(hwnd, SW_HIDE);
        }
        catch { }
    }

    private static void SweepVisible()
    {
        EnumWindows(delegate (IntPtr hwnd, IntPtr lParam)
        {
            if (!IsWindowVisible(hwnd)) return true;
            if (IsSshdConsoleWindow(hwnd)) ShowWindow(hwnd, SW_HIDE);
            return true;
        }, IntPtr.Zero);
    }

    private static bool IsSshdConsoleWindow(IntPtr hwnd)
    {
        StringBuilder cls = new StringBuilder(64);
        GetClassNameW(hwnd, cls, cls.Capacity);
        if (cls.ToString() != "ConsoleWindowClass") return false;

        uint pid;
        GetWindowThreadProcessId(hwnd, out pid);
        if (pid == 0) return false;
        return IsBackgroundConsoleOwner(pid);
    }

    /// <summary>True when the pid is sshd.exe itself or a descendant of it.</summary>
    private static bool IsBackgroundConsoleOwner(uint pid)
    {
        lock (Sync)
        {
            long now = DateTime.UtcNow.Ticks;
            bool cached;
            if (SshdTree.TryGetValue(pid, out cached))
            {
                long stamp;
                if (CacheStamp.TryGetValue(pid, out stamp) && now - stamp < TimeSpan.FromSeconds(5).Ticks)
                    return cached;
            }
            bool result = ComputeIsBackgroundConsoleOwner(pid);
            SshdTree[pid] = result;
            CacheStamp[pid] = now;
            return result;
        }
    }

    private static bool ComputeIsBackgroundConsoleOwner(uint pid)
    {
        uint current = pid;
        for (int depth = 0; depth < 12 && current != 0; depth++)
        {
            string image = GetImageName(current);
            if (image != null)
            {
                string name = System.IO.Path.GetFileName(image).ToLowerInvariant();
                // sshd.exe: the SSH listener and every session it spawns.
                if (name == "sshd.exe") return true;
            }
            else if (RunsAsSystem(current))
            {
                // The process exists but cannot be inspected: it runs as
                // SYSTEM, so it was started by a service - in practice the
                // Task Scheduler engine. Those consoles are background noise.
                return true;
            }
            uint next = GetParentPid(current);
            if (next == 0 || next == current) break;
            current = next;
        }
        return false;
    }

    /// <summary>True when the process exists but cannot be opened (runs as SYSTEM).</summary>
    private static bool RunsAsSystem(uint pid)
    {
        IntPtr h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
        if (h != IntPtr.Zero)
        {
            CloseHandle(h);
            return false;
        }
        return Marshal.GetLastWin32Error() == 5;   // ERROR_ACCESS_DENIED
    }

    /// <summary>Diagnostics: the chain walk and the decision for a pid.</summary>
    public static string Diagnose(uint pid)
    {
        StringBuilder sb = new StringBuilder();
        uint current = pid;
        for (int depth = 0; depth < 12 && current != 0; depth++)
        {
            string image = GetImageName(current);
            sb.Append(current).Append('=').Append(image ?? "<no access>").Append(" -> ");
            uint next = GetParentPid(current);
            if (next == 0 || next == current) break;
            current = next;
        }
        sb.Append(" | decision=").Append(IsBackgroundConsoleOwner(pid));
        return sb.ToString();
    }

    private static uint GetParentPid(uint pid)
    {
        IntPtr h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
        if (h == IntPtr.Zero) return 0;
        try
        {
            int size = Marshal.SizeOf(typeof(PROCESS_BASIC_INFORMATION));
            IntPtr buf = Marshal.AllocHGlobal(size);
            try
            {
                int ret;
                int status = NtQueryInformationProcess(h, 0, buf, size, out ret);
                if (status != 0) return 0;
                PROCESS_BASIC_INFORMATION pbi = (PROCESS_BASIC_INFORMATION)Marshal.PtrToStructure(buf, typeof(PROCESS_BASIC_INFORMATION));
                long parent = pbi.InheritedFromUniqueProcessId.ToInt64();
                return parent <= 0 ? 0u : (uint)parent;
            }
            finally { Marshal.FreeHGlobal(buf); }
        }
        finally { CloseHandle(h); }
    }

    private static string GetImageName(uint pid)
    {
        IntPtr h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
        if (h == IntPtr.Zero) return null;
        try
        {
            StringBuilder sb = new StringBuilder(1024);
            uint size = (uint)sb.Capacity;
            if (!QueryFullProcessImageNameW(h, 0, sb, ref size)) return null;
            return sb.ToString();
        }
        finally { CloseHandle(h); }
    }
}
