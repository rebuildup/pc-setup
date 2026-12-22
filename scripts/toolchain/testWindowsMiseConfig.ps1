Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. $PSScriptRoot/windowsMiseConfig.ps1

$repo = Resolve-Path (Join-Path $PSScriptRoot '..\..')
$source = Join-Path $repo '.config/mise.global.toml'
$renderedPath = Join-Path ([System.IO.Path]::GetTempPath()) 'rendered-win-mise.toml'

$sourceText = [System.IO.File]::ReadAllText($source)
$out = ConvertTo-WindowsMiseConfig -Text $sourceText
[System.IO.File]::WriteAllText($renderedPath, $out, (New-Object System.Text.UTF8Encoding($false)))

Write-Host '--- rendered credential_command ---'
($out -split "`n") | Where-Object { $_ -match '^credential_command' }

# Rust is mise-managed on Windows too (see platforms/windows-11/guide.md); the
# renderer must never re-inject the old guard that hid `cargo` from PATH.
if ($out -match '(?m)^\s*disable_tools\s*=') { throw 'rendered Windows config must not disable tools' }
Write-Host 'ok      no disable_tools guard rendered'
foreach ($line in 'auto_install_disable_tools = ["rust"]', "CARGO_HOME = '{{env.LOCALAPPDATA}}\mise\cargo'", "RUSTUP_HOME = '{{env.LOCALAPPDATA}}\mise\rustup'") {
    if (-not $out.Contains($line)) { throw "rendered Windows config is missing: $line" }
}
if ($sourceText -match '(?m)^\[env\]') { throw 'shared mise.global.toml must not carry Windows-only [env]' }
Write-Host 'ok      Windows rust homes rendered; shared source stays portable'

# The rewrite has to replace the command, not the key that carries it: a bare
# `gh auth token ...` line is not TOML and mise would reject the whole config.
if ($out -notmatch "(?m)^credential_command = 'gh auth token --hostname `"%MISE_CREDENTIAL_HOST%`"'") {
    throw 'Windows credential_command line was not rendered in full'
}
Write-Host 'ok      Windows form uses %MISE_CREDENTIAL_HOST%'

# The shared file keeps the Unix form; a Windows-only string here would make the
# Unix machines fail instead. Match the assignment, not the prose around it.
# `.*$` stops before `\n` but still captures a trailing `\r`, and Windows
# checkouts of this repository use CRLF (no .gitattributes; core.autocrlf=true in
# Git for Windows). Compare the line without its terminator so the check tests the
# content, not the checkout's line ending.
$sourceCommand = [regex]::Match($sourceText, '(?m)^credential_command\s*=[^\r\n]*').Value
if ($sourceCommand -ne 'credential_command = ''gh auth token --hostname "$MISE_CREDENTIAL_HOST"''') {
    throw "mise.global.toml must carry the portable `$.` form, got: $sourceCommand"
}
Write-Host 'ok      shared config keeps the portable $MISE_CREDENTIAL_HOST form'

# Re-rendering a rendered config must converge, or a second bootstrap run would
# keep rewriting the user's file.
if ((ConvertTo-WindowsMiseConfig -Text $out) -ne $out) {
    throw 'renderer is not idempotent'
}
Write-Host 'ok      idempotent'

# Every other section has to survive untouched. A renderer that drops or
# restructures a table header produces a config mise refuses to load.
foreach ($required in '[bootstrap.packages]', '"brew:docker-credential-helper"', 'windows-x64 = { asset_pattern = "herdr-windows-x86_64.zip" }') {
    if (-not $out.Contains($required)) { throw "rendered config lost: $required" }
}
Write-Host 'ok      unrelated sections preserved'

# aube's user config selects the hoisted linker on Windows. The isolated
# linker's junctions are refused by RedirectionGuard, which is what made
# `devin --version` and `dsh --version` fail after a successful install.
$emptyAube = Set-WindowsAubeNodeLinker -Text ''
if ($emptyAube -ne "nodeLinker = `"hoisted`"`n") {
    throw "empty aube config was not initialized, got: $emptyAube"
}
$existingAube = "# keep this comment`npackageImportMethod = `"copy`"`nnodeLinker = `"isolated`"`n"
$renderedAube = Set-WindowsAubeNodeLinker -Text $existingAube
foreach ($required in '# keep this comment', 'packageImportMethod = "copy"', 'nodeLinker = "hoisted"') {
    if (-not $renderedAube.Contains($required)) { throw "rendered aube config lost or missed: $required" }
}
if ($renderedAube.Contains('"isolated"')) { throw 'aube nodeLinker was not rewritten to hoisted' }
if ((Set-WindowsAubeNodeLinker -Text $renderedAube) -ne $renderedAube) {
    throw 'aube renderer is not idempotent'
}
# A nodeLinker inside a table belongs to that table; the top-level key is still
# required and must be inserted before the first header.
$tableAube = "[someTool]`nnodeLinker = `"isolated`"`n"
$renderedTableAube = Set-WindowsAubeNodeLinker -Text $tableAube
if ($renderedTableAube -notmatch '(?m)^nodeLinker = "hoisted"\r?\n\[someTool\]') {
    throw "top-level aube nodeLinker was not inserted before the first table: $renderedTableAube"
}
if (-not $renderedTableAube.Contains('nodeLinker = "isolated"')) {
    throw 'table-scoped aube nodeLinker must be preserved'
}
# Windows checkouts use CRLF; the renderer must keep the file's line ending.
$crlfAube = "nodeLinker = `"isolated`"`r`n"
if ((Set-WindowsAubeNodeLinker -Text $crlfAube) -ne "nodeLinker = `"hoisted`"`r`n") {
    throw 'aube renderer did not preserve CRLF'
}
Write-Host 'ok      aube nodeLinker=hoisted rendered without losing other settings'

