# Install the pinned rebuildup/hoxay-plugins set used by hoxay
# (pc-setup#239, rebuildup/hoxay#358).
#
# The fifteen plugins and their full commit SHAs mirror the contract pins in
# rebuildup/hoxay `docs/migration/contracts/plugins-boundary.md`
# @ release-0-6-0 (inbox v0.1.0, git v0.2.0, projects v0.3.0,
# checkpoints v0.4.0, automations v0.7.0, conversations/usage/artifacts/
# textgen/controls/secrets/mcp v0.5.0 @ d23205af, machines v0.1.0
# @ 08f96a4 — the RC pin-backport carrying the --socket/--session fix,
# hoxay-plugins#264) — the full set shipped in v0.6.0 — plus
# `handoff` v0.7.0 and `sessions` v0.1.0 @ release-0-13-0 head, pinned
# by hoxay's plugin-session.md / plugin-handoff.md contracts
# (hoxay-plugins#510; handoff needs `settle` + the native bin payload
# for the Agent Router portable-transfer path). Each
# plugin installs independently through the official
# `herdr plugin install --ref <sha>` path; state lives under herdr's own
# plugin directories, so reinstalling never loses organize state.
#
# Idempotent: a plugin already installed at the pinned commit is skipped;
# a different commit is re-installed at the pin. `-Check` only reports.
#
# Prerequisites: `herdr` on PATH (herdr >= 0.9.0) and `bun` on PATH —
# plugin manifest commands run `bun run`. Note that non-login ssh
# sessions may not carry the user PATH; run this from an interactive
# shell (rebuildup/hoxay#339).
#
# Usage: plugin-set.ps1 [-Check]
param([switch]$Check)

$ErrorActionPreference = "Stop"

function Log($msg) { Write-Host "[hoxay plugins] $msg" }
function Die($msg) { Write-Host "[hoxay plugins] ERROR: $msg" -ForegroundColor Red; exit 1 }

if (-not (Get-Command herdr -ErrorAction SilentlyContinue)) { Die "herdr not found on PATH" }
if (-not (Get-Command bun -ErrorAction SilentlyContinue)) { Die "bun not found on PATH (plugin commands run 'bun run')" }

# name|full commit SHA — keep in sync with plugins-boundary.md.
$Plugins = @(
  @{ Name = "inbox";         Sha = "414e87dea9faa5c221fb27508e5828f086849836" },
  @{ Name = "git";           Sha = "d0578307a856e53af210775f9cb95c9f593d6f87" },
  @{ Name = "projects";      Sha = "2dcb2abfa57b0adcf5d1109f76087e19b3dfae07" },
  @{ Name = "checkpoints";   Sha = "ae4f214c523d05128354a8c4ba493b62cd8e843f" },
  @{ Name = "automations";   Sha = "6c1cfa501323772e7c1c008c3dbcd7e364feb0b3" },
  @{ Name = "conversations"; Sha = "d23205af0cd2ff7dba25f72e1f3b872762a108ee" },
  @{ Name = "usage";         Sha = "d23205af0cd2ff7dba25f72e1f3b872762a108ee" },
  @{ Name = "artifacts";     Sha = "d23205af0cd2ff7dba25f72e1f3b872762a108ee" },
  @{ Name = "handoff";       Sha = "9427010ce823ffa57047945ba1f9f4205fe184f8" },
  @{ Name = "textgen";       Sha = "d23205af0cd2ff7dba25f72e1f3b872762a108ee" },
  @{ Name = "controls";      Sha = "d23205af0cd2ff7dba25f72e1f3b872762a108ee" },
  @{ Name = "secrets";       Sha = "d23205af0cd2ff7dba25f72e1f3b872762a108ee" },
  @{ Name = "machines";      Sha = "08f96a4d151f0edb72b61483376ff977177f92e8" },
  @{ Name = "mcp";           Sha = "d23205af0cd2ff7dba25f72e1f3b872762a108ee" },
  @{ Name = "sessions";      Sha = "9427010ce823ffa57047945ba1f9f4205fe184f8" }
)

# A failing `herdr plugin list` writes to stderr and leaves stdout empty.
# An empty stdout would parse into $null and make every plugin look
# MISSING — the check would report a false drift and a normal run would
# reinstall the whole set. Fail loudly instead (PowerShell 7 does not stop
# on a non-zero exit code with $ErrorActionPreference alone).
$listJson = herdr plugin list --json | Out-String
if ($LASTEXITCODE -ne 0) { Die "herdr plugin list failed (exit $LASTEXITCODE)" }
try {
  $listParsed = $listJson | ConvertFrom-Json
} catch {
  Die "herdr plugin list did not return JSON: $($_.Exception.Message)"
}
if (-not $listParsed -or -not $listParsed.result) { Die "herdr plugin list returned no result payload" }
# NOTE: PowerShell variables are case-insensitive — this must NOT be
# named $plugins or it overwrites the $Plugins pin table above.
$installedPlugins = $listParsed.result.plugins

$rc = 0
foreach ($p in $Plugins) {
  $pluginId = "rebuildup.$($p.Name)"
  $entry = $installedPlugins | Where-Object { $_.plugin_id -eq $pluginId } | Select-Object -First 1
  $have = $entry.source.resolved_commit
  if ($have -eq $p.Sha) {
    Log "$pluginId already at pin $($p.Sha.Substring(0,12))"
    continue
  }
  if ($Check) {
    if (-not $have) { Log "$pluginId MISSING (pin $($p.Sha.Substring(0,12)))" }
    else { Log "$pluginId at $($have.Substring(0,12)), pin is $($p.Sha.Substring(0,12))" }
    $rc = 1
    continue
  }
  Log "installing $pluginId @ $($p.Sha.Substring(0,12))"
  herdr plugin install "rebuildup/hoxay-plugins/plugins/$($p.Name)" --ref $p.Sha -y
  if ($LASTEXITCODE -ne 0) { Log "ERROR: install failed for $pluginId"; $rc = 1 }
}

exit $rc
