[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Windows PowerShell 5.1 inherits PowerShell 7's PSModulePath when the process
# is started from a PowerShell 7 session, and then loses its own cmdlets
# (Get-FileHash, Import-PowerShellDataFile). The machine's own module path is
# the only one that carries them.
. (Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) 'paths\psModulePath.ps1')
Reset-WindowsPowerShellModulePath | Out-Null

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$RepoRoot = Resolve-Path (Join-Path $ScriptDir '..\..')

$Failures = 0
$Warnings = 0

function Write-Ok { param([string]$Message) Write-Host "OK    $Message" }
function Write-Fail { param([string]$Message) Write-Host "FAIL  $Message" -ForegroundColor Red; $script:Failures++ }
function Write-WarnLocal { param([string]$Message) Write-Warning $Message; $script:Warnings++ }

. (Join-Path $PSScriptRoot 'desktop\appDetection.ps1')
. (Join-Path $PSScriptRoot 'desktop\visualStudio.ps1')
. (Join-Path $PSScriptRoot 'keyboard\scancodeMap.ps1')

function Test-CommandPresent {
    param([string]$Name)
    $command = Get-Command $Name -ErrorAction SilentlyContinue
    if ($command) { Write-Ok "$Name -> $($command.Source)" } else { Write-Fail "$Name command missing" }
}

function Test-InstalledDisplayName {
    param([string]$Pattern, [string]$Label)
    if ($script:InstalledDisplayNames | Where-Object { $_ -match $Pattern }) { Write-Ok "$Label installed" } else { Write-Fail "$Label not found in uninstall inventory" }
}

function Test-NotionInstalled {
    if (Get-Command winget -ErrorAction SilentlyContinue) {
        $wingetOutput = & winget list --id Notion.Notion --exact --accept-source-agreements --disable-interactivity 2>$null
        if ($LASTEXITCODE -eq 0 -and ($wingetOutput -join "`n") -notmatch 'No installed package found') {
            return $true
        }
    }

    $appx = Get-AppxPackage -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match 'Notion' -or $_.PackageFullName -match 'Notion' } |
        Select-Object -First 1

    return [bool]$appx
}

function Resolve-TailscaleCommand {
    $command = Get-Command tailscale -CommandType Application -All -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($command) {
        return $command
    }

    if ($env:ProgramFiles) {
        $fallback = Join-Path $env:ProgramFiles 'Tailscale\tailscale.exe'
        if (Test-Path -LiteralPath $fallback) {
            return $fallback
        }
    }

    return $null
}

