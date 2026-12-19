# Install, configure, and register Windows Kanata (winIOv2 v1.13.0+) with the
# pinned rebuildup/key-map-kanata win/kanata-jis.kbd configuration.
#
#   installKanata.ps1              install binary + config + logon task + start
#   installKanata.ps1 -NoStart     install binary + config + logon task only
#   installKanata.ps1 -Uninstall   stop process and remove scheduled task
#
# Windows PowerShell 5.1 and PowerShell 7 compatible. Pure ASCII.
[CmdletBinding()]
param(
    [switch]$NoStart,
    [switch]$Uninstall
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$kanataVersion = '1.13.0'
$configRef = '06ac19ecf0da47c1c197a8eb3a54a5c9e191e195'
$configUrl = "https://raw.githubusercontent.com/rebuildup/key-map-kanata/$configRef/win/kanata-jis.kbd"
$taskName = 'PcSetupKanata'
$marker = 'managed-by: rebuildup/pc-setup platforms/windows-11/keyboard/installKanata.ps1'

$baseDir = Join-Path $env:LOCALAPPDATA 'pc-setup\kanata'
$binDir = Join-Path $baseDir 'bin'
$configPath = Join-Path $baseDir 'kanata-jis.kbd'
$sourceRefPath = Join-Path $baseDir 'SOURCE_REF'

function Get-HostArchTag {
    $arch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
    switch -Regex ($arch) {
        '^ARM64$' { return 'arm64' }
        '^AMD64$' { return 'x64' }
        default { throw "Unsupported Windows architecture for Kanata: $arch" }
    }
}

function Get-ManagedTask {
    Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
}

function Test-ManagedTask {
    param($Task)
    if ($null -eq $Task) { return $false }
    return ([string]$Task.Description).Contains($marker)
}

if ($Uninstall) {
    $existing = Get-ManagedTask
    if ($null -ne $existing -and -not (Test-ManagedTask $existing)) {
        throw "Refusing to remove unmanaged scheduled task: $taskName"
    }
    Get-Process -Name 'kanata_windows_*' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
    Write-Host "Removed scheduled task $taskName"
    exit 0
}

$archTag = Get-HostArchTag
$guiExeName = "kanata_windows_gui_winIOv2_${archTag}.exe"
$ttyExeName = "kanata_windows_tty_winIOv2_${archTag}.exe"
$guiExePath = Join-Path $binDir $guiExeName
$ttyExePath = Join-Path $binDir $ttyExeName
$releaseUrl = "https://github.com/jtroo/kanata/releases/download/v${kanataVersion}/windows-binaries-${archTag}.zip"

New-Item -ItemType Directory -Path $baseDir, $binDir -Force | Out-Null

# 1. Ensure pinned Kanata winIOv2 binary (v1.13.0) is installed.
$needsBinary = $true
if ((Test-Path -LiteralPath $guiExePath) -and (Test-Path -LiteralPath $ttyExePath)) {
    $verOut = (& $ttyExePath --version 2>&1 | Out-String)
    if ($LASTEXITCODE -eq 0 -and $verOut.Contains($kanataVersion)) {
        $needsBinary = $false
    }
}

if ($needsBinary) {
    Write-Host "==> Installing Kanata v$kanataVersion ($archTag winIOv2)"
    $tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) "pc-setup-kanata-$([guid]::NewGuid())"
    $zipPath = Join-Path $tempRoot "kanata-$kanataVersion.zip"
    $extractDir = Join-Path $tempRoot 'extract'
    New-Item -ItemType Directory -Path $tempRoot, $extractDir -Force | Out-Null
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri $releaseUrl -OutFile $zipPath -MaximumRedirection 10
        Expand-Archive -LiteralPath $zipPath -DestinationPath $extractDir -Force

        $srcGui = Get-ChildItem -LiteralPath $extractDir -Recurse -Filter $guiExeName | Select-Object -First 1
        $srcTty = Get-ChildItem -LiteralPath $extractDir -Recurse -Filter $ttyExeName | Select-Object -First 1
        if (-not $srcGui -or -not $srcTty) {
            throw "Expected $guiExeName and $ttyExeName in $releaseUrl"
        }

        # Stop running kanata before replacing binaries.
        Get-Process -Name 'kanata_windows_*' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        Copy-Item -LiteralPath $srcGui.FullName -Destination $guiExePath -Force
        Copy-Item -LiteralPath $srcTty.FullName -Destination $ttyExePath -Force
    }
    finally {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

$verCheck = (& $ttyExePath --version 2>&1 | Out-String).Trim()
if ($LASTEXITCODE -ne 0 -or -not $verCheck.Contains($kanataVersion)) {
    throw "Kanata version verification failed (expected $kanataVersion): $verCheck"
}

# 2. Fetch pinned win/kanata-jis.kbd and validate with --check before activating.
$needsConfig = $true
if ((Test-Path -LiteralPath $configPath) -and (Test-Path -LiteralPath $sourceRefPath)) {
    $existingRef = (Get-Content -LiteralPath $sourceRefPath -Raw).Trim()
    if ($existingRef -eq $configRef) {
        $needsConfig = $false
    }
}

if ($needsConfig) {
    Write-Host "==> Fetching pinned Kanata config ($configRef)"
    $tmpCfg = "$configPath.tmp"
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri $configUrl -OutFile $tmpCfg -MaximumRedirection 10

        $checkOut = (& $ttyExePath --check --cfg $tmpCfg 2>&1 | Out-String)
        if ($LASTEXITCODE -ne 0) {
            throw "Kanata config check failed for ${configUrl}:`n$checkOut"
        }

        Move-Item -LiteralPath $tmpCfg -Destination $configPath -Force
        Set-Content -LiteralPath $sourceRefPath -Value $configRef -Encoding ascii
    }
    finally {
        Remove-Item -LiteralPath $tmpCfg -Force -ErrorAction SilentlyContinue
    }
}
else {
    $checkOut = (& $ttyExePath --check --cfg $configPath 2>&1 | Out-String)
    if ($LASTEXITCODE -ne 0) {
        throw "Existing Kanata config failed --check:`n$checkOut"
    }
}

