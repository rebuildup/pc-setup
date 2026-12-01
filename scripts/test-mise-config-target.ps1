Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'mise-config-target.ps1')

$marker = '# Managed by rebuildup/pc-setup.'
$root = Join-Path ([System.IO.Path]::GetTempPath()) "pc-setup-config-target-$([guid]::NewGuid())"
New-Item -ItemType Directory -Force -Path $root | Out-Null

try {
    $target = Join-Path $root 'config.toml'

    # A missing config is the normal fresh-machine state.
    if ((Get-MiseConfigState -Path $target -ManagedMarker $marker) -ne 'missing') {
        throw 'a missing config must be reported as missing'
    }
    Write-Host 'ok      missing config detected'

    # A zero-length config is the residue of an interrupted write. It must be
    # adoptable, otherwise the machine can never recover (pc-setup#281).
    [System.IO.File]::WriteAllText($target, '')
    if ((Get-MiseConfigState -Path $target -ManagedMarker $marker) -ne 'empty') {
        throw 'a zero-length config must be reported as empty'
    }
    $state = Assert-MiseConfigOverwritable -Path $target -ManagedMarker $marker
    if ($state -ne 'empty') {
        throw "an empty config must be adoptable, got: $state"
    }
    Write-Host 'ok      empty config is adoptable'

    # A config this repository wrote is overwritten.
    [System.IO.File]::WriteAllText($target, "$marker`nvalue = 1`n")
    if ((Get-MiseConfigState -Path $target -ManagedMarker $marker) -ne 'managed') {
        throw 'a config with the managed marker must be reported as managed'
    }
    Assert-MiseConfigOverwritable -Path $target -ManagedMarker $marker | Out-Null
    Write-Host 'ok      managed config is overwritable'

    # A config the user wrote is never replaced.
    [System.IO.File]::WriteAllText($target, "# user config`nvalue = 2`n")
    if ((Get-MiseConfigState -Path $target -ManagedMarker $marker) -ne 'unmanaged') {
        throw 'a config without the managed marker must be reported as unmanaged'
    }
    $refused = $false
    try {
        Assert-MiseConfigOverwritable -Path $target -ManagedMarker $marker | Out-Null
    }
    catch {
        $refused = $true
    }
    if (-not $refused) {
        throw 'an unmanaged config must be refused'
    }
    if ([System.IO.File]::ReadAllText($target) -notmatch 'user config') {
        throw 'the refused config was modified'
    }
    Write-Host 'ok      unmanaged config is refused and left untouched'

    # The write replaces the target as a whole: no leftover temporary file,
    # and the content is exactly what was requested.
    Write-MiseConfigAtomic -Path $target -Content "$marker`nvalue = 3`n"
    if ([System.IO.File]::ReadAllText($target) -ne "$marker`nvalue = 3`n") {
        throw 'atomic write did not produce the requested content'
    }
    $leftovers = @(Get-ChildItem -Path $root -Filter '*.pc-setup-tmp-*' -File -ErrorAction SilentlyContinue)
    if ($leftovers.Count -ne 0) {
        throw "atomic write left temporary files: $($leftovers.Name -join ', ')"
    }
    Write-Host 'ok      atomic write replaces the target and leaves no temporary file'

    # An atomic write over a missing target creates it.
    $fresh = Join-Path $root 'fresh.toml'
    Write-MiseConfigAtomic -Path $fresh -Content "$marker`nfresh`n"
    if (-not [System.IO.File]::Exists($fresh)) {
        throw 'atomic write did not create a missing target'
    }
    Write-Host 'ok      atomic write creates a missing target'

    # The atomic copy behaves the same way for the lock.
    $source = Join-Path $root 'source.lock'
    [System.IO.File]::WriteAllText($source, "lockfile_version = 3`n")
    $lockTarget = Join-Path $root 'mise.lock'
    Copy-MiseFileAtomic -Source $source -Destination $lockTarget
    if ([System.IO.File]::ReadAllText($lockTarget) -ne "lockfile_version = 3`n") {
        throw 'atomic copy did not produce the requested content'
    }
    Copy-MiseFileAtomic -Source $source -Destination $lockTarget
    Write-Host 'ok      atomic copy replaces an existing target'

    # Backups are bounded: the newest ones are kept, the rest are removed.
    $backupDir = Join-Path $root 'backups'
    New-Item -ItemType Directory -Force -Path $backupDir | Out-Null
    $backupTarget = Join-Path $backupDir 'config.toml'
    for ($i = 0; $i -lt 9; $i++) {
        $backup = "$backupTarget.pc-setup-backup-2026010$('{0:d2}' -f $i)-000000"
        [System.IO.File]::WriteAllText($backup, "backup $i")
        (Get-Item -LiteralPath $backup).LastWriteTime = (Get-Date).AddMinutes(-$i)
    }
    $removed = Remove-StaleMiseConfigBackups -Path $backupTarget -Keep 3
    $remaining = @(Get-ChildItem -Path $backupDir -Filter 'config.toml.pc-setup-backup-*' -File)
    if ($remaining.Count -ne 3) {
        throw "expected 3 backups to remain, got $($remaining.Count)"
    }
    if ($removed.Count -ne 6) {
        throw "expected 6 backups to be pruned, got $($removed.Count)"
    }
    $newest = ($remaining | Sort-Object -Property LastWriteTime -Descending | Select-Object -First 1).Name
    if ($newest -notmatch '2026010[01]') {
        throw "the newest backup was not kept: $newest"
    }
    Write-Host 'ok      backups are bounded and the newest ones survive'
}
finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host 'ok      mise config target rules verified'