# `tailscale status --json` is UTF-8. Windows PowerShell 5.1 decodes native
# output with the console OEM code page, so on a Japanese Windows the Health
# strings arrive as mojibake and ConvertFrom-Json fails even though the JSON
# is valid. Decode as UTF-8 for the call and restore the previous encoding.
function Invoke-NativeUtf8 {
    param(
        [Parameter(Mandatory)]$Command,
        [Parameter(Mandatory)][string[]]$Arguments
    )

    $previousEncoding = $null
    try {
        $previousEncoding = [Console]::OutputEncoding
        [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    }
    catch { }

    try {
        $output = @(& $Command @Arguments 2>$null)
        $exitCode = $LASTEXITCODE
    }
    finally {
        if ($null -ne $previousEncoding) {
            try { [Console]::OutputEncoding = $previousEncoding } catch { }
        }
    }

    return [pscustomobject]@{ Output = $output; ExitCode = $exitCode }
}

if ([System.Environment]::OSVersion.Platform -ne [System.PlatformID]::Win32NT) { throw 'This verification targets Windows.' }

Write-Host "pc-setup Windows 11 verification`n"

$os = Get-CimInstance Win32_OperatingSystem
if ($os.Caption -match 'Windows 11') { Write-Ok "$($os.Caption) $($os.Version)" } else { Write-Fail "expected Windows 11, found $($os.Caption)" }

Test-CommandPresent -Name 'mise'

if (Get-Command mise -ErrorAction SilentlyContinue) {
    Push-Location $RepoRoot
    # `mise bootstrap status` has to read this checkout's mise.toml, and mise
    # refuses an untrusted config. That is fatal here for a reason unrelated to
    # machine state: converge.ps1 runs this script from the deployment checkout,
    # which is a fresh clone that mise has never trusted, so the call failed with
    # "Config files ... are not trusted" on every tick and pcs-setup always
    # reported `verify: fail`. Trusting the path for this read keeps the probe
    # read-only (nothing is written to mise's trust list) and matches the
    # MISE_TRUSTED_CONFIG_PATHS technique the Windows CI job already uses.
    $previousTrusted = $env:MISE_TRUSTED_CONFIG_PATHS
    if ($previousTrusted) {
        if ($previousTrusted -notlike "*$RepoRoot*") { $env:MISE_TRUSTED_CONFIG_PATHS = "$RepoRoot;$previousTrusted" }
    }
    else {
        $env:MISE_TRUSTED_CONFIG_PATHS = [string]$RepoRoot
    }
    try {
        & mise bootstrap status --missing
        if ($LASTEXITCODE -eq 0) { Write-Ok 'mise bootstrap desired state' } else { Write-Fail 'mise bootstrap reports missing machine state' }
    }
    finally {
        if ($null -eq $previousTrusted) { Remove-Item Env:\MISE_TRUSTED_CONFIG_PATHS -ErrorAction SilentlyContinue }
        else { $env:MISE_TRUSTED_CONFIG_PATHS = $previousTrusted }
        Pop-Location
    }
}

# The machine-global config is a rendered copy of this repository's
# mise.global.toml (plus the Windows-only rewrites in
# scripts/toolchain/windowsMiseConfig.ps1), and mise reads the copy, not the repository
# file. When the two drift apart, every `mise install` resolves a different tool
# set than the committed desired state while `mise bootstrap status` still only
# reports the tools the *copy* declares -- so a machine can look "converged"
# while installing a version the repository does not specify. Compare the copy
# with a fresh render and report the difference instead of trusting the copy.
function Get-GlobalMiseConfigTarget {
    if ($env:MISE_GLOBAL_CONFIG_FILE) { return $env:MISE_GLOBAL_CONFIG_FILE }
    return (Join-Path (Join-Path (Join-Path $env:USERPROFILE '.config') 'mise') 'config.toml')
}

# mise takes the lockfile name from the config file name: `mise.<env>.toml`
# becomes `mise.<env>.lock` and everything else (including `config.toml`)
# becomes `mise.lock`. Mirrors scripts/toolchain/applyGlobalMise.ps1.
function Get-GlobalMiseLockTarget {
    param([string]$ConfigTarget)
    $name = Split-Path -Leaf $ConfigTarget
    $lockName = if ($name -like 'mise.*.toml') {
        [System.IO.Path]::ChangeExtension($name, '.lock')
    }
    elseif ($name -like '*.local.toml') {
        'mise.local.lock'
    }
    else {
        'mise.lock'
    }
    return (Join-Path (Split-Path -Parent $ConfigTarget) $lockName)
}

function Test-ManagedGlobalMiseConfig {
    $renderer = Join-Path (Join-Path (Join-Path $RepoRoot 'scripts') 'toolchain') 'windowsMiseConfig.ps1'
    $source = Join-Path $RepoRoot '.mise.global.toml'
    if (-not (Test-Path -LiteralPath $source)) {
        Write-WarnLocal "no mise.global.toml in $RepoRoot; machine-global config drift not checked"
        return
    }
    if (-not (Test-Path -LiteralPath $renderer)) {
        Write-WarnLocal "no scripts/toolchain/windowsMiseConfig.ps1 in $RepoRoot; machine-global config drift not checked"
        return
    }

    # Only adopted state is authoritative. Run from a feature branch, or from a
    # checkout with uncommitted edits to the declared state, and the comparison
    # says nothing about the machine: the machine is converged to main, not to
    # whatever this checkout happens to contain. Report that case as a warning so
    # working on a branch does not turn the machine report red.
    $isAdopted = $true
    if (Get-Command git -CommandType Application -ErrorAction SilentlyContinue) {
        $branch = (& git -C $RepoRoot symbolic-ref --quiet --short HEAD 2>$null)
        $dirty = @(& git -C $RepoRoot status --porcelain -- .mise.global.toml mise.global.lock 2>$null)
        if ($LASTEXITCODE -eq 0 -and $branch -and $branch.Trim() -ne 'main') {
            $isAdopted = $false
            $why = "checkout is on '$($branch.Trim())', not main"
        }
        elseif ($dirty.Count -gt 0) {
            $isAdopted = $false
            $why = 'declared mise state has uncommitted changes'
        }
    }

    $target = Get-GlobalMiseConfigTarget
    if (-not (Test-Path -LiteralPath $target)) {
        Write-Fail "machine-global mise config missing at $target; run scripts/toolchain/applyGlobalMise.ps1"
        return
    }

    # Dot-sourcing is safe: windowsMiseConfig.ps1 only defines functions.
    . $renderer
    $expected = ConvertTo-WindowsMiseConfig -Text ([System.IO.File]::ReadAllText($source))
    $actual = [System.IO.File]::ReadAllText($target)
    if ($actual -cne $expected) {
        $expectedLines = @($expected -split "`r?`n")
        $actualLines = @($actual -split "`r?`n")
        $drift = @(Compare-Object -ReferenceObject $expectedLines -DifferenceObject $actualLines)
        $sample = @($drift | Select-Object -First 6 | ForEach-Object {
            $side = if ($_.SideIndicator -eq '=>') { 'machine' } else { 'repo' }
            "$side $($_.InputObject)"
        })
        $detail = "machine-global mise config differs from the rendered repository config ($target). " +
            "First differences: " + ($sample -join ' | ')
        if ($isAdopted) {
            Write-Fail ($detail + ' Run scripts/toolchain/applyGlobalMise.ps1.')
        }
        else {
            Write-WarnLocal ($detail + " Not treated as a failure because $why.")
        }
    }
    else {
        Write-Ok 'machine-global mise config matches the rendered repository config'
    }

    # mise's npm backend installs through aube, and aube's isolated linker
    # creates junctions that Windows RedirectionGuard refuses to traverse, so
    # `devin` and `dsh` install successfully and then fail to resolve their own
    # dependencies (ADR-0025). The key lives outside this repository, so its
    # drift is checked here instead of comparing repository files. The path is
    # resolved by the same helper the apply script uses, so the two can never
    # address different files.
    $aubeConfig = Get-AubeConfigPath
    if (-not (Test-Path -LiteralPath $aubeConfig)) {
        $aubeDetail = "aube config missing at $aubeConfig; npm: tools will install with the isolated linker and fail at run time"
        if ($isAdopted) {
            Write-Fail ($aubeDetail + ' Run scripts/toolchain/applyGlobalMise.ps1.')
        }
        else {
            Write-WarnLocal ($aubeDetail + " Not treated as a failure because $why.")
        }
    }
    else {
        $aubeActual = [System.IO.File]::ReadAllText($aubeConfig)
        if ((Set-WindowsAubeNodeLinker -Text $aubeActual) -cne $aubeActual) {
            $aubeDetail = "aube config at $aubeConfig does not select the hoisted linker; npm: tools such as devin and dsh will fail at run time"
            if ($isAdopted) {
                Write-Fail ($aubeDetail + ' Run scripts/toolchain/applyGlobalMise.ps1.')
            }
            else {
                Write-WarnLocal ($aubeDetail + " Not treated as a failure because $why.")
            }
        }
        else {
            Write-Ok 'aube config selects the hoisted linker'
        }
    }

    # The lock is what `mise install --locked` resolves from. A stale copy pins
    # versions the repository no longer declares.
    $lockSource = Join-Path $RepoRoot 'mise.global.lock'
    $lockTarget = Get-GlobalMiseLockTarget -ConfigTarget $target
    if (-not (Test-Path -LiteralPath $lockSource)) { return }
    if (-not (Test-Path -LiteralPath $lockTarget)) {
        Write-Fail "machine-global mise lock missing at $lockTarget; run scripts/toolchain/applyGlobalMise.ps1"
        return
    }
    $lockExpected = [System.IO.File]::ReadAllText($lockSource)
    $lockActual = [System.IO.File]::ReadAllText($lockTarget)
    if ($lockActual -cne $lockExpected) {
        $detail = "machine-global mise lock differs from the repository lock ($lockTarget)."
        if ($isAdopted) {
            Write-Fail ($detail + ' Run scripts/toolchain/applyGlobalMise.ps1 so `mise install --locked` resolves the committed versions.')
        }
        else {
            Write-WarnLocal ($detail + " Not treated as a failure because $why.")
        }
    }
    else {
        Write-Ok 'machine-global mise lock matches the repository lock'
    }

    # `mise install --locked` resolves every tool from the committed lock. A
    # machine-local config (config.local.toml) that pins a tool version the
    # lock does not carry makes that install fail, and the machine then cannot
    # converge at all: the local pin resolves under the tool's backend key
    # (`aqua:ast-grep/ast-grep`), which the lock does not have. The dry run
    # reports the same failure without touching the machine.
    #
    # It runs from the home directory on purpose: this repository declares
    # project-scoped tools of its own, and those are resolved from the
    # project's config, not from the machine-global lock.
    $previousPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    Push-Location $HOME
    try {
        $lockedResolve = @(& mise install --locked --dry-run 2>&1)
        $lockedExit = $LASTEXITCODE
    }
    finally {
        Pop-Location
        $ErrorActionPreference = $previousPreference
    }
    if ($lockedExit -ne 0) {
        $reason = (@($lockedResolve | Select-Object -First 3) -join ' ') -replace '\s+', ' '
        $detail = "the committed lock does not resolve the declared tools: $reason."
        if ($isAdopted) {
            Write-Fail ($detail + ' A machine-local mise config (for example config.local.toml) that pins a tool version the committed lock does not carry breaks `mise install --locked`; drop the local pin or make it match the lock.')
        }
        else {
            Write-WarnLocal ($detail + " Not treated as a failure because $why.")
        }
    }
    else {
        Write-Ok 'the committed lock resolves every declared tool'
    }
}

Test-ManagedGlobalMiseConfig

if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
    Write-Fail 'winget command missing'
}
else {
    $inventory = Import-PowerShellDataFile -LiteralPath (Join-Path $ScriptDir 'desktop\apps.psd1')
    $appDisplayNames = @(Get-InstalledDisplayNames)
    $appAppxPackages = @(Get-AppxPackage -ErrorAction SilentlyContinue)
    foreach ($app in $inventory.WingetApps) {
        $channel = Get-AppInstallChannel -App $app -DisplayNames $appDisplayNames -AppxPackages $appAppxPackages
        if ($channel) { Write-Ok "$($app.Name) installed ($channel)" }
        elseif (Test-OptionalApp -App $app) { Write-WarnLocal "$($app.Name) is not installed (optional, pending; does not block the development environment)" }
        else { Write-Fail "$($app.Name) missing" }
    }

    # Store apps: winget --name can miss an installed MSIX (observed with
    # Microsoft PC Manager), so fall back to the Appx package name.
    foreach ($storeApp in @(
        @{ Name = 'ChatGPT'; AppxName = '' },
        @{ Name = 'Microsoft PC Manager'; AppxName = '^Microsoft\.MicrosoftPCManager$' }
    )) {
        $output = & winget list --name $storeApp.Name --accept-source-agreements 2>&1
        $viaWinget = $LASTEXITCODE -eq 0 -and ($output -join "`n") -notmatch 'No installed package found'
        $viaAppx = $storeApp.AppxName -and [bool]($appAppxPackages | Where-Object { $_.Name -match $storeApp.AppxName })
        if ($viaWinget -or $viaAppx) { Write-Ok "$($storeApp.Name) installed" } else { Write-Fail "$($storeApp.Name) missing" }
    }
}

