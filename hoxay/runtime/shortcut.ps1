# Shared Start Menu shortcut management for the stable hoxay app.
# Dot-source this file; it defines Set-/Test-HoxayShortcut only.

$script:HoxayShortcutPath = Join-Path $env:APPDATA "Microsoft\Windows\Start Menu\Programs\hoxay.lnk"

# The pre-rename component created a herdr-t3.lnk. The product owns exactly
# one Start Menu entry, so the legacy shortcut is removed when the managed
# executable changes.
$script:LegacyHoxayShortcutPath = Join-Path $env:APPDATA "Microsoft\Windows\Start Menu\Programs\herdr-t3.lnk"

function Set-HoxayShortcut {
    param([Parameter(Mandatory = $true)][string]$ExePath)
    if (-not (Test-Path -LiteralPath $ExePath)) { throw "shortcut target missing: $ExePath" }
    $shell = New-Object -ComObject WScript.Shell
    $shortcut = $shell.CreateShortcut($script:HoxayShortcutPath)
    $shortcut.TargetPath = $ExePath
    $shortcut.WorkingDirectory = Split-Path -Parent $ExePath
    $shortcut.Description = "hoxay $([char]0x2014) Herdr desktop client"
    $icon = Join-Path (Split-Path -Parent $ExePath) (Split-Path -Leaf $ExePath)
    if (Test-Path -LiteralPath $icon) { $shortcut.IconLocation = "$icon,0" }
    $shortcut.Save()
}

function Get-HoxayShortcutTarget {
    if (-not (Test-Path -LiteralPath $script:HoxayShortcutPath)) { return $null }
    $shell = New-Object -ComObject WScript.Shell
    return $shell.CreateShortcut($script:HoxayShortcutPath).TargetPath
}

# Remove the pre-rename Start Menu entry once another executable is
# selected. The entry is component-managed state, not user data.
function Remove-LegacyHoxayShortcut {
    param([Parameter(Mandatory = $true)][string]$ExePath)
    if (-not (Test-Path -LiteralPath $script:LegacyHoxayShortcutPath)) { return }
    $shell = New-Object -ComObject WScript.Shell
    $legacyTarget = $shell.CreateShortcut($script:LegacyHoxayShortcutPath).TargetPath
    if ($legacyTarget -and ($legacyTarget -eq $ExePath)) { return }
    Remove-Item -LiteralPath $script:LegacyHoxayShortcutPath -Force
    Write-Host "[hoxay] removed legacy Start Menu entry: $($script:LegacyHoxayShortcutPath)"
}
