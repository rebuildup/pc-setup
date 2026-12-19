$ErrorActionPreference = 'Continue'
$out = 'C:\Users\rebui\src\pc-setup\.tmp-520'
New-Item -ItemType Directory -Force -Path $out | Out-Null

# 1. Process inventory: name, pid, ppid, session, creation, command line (redacted lightly)
Get-CimInstance Win32_Process |
  Select-Object ProcessId, ParentProcessId, SessionId, Name, CreationDate, CommandLine, ExecutablePath |
  Export-Csv -NoTypeInformation -Path (Join-Path $out 'processes.csv')

# 2. Console/terminal/shell related processes summary
$interesting = Get-CimInstance Win32_Process | Where-Object {
  $_.Name -match 'powershell|pwsh|cmd\.exe|conhost|openconsole|windowsterminal|wt\.exe|sshd|herdr|wezterm|alacritty|mintty|bash\.exe|wsl|node|bun|devin|claude|codex|opencode|cursor'
}
$interesting | Select-Object ProcessId, ParentProcessId, SessionId, Name, CreationDate, CommandLine |
  Format-List | Out-File (Join-Path $out 'interesting-processes.txt')

# 3. Scheduled tasks (non-Microsoft) with actions
Get-ScheduledTask | Where-Object { $_.TaskPath -notlike '\Microsoft*' } |
  ForEach-Object {
    $t = $_
    $t.Actions | ForEach-Object {
      [pscustomobject]@{ Task = $t.TaskName; Path = $t.TaskPath; State = $t.State;
        Execute = $_.Execute; Args = $_.Arguments }
    }
  } | Export-Csv -NoTypeInformation -Path (Join-Path $out 'scheduled-tasks.csv')

# 4. Services (non-Microsoft-ish, running or auto) related to agents/ssh/herdr
Get-CimInstance Win32_Service | Where-Object { $_.State -eq 'Running' -or $_.StartMode -eq 'Auto' } |
  Where-Object { $_.Name -notmatch '^(WdNisSvc|WinDefend|wscsvc|Sense|WdNisDrv|WdBoot|WdFilter|WdNisSvc|EventLog|RpcSs|RpcEptMapper|DcomLaunch|Power|Winmgmt|Schedule|ProfSvc|UserManager|SamSs|LanmanServer|LanmanWorkstation|Netlogon|Kdc|CryptSvc|Dnscache|Dhcp|NlaSvc|netprofm|Wcmsvc|WinHttpAutoProxySvc|WpnService|Audiosrv|AudioEndpointBuilder|BFE|mpssvc|WinRM|WdiServiceHost|WdiSystemHost|SDRSVC|SSDPSRV|upnphost|lmhosts|Win32Time|w32time|MSDTC|PolicyAgent|RasMan|RasAuto|seclogon|SENS|ShellHWDetection|Themes|UxSms|TabletInputService|TrkWks|WSearch|WMPNetworkSvc|WpnUserService|PrintNotify|PimIndexMaintenanceSvc|UnistoreSvc|UserDataSvc|DevicesFlow|CDPSvc|CDPUserSvc|OneSyncSvc|PimIndexMaintenanceSvc|RetailDemo|fhsvc|WbioSrvc|WdiServiceHost|WdiSystemHost|AJRouter|ALG|Appinfo|AppMgmt|AppReadiness|AssignedAccessManagerSvc|autotimesvc|BcastDVRUserService|BthAvctpSvc|bthserv|camsvc|CaptureService|CertPropSvc|ClipSVC|COMSysApp|ConsentUxUserSvc|CoreMessagingRegistrar|cphs|DeviceAssociationService|DevQueryBroker|diagsvc|DispBrokerDesktopSvc|DsmSvc|DsSvc|DusmSvc|EapHost|EFS|EmbeddedMode|EntAppSvc|EventSystem|fdPHost|FDResPub|FontCache|FrameServer|FrameServerMonitor|GameInputSvc|GoogleChromeElevationService|gpsvc|hidserv|HvHost|icssvc|InstallService|InventorySvc|IpxlatCfgSvc|KeyIso|KtmRm|LanmanServer|lfsvc|LicenseManager|lmhosts|LSM|MapsBroker|MMSvc|MSiSCSI|NaturalAuthentication|NcaSvc|NcbService|NcdAutoSetup|Netman|netprofm|NfsClnt|NfsRdr|NgcCtnrSvc|NgcSvc|NlaSvc|nsi|PcaSvc|PcaSvc|PeerDistSvc|PerfHost|PhoneSvc|PLAService|PlugPlay|PNRPsvc|PnrpSvc|Power|PrintWorkflow|ProfSvc|PushToInstall|QWAVE|RasAuto|RasMan|RemoteRegistry|RetailDemo|RmSvc|RpcEptMapper|RpcSs|SamSs|SCardSvr|ScDeviceEnum|Schedule|SCPolicySvc|SDRSVC|seclogon|SENS|SensorDataService|SensorService|SensrSvc|SessionEnv|SgrmBroker|SharedAccess|ShellHWDetection|shpamsvc|smphost|SmsRouter|SNMPTRAP|Spooler|SSDPSRV|ssh-agent|sshd|StateRepository|StorSvc|svsvc|swprv|SysMain|SystemEventsBroker|TapiSrv|TermService|TextInputManagementService|Themes|TieringEngineService|TimeBrokerSvc|TokenBroker|TrkWks|TrustedInstaller|tzautoupdate|UevAgentService|UmRdpService|UnistoreSvc|upnphost|UserDataSvc|UevAgentService|VacSvc|VaultSvc|vds|vmcompute|vmicguestinterface|vmicheartbeat|vmickvpexchange|vmicrdv|vmicshutdown|vmictimesync|vmicvmsession|vmicvss|VSS|W32Time|WaaSMedicSvc|WalletService|WarpJITSvc|wbengine|WbioSrvc|wcncsvc|Wcmsvc|WdBoot|WdFilter|WdiServiceHost|WdiSystemHost|WebClient|Wecsvc|WEPHOSTSVC|wercplsupport|WerSvc|WiaRpc|WinDefend|WinHttpAutoProxySvc|Winmgmt|WinRM|WinUsb|wisvc|WlanSvc|wlidsvc|wlpasvc|WManSvc|WMPNetworkSvc|workfolderssvc|WpcMonSvc|WPDBusEnum|WpnService|WpnUserService|wscsvc|WSearch|wuauserv|wudfsvc|XblAuthManager|XblGameSave|XboxGipSvc|XboxNetApiSvc)$' } |
  Select-Object Name, DisplayName, State, StartMode, PathName |
  Export-Csv -NoTypeInformation -Path (Join-Path $out 'services.csv')

