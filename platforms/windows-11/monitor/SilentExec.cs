// GUI-subsystem process launcher for Windows Scheduled Tasks (pc-setup#520).
// Compiled with: csc.exe /nologo /target:winexe /out:SilentExec.exe SilentExec.cs
//
// Because this binary uses the Windows GUI subsystem, Task Scheduler never
// allocates a Session-1 console window when launching it. It then spawns the
// target command line via CreateProcessW with CREATE_NO_WINDOW (0x08000000),
// preventing console creation even for powershell.exe -NoProfile / cmd.exe.
using System;
using System.Runtime.InteropServices;
using System.Text;

public static class SilentExec
{
    private const uint CREATE_NO_WINDOW = 0x08000000;
    private const uint INFINITE = 0xFFFFFFFF;

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr GetCommandLineW();

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CreateProcessW(
        string lpApplicationName,
        StringBuilder lpCommandLine,
        IntPtr lpProcessAttributes,
        IntPtr lpThreadAttributes,
        bool bInheritHandles,
        uint dwCreationFlags,
        IntPtr lpEnvironment,
        string lpCurrentDirectory,
        ref STARTUPINFO lpStartupInfo,
        out PROCESS_INFORMATION lpProcessInformation);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern uint WaitForSingleObject(IntPtr hHandle, uint dwMilliseconds);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetExitCodeProcess(IntPtr hProcess, out uint lpExitCode);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr hObject);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct STARTUPINFO
    {
        public int cb;
        public string lpReserved;
        public string lpDesktop;
        public string lpTitle;
        public int dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute, dwFlags;
        public short wShowWindow, cbReserved2;
        public IntPtr lpReserved2, hStdInput, hStdOutput, hStdError;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct PROCESS_INFORMATION
    {
        public IntPtr hProcess;
        public IntPtr hThread;
        public int dwProcessId;
        public int dwThreadId;
    }

    private static string ExtractChildCommandLine(string full)
    {
        if (string.IsNullOrEmpty(full)) return string.Empty;
        int i = 0;
        int n = full.Length;
        while (i < n && char.IsWhiteSpace(full[i])) i++;
        if (i < n && full[i] == '"')
        {
            i++;
            while (i < n && full[i] != '"') i++;
            if (i < n && full[i] == '"') i++;
        }
        else
        {
            while (i < n && !char.IsWhiteSpace(full[i])) i++;
        }
        while (i < n && char.IsWhiteSpace(full[i])) i++;
        return i < n ? full.Substring(i) : string.Empty;
    }

    public static int Main()
    {
        string raw = Marshal.PtrToStringUni(GetCommandLineW());
        string childCmd = ExtractChildCommandLine(raw);
        if (string.IsNullOrWhiteSpace(childCmd)) return 2;

        var si = new STARTUPINFO();
        si.cb = Marshal.SizeOf(typeof(STARTUPINFO));
        PROCESS_INFORMATION pi;
        bool ok = CreateProcessW(
            null,
            new StringBuilder(childCmd),
            IntPtr.Zero,
            IntPtr.Zero,
            false,
            CREATE_NO_WINDOW,
            IntPtr.Zero,
            null,
            ref si,
            out pi);
        if (!ok) return 1;

        CloseHandle(pi.hThread);
        WaitForSingleObject(pi.hProcess, INFINITE);
        uint code = 1;
        GetExitCodeProcess(pi.hProcess, out code);
        CloseHandle(pi.hProcess);
        return (int)code;
    }
}