# The apply script and the verify script must address the same aube config, or
# the apply writes a file the verify never reads and the machine reports the
# breakage forever. The resolution order is the one aube itself uses:
# XDG_CONFIG_HOME wins, otherwise the user profile's `.config` directory.
$previousOverride = $env:PC_SETUP_AUBE_CONFIG_FILE
$previousXdg = $env:XDG_CONFIG_HOME
$previousProfile = $env:USERPROFILE
$previousHome = $env:HOME
try {
    $env:PC_SETUP_AUBE_CONFIG_FILE = 'override-probe\config.toml'
    if ((Get-AubeConfigPath) -ne 'override-probe\config.toml') {
        throw "the test override was ignored: $(Get-AubeConfigPath)"
    }
    Remove-Item Env:PC_SETUP_AUBE_CONFIG_FILE

    # The paths are built from the temp directory, not from a literal: this
    # contract test also runs on the Linux runner, where a Windows path is not
    # a valid path at all.
    $xdgProbe = Join-Path ([System.IO.Path]::GetTempPath()) 'xdg-probe'
    $env:XDG_CONFIG_HOME = $xdgProbe
    $xdgExpected = Join-Path (Join-Path $xdgProbe 'aube') 'config.toml'
    if ((Get-AubeConfigPath) -ne $xdgExpected) {
        throw "XDG_CONFIG_HOME was not honored: $(Get-AubeConfigPath)"
    }
    Remove-Item Env:XDG_CONFIG_HOME

    # The fallback is the user profile on Windows and the home directory
    # elsewhere; the helper must return the path of the platform it runs on.
    $profileProbe = Join-Path ([System.IO.Path]::GetTempPath()) 'profile-probe'
    $env:USERPROFILE = $profileProbe
    $env:HOME = $profileProbe
    $profileExpected = Join-Path (Join-Path (Join-Path $profileProbe '.config') 'aube') 'config.toml'
    if ((Get-AubeConfigPath) -ne $profileExpected) {
        throw "the profile fallback was not used: $(Get-AubeConfigPath)"
    }

    # Without a user profile the home directory is the fallback, which is what
    # the platform without USERPROFILE resolves.
    Remove-Item Env:USERPROFILE
    if ((Get-AubeConfigPath) -ne $profileExpected) {
        throw "the home fallback was not used: $(Get-AubeConfigPath)"
    }
}
finally {
    if ($null -eq $previousOverride) { Remove-Item Env:PC_SETUP_AUBE_CONFIG_FILE -ErrorAction SilentlyContinue }
    else { $env:PC_SETUP_AUBE_CONFIG_FILE = $previousOverride }
    if ($null -eq $previousXdg) { Remove-Item Env:XDG_CONFIG_HOME -ErrorAction SilentlyContinue }
    else { $env:XDG_CONFIG_HOME = $previousXdg }
    if ($null -eq $previousProfile) { Remove-Item Env:USERPROFILE -ErrorAction SilentlyContinue }
    else { $env:USERPROFILE = $previousProfile }
    if ($null -eq $previousHome) { Remove-Item Env:HOME -ErrorAction SilentlyContinue }
    else { $env:HOME = $previousHome }
}
Write-Host 'ok      aube config path resolved identically for apply and verify'

# The npm: tools the shared config declares are the ones a linker change has
# to reinstall. A scoped package (`npm:@scope/name`) must survive, and a
# non-npm tool must not be picked up.
$npmKeys = Get-MiseNpmToolKeys -Path $source
foreach ($required in 'npm:devin', 'npm:knip', 'npm:@deepseek-ai/dsh') {
    if ($npmKeys -notcontains $required) { throw "declared npm tool not found: $required (got: $($npmKeys -join ', '))" }
}
foreach ($forbidden in 'gh', 'node', 'mas', 'ruby', 'github:rebuildup/res') {
    if ($npmKeys -contains $forbidden) { throw "non-npm key picked up as an npm tool: $forbidden (got: $($npmKeys -join ', '))" }
}
if (($npmKeys | Select-Object -Unique).Count -ne $npmKeys.Count) {
    throw "duplicate npm tool keys: $($npmKeys -join ', ')"
}
Write-Host 'ok      declared npm: tools read from the shared config'

Write-Host "rendered $renderedPath"