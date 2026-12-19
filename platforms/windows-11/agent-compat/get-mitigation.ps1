# get-mitigation.ps1 — report this process's Redirection Trust mitigation
# and optionally test read-through of a path (Issue #536 probe).
#
# Usage:
#   powershell -NoProfile -File get-mitigation.ps1 [-TestPath <path>]
#
# Exit code: 0 always (diagnostic tool). Read-through result is in the output.
# Windows PowerShell 5.1 compatible.
[CmdletBinding()]
param(
    [string]$TestPath = ''
)

$ErrorActionPreference = 'Continue'

$m = Get-ProcessMitigation -Id $PID -ErrorAction SilentlyContinue
$rt = 'unknown'
if ($m) {
    $s = $m | Out-String
    if ($s -match '(?s)Redirection Trust:.*?Enforce\s*:\s*(\w+)') { $rt = $Matches[1] }
}

$proc = Get-CimInstance Win32_Process -Filter "ProcessId=$PID" -ErrorAction SilentlyContinue
$parent = $null
if ($proc -and $proc.ParentProcessId) {
    $pp = Get-CimInstance Win32_Process -Filter "ProcessId=$($proc.ParentProcessId)" -ErrorAction SilentlyContinue
    if ($pp) { $parent = "$($pp.Name)($($pp.ProcessId))" }
}

[pscustomobject]@{
    Pid        = $PID
    Name       = $proc.Name
    Parent     = $parent
    RedirectionTrust = $rt
} | Format-List

if ($TestPath) {
    $resolved = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($TestPath)
    $item = Get-Item -LiteralPath $resolved -Force -ErrorAction SilentlyContinue
    $linkType = if ($item) { $item.LinkType } else { 'missing' }
    $readOk = $false
    $readErr = ''
    try {
        if ($item -and -not $item.PSIsContainer) {
            $null = Get-Content -LiteralPath $resolved -TotalCount 1 -ErrorAction Stop
            $readOk = $true
        } elseif ($item -and $item.PSIsContainer) {
            $probe = Join-Path $resolved ([System.IO.Path]::GetRandomFileName())
            # directory traversal test: list one level
            $null = Get-ChildItem -LiteralPath $resolved -Force -ErrorAction Stop | Select-Object -First 1
            $readOk = $true
        }
    } catch {
        $readErr = $_.Exception.Message
    }
    [pscustomobject]@{
        TestPath  = $TestPath
        LinkType  = $linkType
        ReadOk    = $readOk
        ReadError = $readErr
    } | Format-List
}
