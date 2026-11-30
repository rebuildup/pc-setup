# Restore the Windows PowerShell 5.1 module path.
#
# Windows PowerShell 5.1 inherits PowerShell 7's PSModulePath when the process
# is started from a PowerShell 7 session: the MSIX install of PowerShell 7
# registers its own module directory in the environment, and every child
# process inherits it. 5.1 then autoloads the PowerShell 7 module set and
# loses its own cmdlets, so `Get-FileHash` and `Import-PowerShellDataFile`
# disappear and every script that uses them fails with a "not recognized"
# error.
#
# The machine's own module path is the only one that carries the 5.1 modules.
# PowerShell 7 assembles its own module path at startup, so it is left alone.
function Reset-WindowsPowerShellModulePath {
    [CmdletBinding()]
    param()

    if ($PSVersionTable.PSVersion.Major -ge 7) { return $false }

    $machineModulePath = [Environment]::GetEnvironmentVariable('PSModulePath', 'Machine')
    if (-not $machineModulePath) { return $false }

    $env:PSModulePath = $machineModulePath
    return $true
}
