[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# A fresh Windows 11 install defaults Windows PowerShell 5.1 to Restricted,
# which allows `irm ... | iex` in memory but blocks local `.ps1` invocations.
# Scope Bypass to this process only so a clean-install bootstrap completes in
# one run without requiring manual Set-ExecutionPolicy intervention.
try {
    Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force -ErrorAction SilentlyContinue
}
catch { }

$RepoUrl = if ($env:PC_SETUP_REPO_URL) { $env:PC_SETUP_REPO_URL } else { 'https://github.com/rebuildup/pc-setup.git' }
$RepoRef = if ($env:PC_SETUP_REF) { $env:PC_SETUP_REF } else { 'main' }
$DeployDir = if ($env:PC_SETUP_DEPLOY_DIR) { $env:PC_SETUP_DEPLOY_DIR } else { Join-Path $env:LOCALAPPDATA 'pc-setup\deploy' }
$TargetDir = if ($env:PC_SETUP_DIR) { $env:PC_SETUP_DIR } else { $DeployDir }

function Resolve-FullPath {
    param([Parameter(Mandatory)][string]$Path)
    return [System.IO.Path]::GetFullPath($Path).TrimEnd('\', '/')
}

$sameDeployDir = (Resolve-FullPath $TargetDir) -ieq (Resolve-FullPath $DeployDir)
if ($RepoRef -ne 'main' -and (-not $env:PC_SETUP_DIR -or $sameDeployDir)) {
    throw 'non-main bootstrap requires a separate PC_SETUP_DIR'
}

function Write-Step {
    param([Parameter(Mandatory)][string]$Message)
    Write-Host "`n==> $Message"
}

function Refresh-Path {
    $machinePath = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
    $env:Path = @($machinePath, $userPath) -join ';'
}

function Get-WindowsArchitecture {
    $rawArch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
    switch -Regex ($rawArch) {
        '^ARM64$' { return 'Arm64' }
        '^AMD64$' { return 'X64' }
        default { return $rawArch }
    }
}

function Test-NotionInstalled {
    $wingetOutput = & winget list --id Notion.Notion --exact --accept-source-agreements --disable-interactivity 2>$null
    if ($LASTEXITCODE -eq 0 -and ($wingetOutput -join "`n") -notmatch 'No installed package found') {
        return $true
    }

    $appx = Get-AppxPackage -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match 'Notion' -or $_.PackageFullName -match 'Notion' } |
        Select-Object -First 1

    return [bool]$appx
}

function Install-NotionMsix {
    if (Test-NotionInstalled) {
        Write-Host 'ok      Notion already installed'
        return
    }

    $architecture = Get-WindowsArchitecture
    $downloadUrl = switch ($architecture) {
        'X64' { 'https://www.notion.com/desktop/windows-msix/download' }
        'Arm64' { 'https://www.notion.com/desktop/windows-msix-arm/download' }
        default {
            Write-Warning "Notion MSIX auto-install is unsupported on architecture: $architecture"
            return
        }
    }

    Write-Step "Installing Notion from official MSIX ($architecture)"

    $tempPath = Join-Path ([System.IO.Path]::GetTempPath()) "notion-$([guid]::NewGuid()).msix"
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri $downloadUrl -OutFile $tempPath -MaximumRedirection 10
        Add-AppxPackage -Path $tempPath -ErrorAction Stop

        if (-not (Test-NotionInstalled)) {
            throw 'Notion MSIX installation returned without a detectable installed package.'
        }

        Write-Host 'ok      Notion installed'
    }
    catch {
        Write-Warning "Notion could not be installed automatically from the official MSIX endpoint: $($_.Exception.Message)"
    }
    finally {
        Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
    }
}

function Install-StoreApps {
    $apps = @(
        @{ Id = '9PLM9XGG6VKS'; Name = 'ChatGPT'; AppxName = '' },
        @{ Id = '9PM860492SZD'; Name = 'Microsoft PC Manager'; AppxName = '^Microsoft\.MicrosoftPCManager$' }
    )

    foreach ($app in $apps) {
        # Adopt an existing install; winget --name alone can miss an MSIX.
        $output = & winget list --name $app.Name --accept-source-agreements --disable-interactivity 2>&1
        $installed = $LASTEXITCODE -eq 0 -and ($output -join "`n") -notmatch 'No installed package found'
        if (-not $installed -and $app.AppxName) {
            $installed = [bool](Get-AppxPackage -ErrorAction SilentlyContinue | Where-Object { $_.Name -match $app.AppxName })
        }
        if ($installed) {
            Write-Host "ok      $($app.Name) already installed"
            continue
        }

        Write-Step "Installing Microsoft Store app: $($app.Name)"
        & winget install --id $app.Id --exact --source msstore --accept-package-agreements --accept-source-agreements --disable-interactivity
        if ($LASTEXITCODE -ne 0) {
            Write-Warning "$($app.Name) could not be installed automatically. Store availability can depend on account/region."
        }
    }
}

