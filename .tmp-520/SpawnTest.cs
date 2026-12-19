using System;
using System.Runtime.InteropServices;

class SpawnTest
{
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct SI
    {
        public int cb;
        public string lpReserved, lpDesktop, lpTitle;
        public int dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute, dwFlags;
        public short wShowWindow, cbReserved2;
        public IntPtr lpReserved2, hStdInput, hStdOutput, hStdError;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct PI { public IntPtr hProcess, hThread; public int dwProcessId, dwThreadId; }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CreateProcessW(string app, string cmd, IntPtr pa, IntPtr ta, bool inh, uint flags, IntPtr env, string cwd, ref SI si, out PI pi);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);

    static void T(string app, string cmd, uint flags)
    {
        var si = new SI { cb = Marshal.SizeOf(typeof(SI)) };
        PI pi;
        bool ok = CreateProcessW(app, cmd, IntPtr.Zero, IntPtr.Zero, false, flags, IntPtr.Zero, null, ref si, out pi);
        Console.WriteLine("app=[{0}] flags=0x{1:X} ok={2} err={3} pid={4}", app ?? "-", flags, ok, Marshal.GetLastWin32Error(), pi.dwProcessId);
        if (ok) { CloseHandle(pi.hProcess); CloseHandle(pi.hThread); }
    }

    static int Main()
    {
        Console.WriteLine("SESSIONID=" + System.Diagnostics.Process.GetCurrentProcess().SessionId);
        T(null, "cmd.exe /c ping -n 2 127.0.0.1 >nul", 0);
        T(null, "cmd.exe /c ping -n 2 127.0.0.1 >nul", 0x10); // CREATE_NEW_CONSOLE
        T(@"C:\Windows\System32\cmd.exe", @"""C:\Windows\System32\cmd.exe"" /c ping -n 2 127.0.0.1 >nul", 0x10);
        return 0;
    }
}
