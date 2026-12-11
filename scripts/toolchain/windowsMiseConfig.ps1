# Renders the machine-global mise config for native Windows.
#
# mise.global.toml is the machine-wide config on every OS, and this file has to
# stay free of anything only one OS can honour. One setting cannot carry an `os`
# condition because it is a `[settings]` key rather than a tool or package, so it
# is rewritten into the Windows copy of the config instead:
#
#   * `credential_command` is executed by mise's *default inline shell*, which
#     is `sh -o errexit -c` on Unix and `cmd /c` on Windows. mise performs no
#     expansion of the command string itself; it only exports
#     MISE_CREDENTIAL_HOST into the child environment and lets the shell do it.
#     cmd.exe expands %VAR% and not $VAR, so the shared `$MISE_CREDENTIAL_HOST`
#     form reaches gh as the literal text `$MISE_CREDENTIAL_HOST` and the token
#     lookup fails there. Rewriting it to the `%MISE_CREDENTIAL_HOST%` form is
#     the only difference the two platforms need.
#
#   * mise installs `npm:` tools with its embedded aube package manager, whose
#     default isolated linker links every dependency through a junction under
#     `node_modules`. Windows RedirectionGuard refuses to traverse user-created
#     junctions ("the path cannot be traversed because it contains an untrusted
#     mount point"), so the installed CLI starts and then fails to resolve its
#     own optional dependency (devin, dsh). aube's `nodeLinker = "hoisted"`
#     writes real directories instead, and it keeps aube's supply-chain checks
#     active, unlike switching `npm.package_manager` to npm. The companion
#     `~/.config/aube/config.toml` is rendered by
#     Set-WindowsAubeNodeLinker below and written by
#     scripts/toolchain/applyGlobalMise.ps1.
#
# History: this renderer used to inject `disable_tools = ["rust"]` so Windows
# never let mise touch the (assumed) standalone rustup installation. That machine
# had no standalone rustup, so the guard only hid mise's own rustup + stable
# toolchain and made `cargo` unreachable. Rust is mise-managed on Windows too as
# of 2026-11-04; see platforms/windows-11/README.md. Since ADR-0031 rust left
# the machine-global set entirely and is project-scoped, but the homes below
# still unify where project-level rust installs put their toolchains.
#
# The functions here have no side effects and are dot-sourced by
# apply-global-mise.ps1 so that they can be exercised directly in CI.

Set-StrictMode -Version Latest