function Invoke-OptionalPhase {
    param(
        [Parameter(Mandatory)][string]$Label,
        [Parameter(Mandatory)][string]$ScriptPath,
        [string[]]$Arguments = @()
    )

    if (-not (Test-Path -LiteralPath $ScriptPath)) {
        return
    }

    Write-Step $Label
    try {
        & $ScriptPath @Arguments
    }
    catch {
        Write-Warning "$Label failed: $($_.Exception.Message)"
    }
}

if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
    throw 'winget is required. Install/update Microsoft App Installer, then rerun bootstrap.ps1.'
}

if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
    Write-Step 'Installing Git'
    & winget install --id Git.Git --exact --source winget --accept-package-agreements --accept-source-agreements --disable-interactivity
    if ($LASTEXITCODE -ne 0) { throw "Git installation failed with exit code $LASTEXITCODE" }
    Refresh-Path
}

$mise = Get-Command mise -CommandType Application -All -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $mise) {
    Write-Step 'Installing mise'
    & winget install --id jdx.mise --exact --source winget --accept-package-agreements --accept-source-agreements --disable-interactivity
    if ($LASTEXITCODE -ne 0) { throw "mise installation failed with exit code $LASTEXITCODE" }
    Refresh-Path
    $mise = Get-Command mise -CommandType Application -All -ErrorAction SilentlyContinue | Select-Object -First 1
}

if (-not $mise) {
    throw 'mise was installed but is not visible on PATH. Open a new PowerShell and rerun bootstrap.ps1.'
}

$profileDir = Split-Path -Parent $PROFILE
if (-not (Test-Path -LiteralPath $profileDir)) {
    New-Item -ItemType Directory -Path $profileDir -Force | Out-Null
}
if (-not (Test-Path -LiteralPath $PROFILE)) {
    New-Item -ItemType File -Path $PROFILE -Force | Out-Null
}

$marker = '# >>> pc-setup mise >>>'
if (-not (Select-String -LiteralPath $PROFILE -SimpleMatch $marker -Quiet)) {
    Add-Content -LiteralPath $PROFILE -Value @'

# >>> pc-setup mise >>>
mise activate pwsh | Out-String | Invoke-Expression
# <<< pc-setup mise <<<
'@
}

$scriptPathProperty = $MyInvocation.MyCommand.PSObject.Properties['Path']
$scriptRoot = if ($scriptPathProperty -and $scriptPathProperty.Value) {
    Split-Path -Parent $scriptPathProperty.Value
}
else {
    $null
}

$useLocalCheckout = $false
if ($scriptRoot) {
    $localConfig = Join-Path $scriptRoot 'mise.toml'
    $localGit = Join-Path $scriptRoot '.git'
    $useLocalCheckout = (Test-Path -LiteralPath $localConfig) -and (Test-Path -LiteralPath $localGit)
}

if ($useLocalCheckout) {
    Write-Step 'Applying pc-setup from current checkout'
    $applyDir = $scriptRoot
}
else {
    Write-Step "Preparing pc-setup checkout ($RepoRef)"
    $parent = Split-Path -Parent $TargetDir
    New-Item -ItemType Directory -Path $parent -Force | Out-Null

    if (-not (Test-Path -LiteralPath $TargetDir)) {
        & git clone --branch $RepoRef --single-branch $RepoUrl $TargetDir
        if ($LASTEXITCODE -ne 0) {
            throw "pc-setup clone failed with exit code $LASTEXITCODE"
        }
    }
    elseif (-not (Test-Path -LiteralPath (Join-Path $TargetDir '.git'))) {
        throw "refusing to overwrite non-git path: $TargetDir"
    }
    else {
        $currentOrigin = (& git -C $TargetDir remote get-url origin 2>$null)
        if ($currentOrigin -ne $RepoUrl) {
            throw "existing checkout has unexpected origin: $currentOrigin"
        }

        $changes = @(& git -C $TargetDir status --porcelain 2>$null)
        if ($LASTEXITCODE -ne 0 -or $changes.Count -gt 0) { throw "refusing to update dirty or unreadable checkout: $TargetDir" }
        if ($sameDeployDir -and (& git -C $TargetDir branch --show-current) -ne 'main') { throw 'managed deployment must be on main' }

        Write-Step "Updating existing pc-setup checkout to $RepoRef"
        $remoteTrackingRef = "refs/remotes/origin/$RepoRef"
        $fetchRefSpec = "+refs/heads/${RepoRef}:$remoteTrackingRef"
        $configuredFetchSpecs = @(& git -C $TargetDir config --get-all remote.origin.fetch)

        if ($configuredFetchSpecs -notcontains $fetchRefSpec) {
            & git -C $TargetDir config --add remote.origin.fetch $fetchRefSpec
            if ($LASTEXITCODE -ne 0) { throw "git remote fetch configuration failed with exit code $LASTEXITCODE" }
        }

        & git -C $TargetDir fetch origin $fetchRefSpec
        if ($LASTEXITCODE -ne 0) { throw "git fetch failed with exit code $LASTEXITCODE" }

        & git -C $TargetDir show-ref --verify --quiet "refs/heads/$RepoRef"
        $localBranchExists = $LASTEXITCODE -eq 0

        if ($localBranchExists) {
            & git -C $TargetDir switch $RepoRef
        }
        else {
            & git -C $TargetDir switch --track -c $RepoRef "origin/$RepoRef"
        }
        if ($LASTEXITCODE -ne 0) { throw "git switch failed with exit code $LASTEXITCODE" }

        & git -C $TargetDir merge --ff-only "origin/$RepoRef"
        if ($LASTEXITCODE -ne 0) { throw "git fast-forward failed with exit code $LASTEXITCODE" }
        if ($sameDeployDir -and (& git -C $TargetDir rev-parse HEAD) -ne (& git -C $TargetDir rev-parse "origin/$RepoRef")) { throw 'managed deployment contains unpublished commits' }
    }

    $applyDir = $TargetDir
}

