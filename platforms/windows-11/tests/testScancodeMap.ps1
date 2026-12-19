# Contract test for platforms/windows-11/keyboard/* and applyElevated.ps1.
# Non-destructive: never writes to the registry or registers scheduled tasks.
# Safe to run under both PowerShell 7 (pwsh) and Windows PowerShell 5.1.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path
$winDir = Join-Path $repo 'platforms\windows-11'
$keyboardDir = Join-Path $winDir 'keyboard'
$elevatedPath = Join-Path $winDir 'monitor\applyElevated.ps1'

# 1. Verify all keyboard and elevation PowerShell scripts parse cleanly in this runtime.
$scriptsToParse = @(Get-ChildItem -LiteralPath $keyboardDir -Filter '*.ps1' | ForEach-Object { $_.FullName }) + @($elevatedPath)
foreach ($scriptPath in $scriptsToParse) {
    $tokens = $null
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$errors)
    if ($errors.Count -gt 0) {
        throw "Parse errors in ${scriptPath}: $($errors -join '; ')"
    }
}

. (Join-Path $winDir 'paths\psModulePath.ps1')
Reset-WindowsPowerShellModulePath | Out-Null
. (Join-Path $keyboardDir 'scancodeMap.ps1')

$mapPath = Join-Path $keyboardDir 'onishiMap.psd1'
$spec = Import-ScancodeMapSpec -Path $mapPath

# 2. Verify Onishi 25-key + F1/CapsLock (27-key) bijection.
if ($spec.Mappings.Count -ne 27) {
    throw "Expected 27 Onishi + F1/CapsLock mappings, got $($spec.Mappings.Count)"
}
$fromCodes = @($spec.Mappings | ForEach-Object { [int]$_.From } | Sort-Object -Unique)
$toCodes = @($spec.Mappings | ForEach-Object { [int]$_.To } | Sort-Object -Unique)
if ($fromCodes.Count -ne 27 -or $toCodes.Count -ne 27) {
    throw 'Onishi mapping must have 27 unique From and 27 unique To scancodes.'
}
for ($i = 0; $i -lt 27; $i++) {
    if ($fromCodes[$i] -ne $toCodes[$i]) {
        throw 'Onishi mapping must be a closed bijection on its 27 keys.'
    }
}

$f1Map = $spec.Mappings | Where-Object { [int]$_.From -eq 0x003B } | Select-Object -First 1
$capsMap = $spec.Mappings | Where-Object { [int]$_.From -eq 0x003A } | Select-Object -First 1
if (-not $f1Map -or [int]$f1Map.To -ne 0x003A) { throw 'Expected F1 (0x003B) -> CapsLock (0x003A).' }
if (-not $capsMap -or [int]$capsMap.To -ne 0x003B) { throw 'Expected CapsLock (0x003A) -> F1 (0x003B).' }

# 3. Verify REG_BINARY layout (8-byte header + 4-byte count + 27*4 entries + 4-byte null = 124 bytes).
$bytes = ConvertTo-ScancodeMapBytes -Mappings $spec.Mappings
if ($bytes.Length -ne 124) {
    throw "Expected 124 bytes, got $($bytes.Length)"
}
for ($i = 0; $i -lt 8; $i++) {
    if ($bytes[$i] -ne 0) { throw "Header byte $i must be 0." }
}
if ($bytes[8] -ne 0x1C -or $bytes[9] -ne 0 -or $bytes[10] -ne 0 -or $bytes[11] -ne 0) {
    throw 'Entry count field must be 28 (0x1C) little-endian.'
}
# First entry: W (0x0011) -> L (0x0026) encoded as [0x26, 0x00, 0x11, 0x00].
if ($bytes[12] -ne 0x26 -or $bytes[13] -ne 0x00 -or $bytes[14] -ne 0x11 -or $bytes[15] -ne 0x00) {
    throw 'First entry encoding mismatch for W -> L.'
}
for ($i = 120; $i -lt 124; $i++) {
    if ($bytes[$i] -ne 0) { throw "Terminator byte $i must be 0." }
}

# 4. Verify round-trip parse and hex serialization.
$parsed = ConvertFrom-ScancodeMapBytes -Bytes $bytes
if ($parsed.EntryCount -ne 28 -or $parsed.Mappings.Count -ne 27) {
    throw 'Round-trip parse count mismatch.'
}
for ($i = 0; $i -lt 27; $i++) {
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

# 7. Verify installKanata.ps1 declares pinned 1.13.0 winIOv2 and kanata-jis.kbd contract.
$kanataText = Get-Content -LiteralPath (Join-Path $keyboardDir 'installKanata.ps1') -Raw
foreach ($marker in @('1.13.0', 'win/kanata-jis.kbd', 'be1c61386fb6c1f79983bdb630b5e858e5ea9e61', 'PcSetupKanata', '--check')) {
    if (-not $kanataText.Contains($marker)) {
        throw "installKanata.ps1 is missing contract marker: $marker"
    }
}

Write-Host 'Windows keyboard Scancode Map & Kanata contract passed.'
