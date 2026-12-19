# Shared helpers for Windows HKLM Keyboard Layout Scancode Map (REG_BINARY).
# Dot-source this file; it defines functions only and has no side effects.
#
# Binary layout documented by Microsoft (Keyboard and mouse class drivers):
#   Bytes 0..3   : Version (0x00000000)
#   Bytes 4..7   : Flags   (0x00000000)
#   Bytes 8..11  : Entry count including null terminator (UInt32 little-endian)
#   Bytes 12..   : Entries of 4 bytes each: [ToLow, ToHigh, FromLow, FromHigh]
#   Last 4 bytes : Null terminator (0x00000000)

$script:ScancodeMapSubKey = 'SYSTEM\CurrentControlSet\Control\Keyboard Layout'
$script:ScancodeMapValueName = 'Scancode Map'

function Get-ScancodeMapRegistryInfo {
    [PSCustomObject]@{
        Hive      = 'HKLM'
        SubKey    = $script:ScancodeMapSubKey
        ValueName = $script:ScancodeMapValueName
    }
}

function Import-ScancodeMapSpec {
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Scancode map spec not found: $Path"
    }

    $spec = Import-PowerShellDataFile -LiteralPath $Path
    if (-not ($spec -is [hashtable]) -or -not $spec.ContainsKey('Mappings')) {
        throw "Scancode map spec missing Mappings key: $Path"
    }

    $mappings = @($spec.Mappings)
    if ($mappings.Count -eq 0) {
        throw "Scancode map spec has no mappings: $Path"
    }

    $seenFrom = @{}
    foreach ($entry in $mappings) {
        if (-not ($entry -is [hashtable]) -or -not $entry.ContainsKey('From') -or -not $entry.ContainsKey('To')) {
            throw "Each scancode mapping must define From and To."
        }
        $from = [int]$entry.From
        $to = [int]$entry.To
        if ($from -le 0 -or $from -gt 0xFFFF) {
            throw ("Invalid From scancode: 0x{0:X}" -f $from)
        }
        if ($to -lt 0 -or $to -gt 0xFFFF) {
            throw ("Invalid To scancode: 0x{0:X}" -f $to)
        }
        if ($seenFrom.ContainsKey($from)) {
            throw ("Duplicate From scancode in spec: 0x{0:X4}" -f $from)
        }
        $seenFrom[$from] = $true
    }

    return [PSCustomObject]@{
        Name        = if ($spec.ContainsKey('Name')) { [string]$spec.Name } else { [IO.Path]::GetFileNameWithoutExtension($Path) }
        Description = if ($spec.ContainsKey('Description')) { [string]$spec.Description } else { '' }
        Mappings    = $mappings
    }
}

function ConvertTo-ScancodeMapBytes {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]]$Mappings
    )

    $list = @($Mappings)
    $entryCount = [uint32]($list.Count + 1)
    $totalLength = 12 + ($entryCount * 4)
    $bytes = New-Object 'byte[]' $totalLength

    # Header version (0..3) and flags (4..7) remain 0x00.
    $countBytes = [BitConverter]::GetBytes($entryCount)
    [Array]::Copy($countBytes, 0, $bytes, 8, 4)

    $offset = 12
    foreach ($entry in $list) {
        $to = [uint16]$entry.To
        $from = [uint16]$entry.From
        $bytes[$offset]     = [byte]($to -band 0xFF)
        $bytes[$offset + 1] = [byte](($to -shr 8) -band 0xFF)
        $bytes[$offset + 2] = [byte]($from -band 0xFF)
        $bytes[$offset + 3] = [byte](($from -shr 8) -band 0xFF)
        $offset += 4
    }

    # Final 4 bytes remain 0x00 (null terminator).
    return ,$bytes
}

function ConvertFrom-ScancodeMapBytes {
    param(
        [Parameter(Mandatory)]
        [byte[]]$Bytes
    )

    if ($Bytes.Length -lt 16 -or ($Bytes.Length % 4) -ne 0) {
        throw "Invalid Scancode Map byte length: $($Bytes.Length)"
    }

    $version = [BitConverter]::ToUInt32($Bytes, 0)
    $flags = [BitConverter]::ToUInt32($Bytes, 4)
    $entryCount = [BitConverter]::ToUInt32($Bytes, 8)
    $expectedLength = 12 + ([int]$entryCount * 4)
    if ($entryCount -lt 1 -or $Bytes.Length -ne $expectedLength) {
        throw "Scancode Map entry count ($entryCount) does not match byte length ($($Bytes.Length))."
    }

    $terminator = [BitConverter]::ToUInt32($Bytes, $Bytes.Length - 4)
    if ($terminator -ne 0) {
        throw 'Scancode Map is missing its 4-byte null terminator.'
    }

    $mappings = @()
    $mappingCount = [int]$entryCount - 1
    for ($i = 0; $i -lt $mappingCount; $i++) {
        $offset = 12 + ($i * 4)
        $to = [uint16]($Bytes[$offset] -bor ($Bytes[$offset + 1] -shl 8))
        $from = [uint16]($Bytes[$offset + 2] -bor ($Bytes[$offset + 3] -shl 8))
        $mappings += @{ From = $from; To = $to }
    }

    return [PSCustomObject]@{
        Version    = $version
        Flags      = $flags
        EntryCount = $entryCount
        Mappings   = $mappings
    }
}

function Compare-ScancodeMapBytes {
    param(
        [AllowNull()][byte[]]$Actual,
        [AllowNull()][byte[]]$Expected
    )

    if ($null -eq $Actual -and $null -eq $Expected) { return $true }
    if ($null -eq $Actual -or $null -eq $Expected) { return $false }
    if ($Actual.Length -ne $Expected.Length) { return $false }
    for ($i = 0; $i -lt $Actual.Length; $i++) {
        if ($Actual[$i] -ne $Expected[$i]) { return $false }
    }
    return $true
}

function Format-ScancodeMapHex {
    param([AllowNull()][byte[]]$Bytes)
    if ($null -eq $Bytes -or $Bytes.Length -eq 0) { return '' }
    return ([BitConverter]::ToString($Bytes))
}

function ConvertFrom-ScancodeMapHex {
    param([Parameter(Mandatory)][string]$Hex)
    $parts = @($Hex.Trim() -split '[-:\s]+' | Where-Object { $_ -ne '' })
    if ($parts.Count -eq 0) {
        throw 'Hex byte string is empty.'
    }
    $bytes = New-Object 'byte[]' $parts.Count
    for ($i = 0; $i -lt $parts.Count; $i++) {
        $bytes[$i] = [Convert]::ToByte($parts[$i], 16)
    }
    return ,$bytes
}

function Get-InstalledScancodeMapBytes {
    $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($script:ScancodeMapSubKey, $false)
    if ($null -eq $key) { return $null }
    try {
        $raw = $key.GetValue($script:ScancodeMapValueName, $null)
        if ($null -eq $raw) { return $null }
        if ($raw -is [byte[]]) { return ,$raw }
        return ,([byte[]]$raw)
    }
    finally {
        $key.Close()
    }
}
