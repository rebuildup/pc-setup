using System;
using System.Runtime.InteropServices;

class ConPtyTest
{
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern int CreatePseudoConsole(COORD size, IntPtr hInput, IntPtr hOutput, uint flags, out IntPtr hPC);

    [DllImport("kernel32.dll")]
    static extern void ClosePseudoConsole(IntPtr hPC);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool CreatePipe(out IntPtr hRead, out IntPtr hWrite, ref SECURITY_ATTRIBUTES sa, uint size);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetHandleInformation(IntPtr h, uint mask, uint flags);

    [StructLayout(LayoutKind.Sequential)]
    struct COORD { public short X; public short Y; }

    [StructLayout(LayoutKind.Sequential)]
    struct SECURITY_ATTRIBUTES { public int nLength; public IntPtr lpSecurityDescriptor; public int bInheritHandle; }

    static int Main()
    {
        Console.WriteLine("SESSIONID=" + System.Diagnostics.Process.GetCurrentProcess().SessionId);
        var sa = new SECURITY_ATTRIBUTES { nLength = Marshal.SizeOf(typeof(SECURITY_ATTRIBUTES)), lpSecurityDescriptor = IntPtr.Zero, bInheritHandle = 1 };
        IntPtr hinR, hinW, houtR, houtW;
        if (!CreatePipe(out hinR, out hinW, ref sa, 0)) { Console.WriteLine("pipe1 fail " + Marshal.GetLastWin32Error()); return 3; }
        if (!CreatePipe(out houtR, out houtW, ref sa, 0)) { Console.WriteLine("pipe2 fail " + Marshal.GetLastWin32Error()); return 3; }
        SetHandleInformation(hinR, 1, 0);
        SetHandleInformation(houtW, 1, 0);
        IntPtr hPC;
        int hr = CreatePseudoConsole(new COORD { X = 120, Y = 30 }, hinW, houtR, 0, out hPC);
        Console.WriteLine("CreatePseudoConsole hr=0x" + hr.ToString("X8") + " hPC=" + hPC + " err=" + Marshal.GetLastWin32Error());
        if (hr != 0) return 2;
        ClosePseudoConsole(hPC);
        Console.WriteLine("ConPTY alloc+close OK");
        return 0;
    }
}