# 5. SSH-related: sshd service config, listeners
Get-Service sshd, ssh-agent -ErrorAction SilentlyContinue | Format-List | Out-File (Join-Path $out 'ssh-services.txt')
Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
  Where-Object { $_.LocalPort -in 22,22222,3389,5985,5986 } |
  ForEach-Object {
    $proc = Get-Process -Id $_.OwningProcess -ErrorAction SilentlyContinue
    [pscustomobject]@{
      LocalAddress = $_.LocalAddress; LocalPort = $_.LocalPort
      OwningProcess = $_.OwningProcess; ProcessName = $proc.ProcessName
    }
  } | Format-Table -AutoSize | Out-File (Join-Path $out 'listeners.txt')

# 6. Interactive sessions / window stations
query session 2>&1 | Out-File (Join-Path $out 'sessions.txt')

# 7. Recent Security 4688 process creation events if auditing enabled (last 24h, shell-related)
try {
  Get-WinEvent -FilterHashtable @{ LogName='Security'; Id=4688; StartTime=(Get-Date).AddHours(-24) } -MaxEvents 2000 -ErrorAction Stop |
    Where-Object { $_.Message -match 'powershell|pwsh|cmd\.exe|conhost' } |
    Select-Object TimeCreated, @{n='Msg';e={($_.Message -split "`n" | Select-Object -First 12) -join ' | '}} |
    Export-Csv -NoTypeInformation -Path (Join-Path $out 'sec4688-shell.csv')
} catch {
  "Security 4688 query failed: $($_.Exception.Message)" | Out-File (Join-Path $out 'sec4688-shell.txt')
}

# 8. Application event log errors related to console/window (last 24h)
Get-WinEvent -FilterHashtable @{ LogName='Application'; StartTime=(Get-Date).AddHours(-24); Level=1,2,3 } -MaxEvents 300 -ErrorAction SilentlyContinue |
  Where-Object { $_.Message -match 'console|window|focus|powershell|pwsh|cmd' } |
  Select-Object TimeCreated, ProviderName, Id, @{n='Msg';e={($_.Message -split "`n" | Select-Object -First 6) -join ' | '}} |
  Format-List | Out-File (Join-Path $out 'app-events.txt')

# 9. WSL distros and state
wsl.exe -l -v 2>&1 | Out-File (Join-Path $out 'wsl.txt')

Write-Output "DONE -> $out"
