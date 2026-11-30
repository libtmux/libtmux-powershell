[CmdletBinding()]
param([Parameter(Mandatory)] [string] $PackageRoot)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. "$PSScriptRoot/support/Sandbox.ps1"
. "$PSScriptRoot/support/ResourceFeed.ps1"
Assert-TestSandbox

$moduleRoot = Join-Path $env:HOME '.local/share/powershell/Modules'
if ([IO.Path]::GetDirectoryName($env:HOME) -cne $env:TMUX_TMPDIR -or
    ($env:PSModulePath -split [IO.Path]::PathSeparator)[0] -cne $moduleRoot) {
    throw 'Run the by-name install with eng/Test.ps1 to give PSResourceGet a private user profile.'
}

$packageManager = 'Microsoft.PowerShell.PSResourceGet'
$manager = Import-Module "$PSHOME/Modules/$packageManager/$packageManager.psd1" -PassThru
$release = & "$PSScriptRoot/../eng/ReleaseVersion.ps1"
$feed = Start-ResourceFeed -PackageRoot $PackageRoot -Version $release.PackageVersion
try {
    Register-PSResourceRepository -Name LibTmuxTest -Uri $feed.Uri -ApiVersion V2 -Trusted
    $install = @{
        Version = $release.PackageVersion
        Repository = 'LibTmuxTest'
        Prerelease = [bool] $release.Prerelease
        Scope = 'CurrentUser'
    }
    foreach ($name in 'LibTmux', 'LibTmux.Workspace') {
        Install-PSResource -Name $name @install -TrustRepository -Quiet
        $module = Import-Module -Name $name -RequiredVersion $release.ModuleVersion -PassThru
        if ($module.ModuleBase -cne (Join-Path $moduleRoot "$name/$($release.ModuleVersion)")) {
            throw "$name loaded from outside its installed package."
        }
        "PASS installed and imported $name $($module.Version) by name on PowerShell $($PSVersionTable.PSVersion) with PSResourceGet $($manager.Version)"
    }
} finally { Stop-ResourceFeed $feed }
