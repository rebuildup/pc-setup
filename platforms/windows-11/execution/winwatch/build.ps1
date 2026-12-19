# Build WinWatch.exe with the .NET Framework csc.exe (no NuGet, no VS):
#   C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe -nologo -target:winexe -out:WinWatch.exe WinWatch.cs
# winexe => no console is ever allocated, so building/running it cannot
# itself create a desktop window. Run it detached (WMI Win32_Process.Create
# or a non-interactive launcher) so it survives the launching shell.