if (Test-NotionInstalled) {
    Write-Ok 'Notion installed'
}
else {
    Write-Fail 'Notion missing'
}

Write-Host "`nVisual Studio (any edition/year; capabilities, not a product ID)"
$vswhere = Get-VswherePath
if (-not $vswhere) {
    Write-Fail 'vswhere.exe not found; install any Visual Studio edition with the MSVC and Windows SDK components'
}
else {
    $vsInstances = @(Get-VisualStudioStatus -VswherePath $vswhere)
    $vsComplete = @($vsInstances | Where-Object { $_.Missing.Count -eq 0 })
    if ($vsComplete.Count -gt 0) {
        foreach ($vs in $vsComplete) {
            Write-Ok "$($vs.Name) $($vs.Version): MSVC tools and Windows SDK present"
            foreach ($workload in $vs.MissingRecommendedWorkloads) {
                Write-WarnLocal "$($vs.Name): optional workload $workload not installed (not modified; enable it in Visual Studio Installer if a project needs it)"
            }
        }
    }
    else {
        $detail = if ($vsInstances.Count -eq 0) { 'no Visual Studio instance found' } else { ($vsInstances | ForEach-Object { "$($_.Name) lacks: $($_.Missing -join ', ')" }) -join '; ' }
        Write-Fail "no Visual Studio instance has the MSVC tools and Windows SDK ($detail). verify does not change Visual Studio; add the components in Visual Studio Installer."
    }
}