# 3. Register per-user logon Scheduled Task.
$userId = [Security.Principal.WindowsIdentity]::GetCurrent().Name
if (-not $userId) {
    throw 'Could not determine the current Windows identity.'
}

$existingTask = Get-ManagedTask
if ($null -ne $existingTask -and -not (Test-ManagedTask $existingTask)) {
    throw "Refusing to overwrite unmanaged scheduled task: $taskName"
}

$action = New-ScheduledTaskAction -Execute $guiExePath -Argument ('--cfg "' + $configPath + '"')
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $userId
$settings = New-ScheduledTaskSettingsSet `
    -StartWhenAvailable `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit ([TimeSpan]::Zero) `
    -RestartCount 3 `
    -RestartInterval (New-TimeSpan -Minutes 1)
$principal = New-ScheduledTaskPrincipal -UserId $userId -LogonType Interactive -RunLevel Limited

Register-ScheduledTask -TaskName $taskName -Action $action `
    -Trigger $trigger -Settings $settings -Principal $principal `
    -Description $marker -Force | Out-Null

Write-Host "Installed Kanata v$kanataVersion task $taskName (config: $configPath)"

# 4. Start Kanata immediately (or restart if binary/config was updated).
if (-not $NoStart) {
    $procName = [System.IO.Path]::GetFileNameWithoutExtension($guiExeName)
    $running = Get-Process -Name $procName -ErrorAction SilentlyContinue
    if ($running -and ($needsBinary -or $needsConfig)) {
        $running | Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep -Milliseconds 300
        $running = $null
    }
    if (-not $running) {
        Start-Process -FilePath $guiExePath -ArgumentList @('--cfg', $configPath) -WindowStyle Hidden
        Write-Host "Started $guiExeName with $configPath"
    }
    else {
        Write-Host "$guiExeName is already running."
    }
}
