Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path
$keyboardDir = Join-Path $repo 'platforms\windows-11\keyboard'

# 1. Verify all keyboard PowerShell scripts parse cleanly in this runtime (both pwsh and Windows PowerShell 5.1).
Get-ChildItem -LiteralPath $keyboardDir -Filter '*.ps1' | ForEach-Object {
    $tokens = $null
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($_.FullName, [ref]$tokens, [ref]$errors)
    if ($errors.Count -gt 0) {
        throw "Parse errors in $($_.Name): $($errors -join '; ')"
    }
}

. (Join-Path $repo 'platforms\windows-11\paths\psModulePath.ps1')
Reset-WindowsPowerShellModulePath | Out-Null
. (Join-Path $keyboardDir 'scancodeMap.ps1')

$mapPath = Join-Path $keyboardDir 'onishiMap.psd1'
$spec = Import-ScancodeMapSpec -Path $mapPath

# 2. Verify Onishi 25-key bijection.
if ($spec.Mappings.Count -ne 25) {
    throw "Expected 25 Onishi mappings, got $($spec.Mappings.Count)"
}
$fromCodes = @($spec.Mappings | ForEach-Object { [int]$_.From } | Sort-Object -Unique)
$toCodes = @($spec.Mappings | ForEach-Object { [int]$_.To } | Sort-Object -Unique)
if ($fromCodes.Count -ne 25 -or $toCodes.Count -ne 25) {
    throw 'Onishi mapping must have 25 unique From and 25 unique To scancodes.'
}
for ($i = 0; $i -lt 25; $i++) {
    if ($fromCodes[$i] -ne $toCodes[$i]) {
        throw 'Onishi mapping must be a closed bijection on its 25 keys.'
    }
}

# 3. Verify REG_BINARY layout (8-byte header + 4-byte count + 25*4 entries + 4-byte null = 116 bytes).
$bytes = ConvertTo-ScancodeMapBytes -Mappings $spec.Mappings
if ($bytes.Length -ne 116) {
    throw "Expected 116 bytes, got $($bytes.Length)"
}
for ($i = 0; $i -lt 8; $i++) {
    if ($bytes[$i] -ne 0) { throw "Header byte $i must be 0." }
}
if ($bytes[8] -ne 0x1A -or $bytes[9] -ne 0 -or $bytes[10] -ne 0 -or $bytes[11] -ne 0) {
    throw 'Entry count field must be 26 (0x1A) little-endian.'
}
# First entry: '-' (0x000C) -> '/' (0x0035) encoded as [0x35, 0x00, 0x0C, 0x00].
if ($bytes[12] -ne 0x35 -or $bytes[13] -ne 0x00 -or $bytes[14] -ne 0x0C -or $bytes[15] -ne 0x00) {
    throw 'First entry encoding mismatch for - -> /.'
}
for ($i = 112; $i -lt 116; $i++) {
    if ($bytes[$i] -ne 0) { throw "Terminator byte $i must be 0." }
}

# 4. Verify round-trip parse and hex serialization.
$parsed = ConvertFrom-ScancodeMapBytes -Bytes $bytes
if ($parsed.EntryCount -ne 26 -or $parsed.Mappings.Count -ne 25) {
    throw 'Round-trip parse count mismatch.'
}
for ($i = 0; $i -lt 25; $i++) {
    if ($parsed.Mappings[$i].From -ne [uint16]$spec.Mappings[$i].From -or
        $parsed.Mappings[$i].To -ne [uint16]$spec.Mappings[$i].To) {
        throw "Round-trip mismatch at index $i."
    }
}
$hex = Format-ScancodeMapHex -Bytes $bytes
$fromHex = ConvertFrom-ScancodeMapHex -Hex $hex
if (-not (Compare-ScancodeMapBytes -Actual $fromHex -Expected $bytes)) {
    throw 'Hex round-trip mismatch.'
}

# 5. Verify byte comparison edge cases.
if (Compare-ScancodeMapBytes -Actual $null -Expected $bytes) { throw 'null must not equal non-null.' }
$mutated = [byte[]]$bytes.Clone()
$mutated[12] = 0xFF
if (Compare-ScancodeMapBytes -Actual $mutated -Expected $bytes) { throw 'Mutated bytes must not match.' }

# 6. Verify applyScancodeMap.ps1 dry-run succeeds without elevation and rejects conflicting flags.
$applyScript = Join-Path $keyboardDir 'applyScancodeMap.ps1'
& $applyScript -MapPath $mapPath | Out-Null
if ($LASTEXITCODE -ne 0) {
    throw "Plan mode exited with $LASTEXITCODE."
}
& $applyScript -Apply -Clear 2>$null
if ($LASTEXITCODE -eq 0) {
    throw 'Conflicting -Apply -Clear flags must be rejected.'
}

Write-Host 'Windows keyboard Scancode Map contract passed.'
