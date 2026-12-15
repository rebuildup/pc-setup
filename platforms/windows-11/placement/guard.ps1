#Requires -Version 5.1
<#
.SYNOPSIS
  Admission check for managed storage placement (pc-setup#542 / ADR-0039).

.DESCRIPTION
  Verifies that a target path lives on eligible fixed internal storage and
  that the volume keeps the ADR-0035 headroom after the planned placement.
  Refuses removable/portable volumes, missing volumes, UNC paths, and paths
  that reach an ineligible volume indirectly through junctions/symlinks.

  Eligibility is decided from the physical device (drive type + disk bus
  type), never from the drive letter: the portable SSD stays rejected even
  if it is reconnected under a different letter.

.EXAMPLE
  .\placement/guard.ps1 -Path D:\work\vm -NeedGiB 45
  .\placement/guard.ps1 -Path 'C:\Users\rebui\work\fixture' -NeedGiB 45 -ReserveGiB 20
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)]
  [string]$Path,

  # Space the placement is expected to consume, in GiB.
  [double]$NeedGiB = 0,

  # Free space that must remain on the volume after placement, in GiB.
  # Defaults to the ADR-0035 device-windows C: floor (20 GiB).
  [double]$ReserveGiB = 20,

  # Capacity check only; still enforces volume eligibility.
  [switch]$NoCapacityCheck
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:EligibleBusTypes = @('NVMe', 'RAID', 'SATA', 'SAS')
$script:MaxReparseHops = 8

function Write-Verdict {
  param([bool]$Ok, [string]$Reason)
  if ($Ok) { Write-Host "placement-guard: OK - $Reason" }
  else { Write-Host "placement-guard: REFUSED - $Reason" }
  if (-not $Ok) { exit 1 }
}

function ConvertTo-WindowsPath {
  param([string]$P)
  # Accept Git-Bash style /d/work/vm in addition to native paths.
  if ($P -match '^/([a-zA-Z])/(.*)$') { return "${($Matches[1].ToUpper())}:\$($Matches[2] -replace '/', '\')" }
  return $P
}

function Get-PathRoot {
  param([string]$P)
  $full = [System.IO.Path]::GetFullPath($P)
  return [System.IO.Path]::GetPathRoot($full)
}

function Resolve-ReparsePoints {
  <#
    Returns the path with every junction/symlink ancestor replaced by its
    target. Throws when resolution does not converge.
  #>
  param([string]$P)
  $cur = $P
  for ($hop = 0; $hop -lt $script:MaxReparseHops; $hop++) {
    # Longest existing prefix of $cur.
    $probe = $cur
    while ($probe -and -not (Test-Path -LiteralPath $probe)) {
      $parent = Split-Path $probe -Parent
      if ($parent -eq $probe) { break }
      $probe = $parent
    }
    if (-not $probe) { return $cur }   # nothing exists; nothing to resolve through

    # Walk $probe and its ancestors looking for a reparse point.
    $chain = @()
    $q = $probe
    while ($q) { $chain += $q; $parent = Split-Path $q -Parent; if ($parent -eq $q) { break }; $q = $parent }

    $resolved = $false
    foreach ($ancestor in $chain) {
      $item = Get-Item -LiteralPath $ancestor -Force -ErrorAction SilentlyContinue
      if (-not $item) { continue }
      if (-not ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) { continue }
      $target = $item.Target
      if (-not $target) { continue }
      if ($target -is [array]) { $target = $target[0] }
      $target = [string]$target -replace '^\\\?\?\\', '' -replace '^\\\.\\', ''
      if (-not [System.IO.Path]::IsPathRooted($target)) {
        $target = Join-Path (Split-Path $ancestor -Parent) $target
      }
      $remainder = $cur.Substring($ancestor.Length).TrimStart('\')
      $cur = if ($remainder) { Join-Path $target $remainder } else { $target }
      $resolved = $true
      break
    }
    if (-not $resolved) { return $cur }
  }
  throw "placement-guard: reparse resolution did not converge for '$P'"
}

function Get-VolumeForRoot {
  param([string]$Root)
  $drive = ([System.IO.Path]::GetPathRoot($Root)).TrimEnd('\')
  if ($drive -notmatch '^[A-Za-z]:$') { return $null }
  return Get-Volume -DriveLetter $drive.TrimEnd(':') -ErrorAction SilentlyContinue
}

function Get-PhysicalDiskForVolume {
  param([object]$Volume)
  $partition = Get-Partition -DriveLetter $Volume.DriveLetter -ErrorAction SilentlyContinue |
    Select-Object -First 1
  if (-not $partition) { return $null }
  $diskNumber = $partition.DiskNumber
  if ($null -eq $diskNumber) { return $null }
  return Get-PhysicalDisk -DeviceNumber $diskNumber -ErrorAction SilentlyContinue |
    Select-Object -First 1
}

# --- main -----------------------------------------------------------------

$winPath = ConvertTo-WindowsPath $Path
if ($winPath -match '^[\\/]{2}') {
  Write-Verdict $false "UNC/network paths are not eligible managed storage: $winPath"
}

$root = Get-PathRoot $winPath
$vol = Get-VolumeForRoot $root
if (-not $vol) {
  Write-Verdict $false "no mounted volume for '$root' (drive absent or not mounted); cannot verify eligibility of '$winPath'"
}

$resolved = Resolve-ReparsePoints $winPath
$resolvedRoot = Get-PathRoot $resolved
$rvol = Get-VolumeForRoot $resolvedRoot
if (-not $rvol) {
  Write-Verdict $false "reparse-resolved path '$resolved' has no mounted volume; cannot verify eligibility"
}
if ($rvol.DriveLetter -ne $vol.DriveLetter) {
  Write-Verdict $false "path resolves across volumes ('$root' -> '$resolvedRoot'); indirect placement onto another volume is refused"
}

if ($rvol.DriveType -ne 'Fixed') {
  Write-Verdict $false "volume $($rvol.DriveLetter): is DriveType='$($rvol.DriveType)' (expected Fixed); removable/optical media is not eligible"
}

$disk = Get-PhysicalDiskForVolume $rvol
if (-not $disk) {
  Write-Verdict $false "volume $($rvol.DriveLetter): cannot resolve backing physical disk"
}
if ($script:EligibleBusTypes -notcontains $disk.BusType) {
  Write-Verdict $false "volume $($rvol.DriveLetter): backing disk bus type '$($disk.BusType)' is not internal fixed storage (allowed: $($script:EligibleBusTypes -join ', ')); portable/USB-attached media is refused regardless of drive letter"
}

$freeGiB = [math]::Round($rvol.SizeRemaining / 1GB, 1)
if (-not $NoCapacityCheck) {
  $requiredFreeGiB = $ReserveGiB + $NeedGiB
  if ($rvol.SizeRemaining -lt ($requiredFreeGiB * 1GB)) {
    Write-Verdict $false "volume $($rvol.DriveLetter): $freeGiB GiB free, need $([math]::Round($requiredFreeGiB,1)) GiB ($NeedGiB GiB placement + $ReserveGiB GiB reserve per ADR-0035)"
  }
}

Write-Verdict $true "volume $($rvol.DriveLetter): ($($rvol.FileSystemLabel)) $($disk.BusType)/$($disk.MediaType), $freeGiB GiB free; path '$resolved' eligible"
exit 0
