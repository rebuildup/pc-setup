# Protection rules for the machine-global mise config target.
#
# The machine-global config (`~/.config/mise/config.toml`) is the file that
# decides which tools every shell on the machine can run. Writing it is the one
# operation on this machine that can take the whole toolchain down, so the
# rules live here, in a file with no side effects, and are exercised directly by
# scripts/toolchain/testMiseConfigTarget.ps1.
#
# Rules:
#
#   * A config that holds content is only overwritten when this repository wrote
#     it (the managed marker). A user's own config is never replaced.
#   * A zero-length config holds no user content. It is the residue of an
#     interrupted write, and refusing to touch it would leave the machine
#     without a machine-global config and without a way to get one back,
#     because every later run would refuse as well. (rebuildup/pc-setup#281)
#   * The write is atomic: the target is replaced as a whole, never truncated
#     in place, so an interrupted run cannot leave a half-written config.
#   * The backup copies made on every content change are bounded, so the
#     config directory cannot grow without limit. (rebuildup/pc-setup#281)

Set-StrictMode -Version Latest

function Get-MiseConfigState {
    <#
    .SYNOPSIS
    Classify the machine-global mise config target.
    .DESCRIPTION
    Returns one of:
      missing   - the file does not exist
      empty     - the file exists and has zero length
      managed   - the file exists, is not empty, and starts with the managed marker
      unmanaged - the file exists, is not empty, and was not written by this repository
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [string]$ManagedMarker
    )

    if (-not (Test-Path -LiteralPath $Path)) { return 'missing' }
    if ((Get-Item -LiteralPath $Path).Length -eq 0) { return 'empty' }

    $firstLine = Get-Content -LiteralPath $Path -TotalCount 1
    if ($firstLine -eq $ManagedMarker) { return 'managed' }
    return 'unmanaged'
}

function Assert-MiseConfigOverwritable {
    <#
    .SYNOPSIS
    Refuse to overwrite a config this repository did not write.
    .DESCRIPTION
    Throws for an unmanaged config. An empty config is accepted: it carries no
    user content and is the only state a machine can still recover from.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [string]$ManagedMarker
    )

    $state = Get-MiseConfigState -Path $Path -ManagedMarker $ManagedMarker
    if ($state -eq 'unmanaged') {
        throw "refusing to overwrite unmanaged mise global config: $Path"
    }
    return $state
}

function Write-MiseConfigAtomic {
    <#
    .SYNOPSIS
    Replace a file with new content without ever truncating it in place.
    .DESCRIPTION
    The content is written to a sibling temporary file first and then moved
    over the target. A reader therefore sees either the previous content or the
    new content, never a partial file. When the target exists it is replaced
    with the atomic NTFS replace operation; the fallback (remove, then move)
    can lose the file for the duration of the move, which the next run repairs
    because a missing config is not an unmanaged config.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [string]$Content
    )

    $tempPath = "$Path.pc-setup-tmp-$PID"
    try {
        [System.IO.File]::WriteAllText($tempPath, $Content, (New-Object System.Text.UTF8Encoding($false)))
        if ([System.IO.File]::Exists($Path)) {
            try {
                [System.IO.File]::Replace($tempPath, $Path, $null, $true)
            }
            catch {
                Remove-Item -LiteralPath $Path -Force
                [System.IO.File]::Move($tempPath, $Path)
            }
        }
        else {
            [System.IO.File]::Move($tempPath, $Path)
        }
    }
    finally {
        Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
    }
}

function Copy-MiseFileAtomic {
    <#
    .SYNOPSIS
    Replace a file with the byte content of another file, atomically.
    .DESCRIPTION
    The lock file is read by `mise install --locked`, so a truncated lock
    breaks every tool it covers. The copy therefore replaces the target as a
    whole instead of writing into it.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Source,

        [Parameter(Mandatory)]
        [string]$Destination
    )

    $tempPath = "$Destination.pc-setup-tmp-$PID"
    try {
        Copy-Item -LiteralPath $Source -Destination $tempPath -Force
        if ([System.IO.File]::Exists($Destination)) {
            try {
                [System.IO.File]::Replace($tempPath, $Destination, $null, $true)
            }
            catch {
                Remove-Item -LiteralPath $Destination -Force
                [System.IO.File]::Move($tempPath, $Destination)
            }
        }
        else {
            [System.IO.File]::Move($tempPath, $Destination)
        }
    }
    finally {
        Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
    }
}

function Remove-StaleMiseConfigBackups {
    <#
    .SYNOPSIS
    Keep only the most recent backup copies of the machine-global config.
    .DESCRIPTION
    Every content change writes a timestamped backup next to the config. The
    backup is the only record of a local edit that the overwrite discarded, so
    the most recent ones are kept and the rest are removed.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [int]$Keep = 5
    )

    $directory = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $directory)) { return @() }

    $pattern = (Split-Path -Leaf $Path) + '.pc-setup-backup-*'
    $backups = @(
        Get-ChildItem -Path $directory -Filter $pattern -File -ErrorAction SilentlyContinue |
            Sort-Object -Property LastWriteTime -Descending
    )
    if ($backups.Count -le $Keep) { return @() }

    $removed = @()
    foreach ($stale in @($backups[$Keep..($backups.Count - 1)])) {
        Remove-Item -LiteralPath $stale.FullName -Force
        $removed += $stale.Name
    }
    return $removed
}
