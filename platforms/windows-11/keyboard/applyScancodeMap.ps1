# Manages the Windows HKLM Keyboard Layout Scancode Map declaratively.
#
#   applyScancodeMap.ps1                  plan: inspect current vs desired, change nothing
#   applyScancodeMap.ps1 -Apply           write desired Scancode Map (elevated, backs up first)
#   applyScancodeMap.ps1 -Clear           remove Scancode Map to restore Windows default (elevated)
#   applyScancodeMap.ps1 -Restore <file>  restore from a backup JSON under %LOCALAPPDATA%\pc-setup
#
# Windows reads Scancode Map at boot; restart Windows after -Apply, -Clear, or -Restore.
[CmdletBinding()]
param(
    [switch]$Apply,
    [switch]$Clear,
    [string]$Restore = '',
    [string]$MapPath = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path (Split-Path -Parent $PSScriptRoot) 'paths\psModulePath.ps1')
Reset-WindowsPowerShellModulePath | Out-Null
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'desktop\appDetection.ps1')
. (Join-Path $PSScriptRoot 'scancodeMap.ps1')

$modeCount = 0
if ($Apply) { $modeCount++ }
if ($Clear) { $modeCount++ }
if ($Restore) { $modeCount++ }
if ($modeCount -gt 1) {
    [Console]::Error.WriteLine('Specify at most one of -Apply, -Clear, or -Restore.')
    exit 1
}

if (-not $MapPath) {
    $MapPath = Join-Path $PSScriptRoot 'onishiMap.psd1'
}

function Assert-Administrator {
    $identity = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not $identity.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        [Console]::Error.WriteLine('HKLM Scancode Map can only be changed from an elevated shell.')
        exit 1
    }
}

function Save-ScancodeMapBackup {
    param([AllowNull()][byte[]]$CurrentBytes)
    $backupDir = Get-PcSetupStateDir
    New-Item -ItemType Directory -Force -Path $backupDir | Out-Null
    $backupFile = Join-Path $backupDir "scancode-map-backup-$(Get-Date -Format 'yyyyMMdd-HHmmss').json"
    $info = Get-ScancodeMapRegistryInfo
    $record = [ordered]@{
        Timestamp    = (Get-Date).ToString('o')
        RegistryPath = "$($info.Hive):\$($info.SubKey)"
        ValueName    = $info.ValueName
        Existed      = ($null -ne $CurrentBytes)
        ByteLength   = if ($null -ne $CurrentBytes) { $CurrentBytes.Length } else { 0 }
        HexBytes     = Format-ScancodeMapHex -Bytes $CurrentBytes
    }
    Set-Content -LiteralPath $backupFile -Value ($record | ConvertTo-Json -Depth 4) -Encoding utf8
    Write-Host "backup  $backupFile"
    return $backupFile
}

$info = Get-ScancodeMapRegistryInfo
$currentBytes = Get-InstalledScancodeMapBytes

if ($Restore) {
    if (-not (Test-Path -LiteralPath $Restore -PathType Leaf)) {
        [Console]::Error.WriteLine("Backup file not found: $Restore")
        exit 1
    }
    $backup = Get-Content -LiteralPath $Restore -Raw -Encoding utf8 | ConvertFrom-Json
    Assert-Administrator
    Save-ScancodeMapBackup -CurrentBytes $currentBytes | Out-Null

    $writeKey = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($info.SubKey, $true)
    if ($null -eq $writeKey) {
        [Console]::Error.WriteLine("Registry key not found: $($info.Hive):\$($info.SubKey)")
        exit 1
    }
    try {
        if ($backup.Existed) {
            $restoreBytes = ConvertFrom-ScancodeMapHex -Hex ([string]$backup.HexBytes)
            $null = ConvertFrom-ScancodeMapBytes -Bytes $restoreBytes
            $writeKey.SetValue($info.ValueName, $restoreBytes, [Microsoft.Win32.RegistryValueKind]::Binary)
            Write-Host "restored $($restoreBytes.Length) bytes from $Restore"
        }
        else {
            $writeKey.DeleteValue($info.ValueName, $false)
            Write-Host "restored absent state (removed '$($info.ValueName)') from $Restore"
        }
    }
    finally {
        $writeKey.Close()
    }
    Write-Host 'restart Windows for the restored keyboard layout to take effect.'
    exit 0
}

if ($Clear) {
    if ($null -eq $currentBytes) {
        Write-Host "ok      '$($info.ValueName)' is already absent"
        exit 0
    }
    Assert-Administrator
    Save-ScancodeMapBackup -CurrentBytes $currentBytes | Out-Null

    $writeKey = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($info.SubKey, $true)
    if ($null -eq $writeKey) {
        [Console]::Error.WriteLine("Registry key not found: $($info.Hive):\$($info.SubKey)")
        exit 1
    }
    try {
        $writeKey.DeleteValue($info.ValueName, $false)
    }
    finally {
        $writeKey.Close()
    }
    Write-Host "cleared '$($info.ValueName)'; restart Windows to return to the default layout."
    exit 0
}

$spec = Import-ScancodeMapSpec -Path $MapPath
$desiredBytes = ConvertTo-ScancodeMapBytes -Mappings $spec.Mappings

Write-Host "spec    $($spec.Name) ($($spec.Mappings.Count) mappings, $($desiredBytes.Length) bytes) from $MapPath"
if ($null -eq $currentBytes) {
    Write-Host "current absent ($($info.Hive):\$($info.SubKey)\$($info.ValueName))"
}
else {
    Write-Host "current present ($($currentBytes.Length) bytes)"
}

if (Compare-ScancodeMapBytes -Actual $currentBytes -Expected $desiredBytes) {
    Write-Host "ok      Scancode Map already matches $($spec.Name)"
    exit 0
}

Write-Host "plan    write $($desiredBytes.Length) bytes ($($spec.Mappings.Count) mappings) to $($info.Hive):\$($info.SubKey)\$($info.ValueName)"
if (-not $Apply) {
    Write-Host 'plan only; re-run elevated with -Apply to write it (reboot required afterwards).'
    exit 0
}

Assert-Administrator
Save-ScancodeMapBackup -CurrentBytes $currentBytes | Out-Null

$writeKey = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($info.SubKey, $true)
if ($null -eq $writeKey) {
    [Console]::Error.WriteLine("Registry key not found: $($info.Hive):\$($info.SubKey)")
    exit 1
}
try {
    $writeKey.SetValue($info.ValueName, $desiredBytes, [Microsoft.Win32.RegistryValueKind]::Binary)
}
finally {
    $writeKey.Close()
}
Write-Host "applied $($spec.Name) ($($spec.Mappings.Count) mappings); restart Windows for the layout to take effect."