Write-Host "`nPowerShell (WinGet-managed Microsoft.PowerShell is canonical)"
$pwshCommand = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
$pwshX64 = Join-Path $env:ProgramFiles 'PowerShell\7\pwsh.exe'
# winget:Microsoft.PowerShell installs either the MSI (Program Files) or the
# MSIX package; both are the same canonical PowerShell 7. The MSIX resolves
# through the per-user app execution alias
# (%LOCALAPPDATA%\Microsoft\WindowsApps\Microsoft.PowerShell_<ver>_x64__<pfn>\pwsh.exe)
# and its InstallLocation under WindowsApps, so accept every shape the package
# can produce instead of requiring the MSI path only.
$pwshCanonicalPaths = New-Object System.Collections.Generic.List[string]
if (Test-Path -LiteralPath $pwshX64) { $pwshCanonicalPaths.Add($pwshX64) }
foreach ($pwshPackage in @(Get-AppxPackage -Name 'Microsoft.PowerShell' -ErrorAction SilentlyContinue)) {
    if ($pwshPackage.InstallLocation) {
        $candidate = Join-Path $pwshPackage.InstallLocation 'pwsh.exe'
        if (Test-Path -LiteralPath $candidate) { $pwshCanonicalPaths.Add($candidate) }
    }
}
$pwshResolved = if ($pwshCommand) { [string]$pwshCommand.Source } else { $null }
$pwshIsCanonical = $false
if ($pwshResolved) {
    foreach ($candidate in $pwshCanonicalPaths) {
        if ($pwshResolved.Equals($candidate, [StringComparison]::OrdinalIgnoreCase)) { $pwshIsCanonical = $true; break }
    }
    if (-not $pwshIsCanonical -and $pwshResolved -match '\\Microsoft\.PowerShell_[^\\]+\\pwsh\.exe$') {
        # Per-user execution-alias path of an installed MSIX package.
        $pwshIsCanonical = $true
    }
}
if ($pwshCanonicalPaths.Count -eq 0) {
    Write-Fail "PowerShell 7 not found (neither the MSI at $pwshX64 nor a Microsoft.PowerShell MSIX package)"
}
elseif (-not $pwshResolved) {
    Write-Fail 'pwsh does not resolve on PATH'
}
elseif (-not $pwshIsCanonical) {
    Write-WarnLocal "pwsh resolves to $pwshResolved, not a canonical PowerShell 7 install ($($pwshCanonicalPaths -join ', ')). Nothing was removed; run platforms/windows-11/paths/powershellPath.ps1 (plan) and -Apply from an elevated shell, or call a canonical pwsh.exe explicitly."
}
else {
    Write-Ok "pwsh -> $pwshResolved"
}

Write-Host "`nmise binary resolution (no reparse point on the winning copy)"
# The WinGet package installs mise as a symlink under WinGet\Links. Windows
# applies a trust check to reparse points, and a context that refuses to
# traverse an untrusted mount point then fails with "os error 448: untrusted
# mount point" (the redirection trust mitigation), which takes down every
# mise-managed tool at once, most visibly in an SSH session. The maintained
# machine therefore keeps a hardlink to the real mise.exe earlier on PATH
# (%USERPROFILE%\.local\bin\mise.exe), and a hardlink is not a reparse point.
$miseCommand = Get-Command mise -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $miseCommand) {
    Write-Fail 'mise does not resolve on PATH'
}
else {
    $miseItem = Get-Item -LiteralPath $miseCommand.Source -Force -ErrorAction SilentlyContinue
    if ($miseItem -and $miseItem.LinkType) {
        Write-Fail "mise resolves through a $($miseItem.LinkType) at $($miseCommand.Source); a reparse point Windows refuses to traverse fails with 'os error 448: untrusted mount point' and takes every mise-managed tool down in SSH sessions. Keep a hardlink to the real mise.exe earlier on PATH (for example %USERPROFILE%\.local\bin\mise.exe)."
    }
    else {
        Write-Ok "mise -> $($miseCommand.Source) (not a reparse point)"
    }
}

