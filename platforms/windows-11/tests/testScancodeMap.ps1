# Contract test for platforms/windows-11/keyboard/* and applyElevated.ps1.
# Non-destructive: never writes to the registry or registers scheduled tasks.
# Safe to run under both PowerShell 7 (pwsh) and Windows PowerShell 5.1.
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$winDir = Split-Path -Parent $PSScriptRoot
$keyboardDir = Join-Path $winDir 'keyboard'
$helperPath = Join-Path $keyboardDir 'scancodeMap.ps1'
$applyPath = Join-Path $keyboardDir 'applyScancodeMap.ps1'
$kanataPath = Join-Path $keyboardDir 'installKanata.ps1'
$elevatedPath = Join-Path $winDir 'applyElevated.ps1'
$specPath = Join-Path $keyboardDir 'onishiMap.psd1'

# 1. All keyboard and elevation scripts parse cleanly.
foreach ($file in @($helperPath, $applyPath, $kanataPath, $elevatedPath)) {
    $tokens = $null
    $parseErrors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors.Count -gt 0) {
        throw "Parse failed for ${file}: $($parseErrors[0].Message)"
    }
}

. $helperPath

# 2. Onishi spec is a valid 27-key bijection (25 Onishi keys + F1 <-> CapsLock).
$spec = Import-ScancodeMapSpec -Path $specPath
if ($spec.Mappings.Count -ne 27) {
    throw "Expected 27 Onishi + F1/CapsLock mappings, got $($spec.Mappings.Count)."
}

$fromSet = @{}
$toSet = @{}
foreach ($m in $spec.Mappings) {
    $fromSet[[int]$m.From] = $true
    $toSet[[int]$m.To] = $true
}
foreach ($code in $fromSet.Keys) {
    if (-not $toSet.ContainsKey($code)) {
        throw ("Scancode 0x{0:X4} is in From but missing from To (not a bijection)." -f $code)
    }
}

# Verify F1 (0x003B) <-> CapsLock (0x003A) swap is present for kanata-jis.kbd.
$f1Map = $spec.Mappings | Where-Object { [int]$_.From -eq 0x003B } | Select-Object -First 1
$capsMap = $spec.Mappings | Where-Object { [int]$_.From -eq 0x003A } | Select-Object -First 1
if (-not $f1Map -or [int]$f1Map.To -ne 0x003A) { throw 'Expected F1 (0x003B) -> CapsLock (0x003A).' }
if (-not $capsMap -or [int]$capsMap.To -ne 0x003B) { throw 'Expected CapsLock (0x003A) -> F1 (0x003B).' }

# 3. Binary format matches Windows Scancode Map specification.
# Header (8 bytes) + count (4 bytes, N+1) + N*4 bytes + null terminator (4 bytes)
# For N = 27: 8 + 4 + 27*4 + 4 = 124 bytes.
$bytes = ConvertTo-ScancodeMapBytes -Mappings $spec.Mappings
if ($bytes.Length -ne 124) {
    throw "Expected 124 bytes for 27 mappings, got $($bytes.Length)."
}
if ([BitConverter]::ToUInt32($bytes, 0) -ne 0) { throw 'Version header must be 0.' }
if ([BitConverter]::ToUInt32($bytes, 4) -ne 0) { throw 'Flags header must be 0.' }
if ([BitConverter]::ToUInt32($bytes, 8) -ne 28) { throw 'Entry count must be 28 (27 + null terminator).' }
if ([BitConverter]::ToUInt32($bytes, $bytes.Length - 4) -ne 0) { throw 'Null terminator must be 0.' }

# First entry is W (0x0011) -> L (0x0026): low word = To (0x0026), high word = From (0x0011).
if ([BitConverter]::ToUInt16($bytes, 12) -ne 0x0026) { throw 'First mapping To word must be 0x0026 (L).' }
if ([BitConverter]::ToUInt16($bytes, 14) -ne 0x0011) { throw 'First mapping From word must be 0x0011 (W).' }

# 4. Round-trip encode -> decode -> encode is lossless and byte-identical.
$decoded = @(ConvertFrom-ScancodeMapBytes -Bytes $bytes)
if ($decoded.Count -ne 27) {
    throw "Decoded mapping count mismatch: $($decoded.Count)."
}
$reencoded = ConvertTo-ScancodeMapBytes -Mappings $decoded
if (-not (Compare-ScancodeMapBytes -Actual $bytes -Expected $reencoded)) {
    throw 'Round-trip Scancode Map bytes did not match.'
}

# 5. Byte comparison handles nulls and differences accurately.
if (-not (Compare-ScancodeMapBytes -Actual $null -Expected $null)) { throw 'null == null must be true.' }
if (Compare-ScancodeMapBytes -Actual $null -Expected $bytes) { throw 'null == bytes must be false.' }
$mutated = [byte[]]$bytes.Clone()
$mutated[12] = [byte]($mutated[12] -bxor 0x01)
if (Compare-ScancodeMapBytes -Actual $mutated -Expected $bytes) { throw 'Mutated bytes must not match.' }

# 6. Hex formatting is deterministic.
$hex = Format-ScancodeMapHex -Bytes ([byte[]]@(0x00, 0x00, 0x26, 0x00))
if ($hex -ne '00 00 26 00') { throw "Unexpected hex output: $hex" }

# 7. applyScancodeMap.ps1 dry-run plan executes cleanly without modifying HKLM.
$before = Get-InstalledScancodeMapBytes
$planOut = (& $applyPath -MapPath $specPath *>&1 | Out-String)
if ($LASTEXITCODE -ne 0) {
    throw "applyScancodeMap.ps1 dry-run failed with exit code $LASTEXITCODE`n$planOut"
}
if ($planOut -notmatch 'onishi-base' -or $planOut -notmatch 'Plan only') {
    throw "Unexpected dry-run output:`n$planOut"
}
$after = Get-InstalledScancodeMapBytes
if (-not (Compare-ScancodeMapBytes -Actual $before -Expected $after)) {
    throw 'applyScancodeMap.ps1 modified Scancode Map during dry-run.'
}

# 8. Conflicting mode flags fail closed.
$conflicted = $false
try {
    & $applyPath -Apply -Clear *> $null
}
catch {
    $conflicted = $true
}
if (-not $conflicted) {
    throw 'applyScancodeMap.ps1 must reject conflicting mode flags (-Apply -Clear).'
}

# 9. installKanata.ps1 declares pinned v1.13.0 winIOv2 and kanata-jis.kbd contract.
$kanataText = Get-Content -LiteralPath $kanataPath -Raw
foreach ($marker in @('v1.13.0', 'win/kanata-jis.kbd', 'be1c61386fb6c1f79983bdb630b5e858e5ea9e61', 'PcSetupKanata', '--check')) {
    if (-not $kanataText.Contains($marker)) {
        throw "installKanata.ps1 is missing contract marker: $marker"
    }
}

Write-Host 'Scancode Map & Kanata contract tests passed.'