Push-Location $applyDir
try {
    & $mise bootstrap --yes
    if ($LASTEXITCODE -ne 0) {
        exit $LASTEXITCODE
    }
}
finally {
    Pop-Location
}

& (Join-Path $applyDir 'platforms\windows-11\desktop\installApps.ps1')
Install-NotionMsix
Install-StoreApps

# User PATH convergence (ADR-0021): drop the legacy .cargo\bin rustup proxy
# entry and guarantee the mise shims entry. HKCU only with a backup; a failure
# must not stop bootstrap -- verify.ps1 reports the resulting state.
$userPathScript = Join-Path $applyDir 'platforms\windows-11\paths\userPath.ps1'
if (Test-Path -LiteralPath $userPathScript) {
    try {
        & $userPathScript -Apply
        Refresh-Path
    }
    catch {
        Write-Warning "User PATH convergence failed: $($_.Exception.Message)"
    }
}

# Rex is in public beta and its Windows server still requires tester
# enrollment, so a failed install must not stop the rest of the bootstrap.
Invoke-OptionalPhase -Label 'Installing Rex' -ScriptPath (Join-Path $applyDir 'platforms\windows-11\install-rex.ps1')

# Register hourly convergence task and run initial convergence (dotfiles link,
# guard adopt, devices sync) so the machine reaches desired state on first run.
Invoke-OptionalPhase -Label 'Registering pc-setup converge task' -ScriptPath (Join-Path $applyDir 'platforms\windows-11\installConverge.ps1')
Invoke-OptionalPhase -Label 'Running initial Windows convergence' -ScriptPath (Join-Path $applyDir 'platforms\windows-11\converge.ps1')

# Register and start the detached herdr server daemon.
Invoke-OptionalPhase -Label 'Registering herdr server task' -ScriptPath (Join-Path $applyDir 'platforms\windows-11\herdr\install-server.ps1')
Invoke-OptionalPhase -Label 'Starting detached herdr server' -ScriptPath (Join-Path $applyDir 'platforms\windows-11\herdr\ensure-server.ps1')

# Install and start Windows Kanata (v1.13.0 winIOv2 + pinned kanata-jis.kbd).
Invoke-OptionalPhase -Label 'Configuring Windows Kanata' -ScriptPath (Join-Path $applyDir 'platforms\windows-11\keyboard\installKanata.ps1')

# Interactive and elevated phases run on real desktop machines, skipped in CI.
$runInteractive = (-not $env:CI) -and ($env:PC_SETUP_SKIP_INTERACTIVE -ne '1') -and [Environment]::UserInteractive
if ($runInteractive) {
    # Infisical login (if needed) + Tailscale node enrollment + Serve 2222/2223.
    Invoke-OptionalPhase -Label 'Configuring Tailscale via Infisical' -ScriptPath (Join-Path $applyDir 'platforms\windows-11\setup-tailscale.ps1')

    # Single UAC elevation for OpenSSH Server capability, HKLM Scancode Map
    # (Onishi + F1/CapsLock), and SYSTEM/User recovery watchdog tasks.
    Invoke-OptionalPhase -Label 'Applying elevated Windows settings (OpenSSH Server + Scancode Map + Watchdog)' `
        -ScriptPath (Join-Path $applyDir 'platforms\windows-11\monitor\applyElevated.ps1') `
        -Arguments @('-Elevate')

    # User-level herdr SSH listener (binds Tailscale IPv4:22222; requires sshd.exe
    # ensured by applyElevated.ps1 above).
    Invoke-OptionalPhase -Label 'Installing herdr SSH listener' -ScriptPath (Join-Path $applyDir 'platforms\windows-11\ssh\install-listener.ps1')

    # Final read-only verification report.
    Invoke-OptionalPhase -Label 'Verifying Windows 11 setup' -ScriptPath (Join-Path $applyDir 'platforms\windows-11\verify.ps1')
}

Write-Host "`npc-setup Windows bootstrap complete. Reboot Windows once if Scancode Map was newly applied."