Write-Host "`nUser PATH (ADR-0021: mise shims only, no legacy Rust proxy home)"
# Read the unexpanded registry value so %USERPROFILE% / %LOCALAPPDATA% style
# entries compare correctly; [Environment]::GetEnvironmentVariable('Path','User')
# would already be expanded and could hide a literal-vs-expanded difference.
$userPathKey = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $false)
try {
    $userPathValue = $userPathKey.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
}
finally { $userPathKey.Close() }
$userPathEntries = @($userPathValue -split ';' | Where-Object { $_ -and $_.Trim() })
$legacyCargoBin = (Join-Path $env:USERPROFILE '.cargo\bin').TrimEnd('\')
$legacyEntries = @($userPathEntries | Where-Object {
    ([Environment]::ExpandEnvironmentVariables($_).Trim().TrimEnd('\')) -ieq $legacyCargoBin
})
$miseShimExpected = [Environment]::ExpandEnvironmentVariables('%LOCALAPPDATA%\mise\shims').TrimEnd('\')
$shimEntries = @($userPathEntries | Where-Object {
    ([Environment]::ExpandEnvironmentVariables($_).Trim().TrimEnd('\')) -ieq $miseShimExpected
})
if ($legacyEntries.Count -gt 0) {
    Write-Fail "User PATH still resolves rustc/cargo through the legacy rustup proxy home: $($legacyEntries -join ', '); run platforms/windows-11/paths/userPath.ps1 -Apply"
}
else {
    Write-Ok 'User PATH has no legacy .cargo\bin entry'
}
if ($shimEntries.Count -gt 0) {
    Write-Ok "User PATH carries the mise shims entry ($($shimEntries -join ', '))"
}
else {
    Write-Fail "User PATH has no mise shims entry ($miseShimExpected); run platforms/windows-11/paths/userPath.ps1 -Apply"
}

Write-Host "`nTailscale / WSL SSH"
$tailscaleConfig = Import-PowerShellDataFile -LiteralPath (Join-Path $ScriptDir 'tailscale.psd1')
$tailscale = Resolve-TailscaleCommand
if (-not $tailscale) {
    Write-Fail 'Tailscale command missing'
}
else {
    Write-Ok 'Tailscale command available'

    $tailscaleVerdict = 'manual'
    $statusResult = Invoke-NativeUtf8 -Command $tailscale -Arguments @('status', '--json')
    $statusOutput = $statusResult.Output
    if ($statusResult.ExitCode -ne 0 -or $statusOutput.Count -eq 0) {
        Write-Fail 'Tailscale status unavailable'
    }
    else {
        try {
            $status = ($statusOutput -join [Environment]::NewLine) | ConvertFrom-Json
            $tailscaleVerdict = Get-TailscaleBackendVerdict -BackendState $status.BackendState
            if ($tailscaleVerdict -eq 'ok') {
                Write-Ok 'Tailscale backend running'
            }
            else {
                # Login, node registration and Serve are manual/secret-backed
                # boundaries (setup-tailscale.ps1); verify only reports them.
                Write-WarnLocal "Tailscale backend state is $($status.BackendState) (pending manual step: authenticate and run setup-tailscale.ps1; the existing node identity is left as is)"
            }
        }
        catch {
            Write-Fail 'Tailscale status returned invalid JSON'
        }
    }

    $serveResult = Invoke-NativeUtf8 -Command $tailscale -Arguments @('serve', 'status')
    $serveStatus = ($serveResult.Output -join [Environment]::NewLine)
    if ($serveResult.ExitCode -ne 0) {
        if ($tailscaleVerdict -eq 'ok') { Write-Fail 'Tailscale Serve status unavailable' } else { Write-WarnLocal 'Tailscale Serve status unavailable (backend is not Running; pending manual step)' }
    }
    else {
        foreach ($mapping in $tailscaleConfig.Tailscale.Serve) {
            $targetPresent = $serveStatus.Contains([string]$mapping.Target)
            $portPresent = $serveStatus.Contains(":$($mapping.ListenPort)")
            if ($targetPresent -and $portPresent) {
                Write-Ok "Tailscale Serve $($mapping.ListenPort) -> $($mapping.Target)"
            }
            else {
                if ($tailscaleVerdict -eq 'ok') { Write-Fail "Tailscale Serve mapping missing for port $($mapping.ListenPort)" }
                else { Write-WarnLocal "Tailscale Serve mapping for port $($mapping.ListenPort) is pending (backend is not Running; configure after the manual authentication step)" }
            }
        }
    }
}

Write-Host "`nRex"
# Rex is in public beta and its Windows server still requires tester
# enrollment, so a missing install is a warning (pending boundary), not a
# failure. When the binary is present, version and server reachability are
# still checked.
$rexExe = Get-Command rex -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $rexExe) {
    $rexExePath = Join-Path $env:LOCALAPPDATA 'Programs\Rex'
    $rexExe = Get-ChildItem -LiteralPath $rexExePath -Filter 'rex.exe' -Recurse -File -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($rexExe) { $rexExe = $rexExe.FullName }
}
if (-not $rexExe) {
    Write-WarnLocal 'rex not installed (beta enrollment may be required); run platforms/windows-11/install-rex.ps1'
}
else {
    $rexPath = if ($rexExe -is [string]) { $rexExe } else { $rexExe.Source }
    $versionOutput = @(& $rexPath version 2>$null | Select-Object -First 1)
    if ($LASTEXITCODE -eq 0 -and $versionOutput) { Write-Ok "rex -> $($versionOutput -join ' ')" } else { Write-WarnLocal "rex version check failed for $rexPath" }

    $statusOutput = @(& $rexPath server status --autostart=false 2>$null)
    if ($LASTEXITCODE -eq 0) {
        Write-Ok 'Rex server is reachable'
    }
    else {
        Write-WarnLocal 'Rex server is not reachable; the Windows server may require beta enrollment. Run `rex server install --user` after signing in.'
    }
}

Write-Host "`nCommand capabilities"
foreach ($commandName in @(
    'git','gh','infisical','pwsh','code','node','python','pnpm','bun',
    'rg','fd','fzf','jq','bat','gdu','shellcheck','nvim',
    'claude','codex','opencode','src','devin','grok','wt','herdr',
    'ocr','dotnet'
)) { Test-CommandPresent -Name $commandName }

Write-Host "`nmise-managed commands resolve to mise (no shadowing copy earlier in PATH)"
$miseRoot = Join-Path $env:LOCALAPPDATA 'mise'
foreach ($commandName in @('node','python','pnpm','bun','gh','rg','fd','fzf','jq','nvim','claude','codex','herdr','infisical')) {
    $resolved = Get-Command $commandName -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $resolved) { continue }
    if ($resolved.Source.StartsWith($miseRoot, [StringComparison]::OrdinalIgnoreCase)) { Write-Ok "$commandName -> mise" }
    else { Write-Fail "$commandName resolves to $($resolved.Source), not mise; remove that copy (Machine PATH wins over User PATH)" }
}

$script:InstalledDisplayNames = @(Get-InstalledDisplayNames)

Write-Host "`nVendor-managed child applications"
Test-InstalledDisplayName -Pattern 'After Effects' -Label 'Adobe After Effects'
Test-InstalledDisplayName -Pattern 'Illustrator' -Label 'Adobe Illustrator'
Test-InstalledDisplayName -Pattern $script:CubaseDisplayNamePattern -Label 'Cubase'

if ($script:InstalledDisplayNames | Where-Object { $_ -match 'Steinberg Download Assistant' }) { Write-Ok 'Steinberg Download Assistant installed' } else { Write-WarnLocal 'Steinberg Download Assistant not found; verify manually if Cubase is managed another way' }

$scancodeSpecPath = Join-Path $PSScriptRoot 'keyboard\onishiMap.psd1'
try {
    $scancodeSpec = Import-ScancodeMapSpec -Path $scancodeSpecPath
    $expectedScancodeBytes = ConvertTo-ScancodeMapBytes -Mappings $scancodeSpec.Mappings
    $actualScancodeBytes = Get-InstalledScancodeMapBytes
    if (Compare-ScancodeMapBytes -Actual $actualScancodeBytes -Expected $expectedScancodeBytes) {
        Write-Ok "Keyboard Scancode Map matches $($scancodeSpec.Name) ($($scancodeSpec.Mappings.Count) mappings)"
    }
    elseif ($null -eq $actualScancodeBytes) {
        Write-WarnLocal 'Keyboard Scancode Map is not set; run platforms/windows-11/keyboard/applyScancodeMap.ps1 -Apply (elevated) and restart Windows.'
    }
    else {
        Write-WarnLocal "Keyboard Scancode Map differs from $($scancodeSpec.Name); inspect with platforms/windows-11/keyboard/applyScancodeMap.ps1"
    }
}
catch {
    Write-WarnLocal "Keyboard Scancode Map check failed: $($_.Exception.Message)"
}
$kanataBaseDir = Join-Path $env:LOCALAPPDATA 'pc-setup\kanata'
$kanataConfigPath = Join-Path $kanataBaseDir 'kanata-jis.kbd'
$kanataRefPath = Join-Path $kanataBaseDir 'SOURCE_REF'
$kanataTask = Get-ScheduledTask -TaskName 'PcSetupKanata' -ErrorAction SilentlyContinue
if ((Test-Path -LiteralPath $kanataConfigPath) -and (Test-Path -LiteralPath $kanataRefPath) -and $kanataTask) {
    $kanataRef = (Get-Content -LiteralPath $kanataRefPath -Raw).Trim()
    Write-Ok "Kanata configured (task PcSetupKanata, ref $kanataRef)"
}
else {
    Write-WarnLocal 'Kanata config or PcSetupKanata task missing; run platforms/windows-11/keyboard/installKanata.ps1'
}

gh auth status *> $null
if ($LASTEXITCODE -eq 0) {
    Write-Ok 'GitHub CLI authenticated'
}
else {
    Write-WarnLocal 'GitHub CLI is not authenticated'
}
if (-not (git config --get user.name)) { Write-WarnLocal 'effective Git user.name is not configured' }
if (-not (git config --get user.email)) { Write-WarnLocal 'effective Git user.email is not configured' }

Write-Host "`nTool ownership (which executable wins, who owns it, which version)"
# Answers three questions for each mise-managed tool, on two resolution paths:
#   1. activated shell (`mise activate pwsh`): the winner must be a mise install or
#      shim, and `mise which` must point at an installed binary.
#   2. non-activation path (`pwsh -NoProfile`, Scheduled Task, IDE, GUI launch):
#      the winner comes from the registry PATH only. A winner outside mise is a
#      known shadowing duplicate; it is reported as WARN with its path and is
#      never removed here (see platforms/windows-11/guide.md, "PATH ownership").
# Read-only: nothing is installed, activated in this session, or changed.
$miseCommand = Get-Command mise -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $miseCommand) {
    Write-Fail 'mise not found; cannot verify tool ownership'
}
else {
    # Project mise.toml files in the repo are untrusted from here; ownership is a
    # machine-global question, so every mise call below runs from the home dir.
    # The location is restored in `finally`, so no later exception can leak it.
    Push-Location $env:USERPROFILE
    try {
        $miseData = if ($env:MISE_DATA_DIR) { $env:MISE_DATA_DIR } else { Join-Path $env:LOCALAPPDATA 'mise' }
        $miseOwnedPattern = '^' + [regex]::Escape($miseData.TrimEnd('\')) + '\\(shims|installs)\\'
        # Command names, not mise keys. platforms/windows-11 CI asserts each name
        # maps to a mise.global.toml [tools] key (with an alias for names such as
        # ripgrep -> rg), so this list cannot silently drift from the config.
        $ownershipTools = @('gh', 'node', 'python', 'nvim', 'rg', 'fd', 'jq', 'bat', 'claude', 'codex', 'opencode', 'devin', 'grok', 'pi')

        # Resolve every name in a child pwsh so the result does not depend on how
        # this script was started. The child prints `name|path|path|...` lines.
        $resolveScript = @'
param($Names, $Activate)
Set-Location $env:USERPROFILE
if ($Activate) { mise activate pwsh | Out-String | Invoke-Expression }
else {
    # Rebuild PATH from the registry only: what a Scheduled Task, an IDE or a
    # GUI launch sees. The parent session PATH may already carry mise entries.
    $env:Path = ((
        [Environment]::GetEnvironmentVariable('Path', 'Machine'),
        [Environment]::GetEnvironmentVariable('Path', 'User')
    ) -join ';')
    $env:Path = [Environment]::ExpandEnvironmentVariables($env:Path)
}
foreach ($n in $Names) {
    $all = @(Get-Command $n -All -CommandType Application -ErrorAction SilentlyContinue | ForEach-Object { $_.Source })
    "$n|" + ($all -join '|')
}
'@
        $resolveFile = Join-Path ([System.IO.Path]::GetTempPath()) "pc-setup-resolve-$([guid]::NewGuid()).ps1"
        $resolveErrFile = Join-Path ([System.IO.Path]::GetTempPath()) "pc-setup-resolve-$([guid]::NewGuid()).err"
        # Assigned before the try blocks so every later read is defined even when
        # resolution or the version read fails (StrictMode would otherwise throw).
        $currentVersions = @{}
        $resolved = @{ activated = @{}; registry = @{} }
        $modeOk = @{ activated = $false; registry = $false }

        try {
            Set-Content -LiteralPath $resolveFile -Value $resolveScript -Encoding UTF8
            $pwshCommand = Get-Command pwsh -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
            if (-not $pwshCommand) { throw 'pwsh not found' }
            $pwshForChild = $pwshCommand.Source

            foreach ($mode in 'activated', 'registry') {
                $activate = if ($mode -eq 'activated') { '$true' } else { '$false' }
                # stderr goes to a file: a crashed child must be reported with its
                # exit code, not misread as "every tool is unresolved".
                $lines = @(& $pwshForChild -NoProfile -Command "& '$resolveFile' -Names @($(($ownershipTools | ForEach-Object { "'$_'" }) -join ',')) -Activate $activate" 2>$resolveErrFile)
                $childExit = $LASTEXITCODE
                if ($childExit -ne 0) {
                    $childErr = @(Get-Content -LiteralPath $resolveErrFile -ErrorAction SilentlyContinue | Select-Object -First 3) -join ' | '
                    Write-Fail "tool ownership: the $mode resolution child exited $childExit; no results for this mode. stderr: $childErr"
                    continue
                }
                foreach ($line in $lines) {
                    $parts = ([string]$line) -split '\|'
                    $resolved[$mode][$parts[0]] = @($parts | Select-Object -Skip 1 | Where-Object { $_ })
                }
                $modeOk[$mode] = $true
            }

            try {
                $current = (& mise ls --current --json 2>$null) -join "`n" | ConvertFrom-Json
                foreach ($prop in $current.PSObject.Properties) {
                    $entry = @($prop.Value) | Select-Object -First 1
                    if ($entry -and $entry.PSObject.Properties['version']) { $currentVersions[$prop.Name] = [string]$entry.version }
                }
            }
            catch { Write-WarnLocal "mise ls --current --json could not be read: $($_.Exception.Message)" }

            # Registry (non-activation) resolution is evaluated first and for every
            # name, so a failed activated check can never hide it.
            $shadowing = New-Object System.Collections.Generic.List[string]
            if ($modeOk['registry']) {
                foreach ($name in $ownershipTools) {
                    $registryWinner = $resolved['registry'][$name] | Select-Object -First 1
                    if ($registryWinner -and $registryWinner -notmatch $miseOwnedPattern) {
                        [void]$shadowing.Add("$name -> $registryWinner")
                    }
                    elseif (-not $registryWinner) {
                        [void]$shadowing.Add("$name -> (unresolved without activation)")
                    }
                }
            }

            if ($modeOk['activated']) {
                foreach ($name in $ownershipTools) {
                    $activatedWinner = $resolved['activated'][$name] | Select-Object -First 1
                    $whichOutput = (& mise which $name 2>$null | Select-Object -First 1)
                    $whichPath = if ($whichOutput) { [string]$whichOutput } else { $null }

                    if (-not $activatedWinner) { Write-Fail "$name does not resolve in an activated shell"; continue }
                    if ($activatedWinner -notmatch $miseOwnedPattern) {
                        Write-Fail "$name wins from $activatedWinner in an activated shell; expected a mise install or shim"
                    }
                    elseif (-not $whichPath -or -not (Test-Path -LiteralPath $whichPath)) {
                        Write-Fail "$name resolves to mise ($activatedWinner) but `mise which $name` has no installed binary"
                    }
                    else {
                        $versionText = ''
                        $versionEntry = $currentVersions.Keys | Where-Object { $_ -eq $name -or $_ -match "[:/]$([regex]::Escape($name))$" -or $_ -match "[:/]$([regex]::Escape($name))-" } | Select-Object -First 1
                        if ($versionEntry) { $versionText = " (mise $versionEntry $($currentVersions[$versionEntry]))" }
                        Write-Ok "$name activated -> $activatedWinner [mise]$versionText"
                    }
                }
            }

            if (-not $modeOk['registry']) {
                # The FAIL above already says why; do not print an OK for unknowns.
            }
            elseif ($shadowing.Count -gt 0) {
                # mise is the single owner (ADR-0025): a non-mise winner is a real
                # defect, not an accepted duplicate, because scheduled tasks, IDEs
                # and GUI launches all take this path. Point at the fix instead of
                # asking the reader to uninstall by hand.
                Write-Fail ("without mise activation (pwsh -NoProfile, Scheduled Task, IDE) these tools resolve outside mise: $($shadowing -join '; '). " +
                    'Removing the redundant Machine PATH entry is what fixes this: pwsh -NoProfile -File platforms/windows-11/paths/misePathOwnership.ps1 (plan), then -Apply from an elevated shell. Entries that also serve a command mise does not provide are reported as keep and need their own installer removed.')
            }
            else {
                Write-Ok 'every checked tool resolves to mise even without activation'
            }
        }
        catch {
            Write-Fail "tool ownership check failed: $($_.Exception.Message)"
        }
        finally {
            Remove-Item -LiteralPath $resolveFile, $resolveErrFile -ErrorAction SilentlyContinue
        }

        # Rust is project-scoped (ADR-0031): no machine-global toolchain is
        # expected, but a project mise.toml may still install one. Legacy Rust
        # homes are orphaned but inert once RUSTUP_HOME/CARGO_HOME live under
        # the mise data dir; they are retained until a reviewed removal
        # (platforms/windows-11/guide.md), so this is informational only.
        foreach ($legacy in (Join-Path $env:USERPROFILE '.rustup'), (Join-Path $env:USERPROFILE '.cargo')) {
            if (Test-Path -LiteralPath $legacy) { Write-WarnLocal "legacy Rust home $legacy is present (informational): retained on purpose; removal procedure in platforms/windows-11/guide.md" }
        }

        # Executability, not mere presence. A mise npm install can resolve on PATH
        # and still fail at run time when its internal dependency tree under
        # `node_modules/.mise/<pkg>@<ver>` is incomplete: `Get-Command devin`
        # succeeded while `devin --version` exited with "the devin-win32-x64
        # package is not installed". `mise install` reports such an install as
        # already installed and does not repair it, so this class of breakage goes
        # unnoticed unless the tool is actually executed. Each entry names the
        # mise key so a failure points at the repair (`mise install <key> --force`).
        $executableTools = @(
            @{ key = 'node';        command = 'node';     args = @('--version') },
            @{ key = 'python';      command = 'python';   args = @('--version') },
            @{ key = 'bun';         command = 'bun';      args = @('--version') },
            @{ key = 'pnpm';        command = 'pnpm';     args = @('--version') },
            @{ key = 'gh';          command = 'gh';       args = @('--version') },
            @{ key = 'infisical';   command = 'infisical'; args = @('--version') },
            @{ key = 'claude';      command = 'claude';   args = @('--version') },
            @{ key = 'codex';       command = 'codex';    args = @('--version') },
            @{ key = 'github:anomalyco/opencode'; command = 'opencode'; args = @('--version') },
            @{ key = 'npm:devin';   command = 'devin';    args = @('--version') },
            @{ key = 'grok';        command = 'grok';     args = @('version') },
            @{ key = 'npm:knip';    command = 'knip';     args = @('--version') },
            @{ key = 'github:earendil-works/pi'; command = 'pi'; args = @('--version') },
            @{ key = 'npm:@deepseek-ai/dsh'; command = 'dsh'; args = @('--version') },
            @{ key = 'worktrunk';   command = 'wt';       args = @('--version') },
            @{ key = 'oh-my-pi';    command = 'omp';      args = @('--version') },
            @{ key = 'ripgrep';     command = 'rg';       args = @('--version') },
            @{ key = 'fd';          command = 'fd';       args = @('--version') },
            @{ key = 'jq';          command = 'jq';       args = @('--version') },
            @{ key = 'bat';         command = 'bat';      args = @('--version') },
            @{ key = 'fzf';         command = 'fzf';      args = @('--version') },
            @{ key = 'gdu';         command = 'gdu';      args = @('--version') },
            @{ key = 'shellcheck';  command = 'shellcheck'; args = @('--version') },
            @{ key = 'neovim';      command = 'nvim';     args = @('--version') },
            @{ key = 'github:herdrdev/herdr'; command = 'herdr'; args = @('--version') },
            @{ key = 'github:alibaba/open-code-review'; command = 'ocr'; args = @('--version') }
        )
        $execBroken = New-Object System.Collections.Generic.List[string]
        foreach ($tool in $executableTools) {
            if (-not (Get-Command $tool.command -CommandType Application -ErrorAction SilentlyContinue)) {
                # A tool this machine does not have is covered by the ownership
                # section above; only an unresolved command is reported here when
                # it should have resolved, so record it and continue.
                [void]$execBroken.Add("$($tool.key): '$($tool.command)' does not resolve")
                continue
            }
            # Run with stderr captured: a launcher that fails prints its reason
            # there, and that reason is the actionable part of the report.
            $previous = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            try {
                $output = @(& $tool.command @($tool.args) 2>&1)
                $code = $LASTEXITCODE
            }
            finally { $ErrorActionPreference = $previous }
            if ($code -ne 0) {
                $reason = (@($output | Select-Object -First 2) -join ' ') -replace '\s+', ' '
                if ($reason.Length -gt 200) { $reason = $reason.Substring(0, 200) + '...' }
                [void]$execBroken.Add("$($tool.key): '$($tool.command) $($tool.args -join ' ')' exited $code ($reason.Trim())")
            }
        }
        if ($execBroken.Count -eq 0) {
            Write-Ok "every declared tool starts (checked $($executableTools.Count) commands, not just resolution)"
        }
        else {
            foreach ($broken in $execBroken) {
                Write-Fail "declared tool does not run: $broken. A mise npm install whose internal dependency tree is incomplete still reports as installed and is not repaired by a plain 'mise install'; reinstall that tool with 'mise install <key> --force'."
            }
        }

        # Orphan shims: a shim whose tool has no active version fails at run time
        # with "No version is set for shim". Every shim must resolve to an installed tool.
        $shimDir = Join-Path $miseData 'shims'
        if (Test-Path -LiteralPath $shimDir) {
            $orphans = New-Object System.Collections.Generic.List[string]
            foreach ($shim in Get-ChildItem -LiteralPath $shimDir -Filter '*.exe' -ErrorAction SilentlyContinue) {
                $shimName = [System.IO.Path]::GetFileNameWithoutExtension($shim.Name)
                # Capture the whole output before reading the exit code:
                # `Select-Object -First 1` stops the pipeline early and leaves
                # $LASTEXITCODE unreliable.
                # Windows PowerShell 5.1 turns native stderr into a terminating
                # error while ErrorActionPreference is Stop, so relax it for this call.
                $previousPreference = $ErrorActionPreference
                $ErrorActionPreference = 'Continue'
                try {
                    $whichResult = @(& mise which $shimName 2>&1)
                    $whichExit = $LASTEXITCODE
                }
                finally { $ErrorActionPreference = $previousPreference }
                if ($whichExit -ne 0 -or -not $whichResult) { [void]$orphans.Add($shimName) }
            }
            if ($orphans.Count -gt 0) {
                Write-WarnLocal "orphan mise shims (no active version; declare the tool in mise.global.toml or remove the shim): $($orphans -join ', ')"
            }
            else {
                Write-Ok 'no orphan mise shims'
            }
        }
    }
    finally {
        Pop-Location
    }
}

Write-Host "`nResult: $Failures failure(s), $Warnings warning(s)"
if ($Failures -ne 0) { exit 1 }