function Set-WindowsCredentialCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Text
    )

    $newline = if ($Text.Contains("`r`n")) { "`r`n" } else { "`n" }

    # `%MISE_CREDENTIAL_HOST%` is the form cmd.exe expands. The outer quotes are
    # a TOML literal string, so the inner ones need no escaping.
    $windowsCredentialCommand = "credential_command = 'gh auth token --hostname `"%MISE_CREDENTIAL_HOST%`"'"

    $inGithubSettings = $false
    $rewritten = $false

    $lines = foreach ($line in ($Text -split "`r?`n")) {
        # A `[table]` header both opens and closes a section, so anything other
        # than `[settings.github]` must turn the rewrite off again.
        if ($line -match '^\s*\[') {
            $inGithubSettings = $line -match '^\s*\[\s*settings\.github\s*\]'
            $line
        }
        elseif ($inGithubSettings -and $line -match '^\s*credential_command\s*=') {
            $rewritten = $true
            $windowsCredentialCommand
        }
        else {
            $line
        }
    }

    # No credential_command in the source means no policy to apply here; the
    # renderer must not invent one.
    if (-not $rewritten) { return $Text }

    return ($lines -join $newline)
}

# aube reads its user config from a fixed place: XDG_CONFIG_HOME wins when it
# is set, otherwise the Windows default is the user profile's `.config`
# directory, the same resolution the sibling tools of this family use
# (dotfiles script/guard-sync.ts). The apply script and the verify script must
# resolve the same path, or the apply writes a file the verify never reads and
# the machine reports the breakage forever.
# PC_SETUP_AUBE_CONFIG_FILE lets the contract tests address a temp file
# instead of the runner's own user config.
function Get-AubeConfigPath {
    [CmdletBinding()]
    param()

    if ($env:PC_SETUP_AUBE_CONFIG_FILE) { return $env:PC_SETUP_AUBE_CONFIG_FILE }
    if ($env:XDG_CONFIG_HOME) {
        return (Join-Path (Join-Path $env:XDG_CONFIG_HOME 'aube') 'config.toml')
    }
    # The user profile on Windows, the home directory elsewhere: the same
    # default the sibling tools of this family use (dotfiles
    # script/guard-sync.ts).
    $profile = if ($env:USERPROFILE) { $env:USERPROFILE } elseif ($env:HOME) { $env:HOME } else { $HOME }
    return (Join-Path (Join-Path (Join-Path $profile '.config') 'aube') 'config.toml')
}

# The npm: tools this repository declares. A mise key is `npm:<package>` and
# the package may carry a scope (`npm:@scope/name`), so the keys are read from
# the `[tools]` section of the shared config instead of being guessed. Only
# the top-level `[tools]` table holds them; a `[tools."..."]` table names a
# single tool and is not a declaration list.
function Get-MiseNpmToolKeys {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    $keys = [System.Collections.Generic.List[string]]::new()
    $inTools = $false
    foreach ($line in [System.IO.File]::ReadAllLines($Path)) {
        $trimmed = $line.Trim()
        if ($trimmed.StartsWith('[')) {
            $inTools = ($trimmed -eq '[tools]')
            continue
        }
        if (-not $inTools) { continue }
        if ($trimmed -match '^"?(npm:[^"]+?)"?\s*=') { $keys.Add($Matches[1]) }
    }
    return $keys
}

# aube reads user settings from `~/.config/aube/config.toml`; the embedded
# installer mise uses honours that file. Only a top-level key is meaningful:
# once a `[table]` header has appeared, later keys belong to that table, so a
# table-scoped `nodeLinker` is left alone. Windows needs `hoisted` because
# RedirectionGuard blocks traversal of the junctions the isolated linker
# creates (see the header). The function is idempotent and preserves every
# unrelated line.
function Set-WindowsAubeNodeLinker {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Text
    )

    $newline = if ($Text.Contains("`r`n")) { "`r`n" } else { "`n" }
    $setting = 'nodeLinker = "hoisted"'
    $lines = [System.Collections.Generic.List[string]]($Text -split "`r?`n")

    $inTable = $false
    $replaced = $false
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^\s*\[') {
            $inTable = $true
            continue
        }
        if (-not $inTable -and $lines[$i] -match '^\s*node[-_]?linker\s*=') {
            $lines[$i] = $setting
            $replaced = $true
        }
    }

    if (-not $replaced) {
        # A top-level key must precede the first table header, so prepend.
        $lines.Insert(0, $setting)
    }

    return ($lines -join $newline)
}

function ConvertTo-WindowsMiseConfig {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Text
    )

    $rendered = Set-WindowsCredentialCommand -Text $Text
    return Add-WindowsRustHomes -Text $rendered
}

# Windows keeps exactly one rustup home and one Cargo home, both owned by mise
# under %LOCALAPPDATA%\mise. Rust is project-scoped since ADR-0031, but a project
# mise.toml that declares rust still needs one stable home; `[env]` values cannot
# carry an `os` condition, and {{env.LOCALAPPDATA}} does not exist on
# Linux/macOS, so they are rendered here. `auto_install_disable_tools` keeps a
# shim from installing a toolchain by itself; install it explicitly with
# `mise install rust` in the project.
function Add-WindowsRustHomes {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Text
    )

    $newline = if ($Text.Contains("`r`n")) { "`r`n" } else { "`n" }
    $lines = [System.Collections.Generic.List[string]]($Text -split "`r?`n")

    $settingsAt = $lines.FindIndex({ param($l) $l -match '^\s*\[settings\]\s*$' })
    if ($settingsAt -ge 0 -and -not ($Text -match '(?m)^\s*auto_install_disable_tools\s*=')) {
        $lines.Insert($settingsAt + 1, 'auto_install_disable_tools = ["rust"]')
    }

    if (-not ($Text -match '(?m)^\s*\[env\]\s*$')) {
        while ($lines.Count -gt 0 -and $lines[$lines.Count - 1] -eq '') { $lines.RemoveAt($lines.Count - 1) }
        $lines.Add('')
        $lines.Add('[env]')
        foreach ($name in 'MISE_RUSTUP_HOME', 'RUSTUP_HOME') { $lines.Add("$name = '{{env.LOCALAPPDATA}}\mise\rustup'") }
        foreach ($name in 'MISE_CARGO_HOME', 'CARGO_HOME') { $lines.Add("$name = '{{env.LOCALAPPDATA}}\mise\cargo'") }
        $lines.Add('')
    }

    return ($lines -join $newline)
}