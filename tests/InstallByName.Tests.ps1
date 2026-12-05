[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $PackageRoot,
    [Parameter(Mandatory)] [ValidateSet('LibTmux', 'LibTmux.Workspace')] [string] $ModuleName
)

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
    if (Test-Path -LiteralPath (Join-Path $moduleRoot 'LibTmux')) {
        throw 'The install must start in a profile without the core module.'
    }
    Install-PSResource -Name $ModuleName @install -TrustRepository -Quiet
    $module = Import-Module -Name $ModuleName -RequiredVersion $release.ModuleVersion -PassThru
    if ($module.ModuleBase -cne (Join-Path $moduleRoot "$ModuleName/$($release.ModuleVersion)")) {
        throw "$ModuleName loaded from outside its installed package."
    }
    if ($ModuleName -ceq 'LibTmux.Workspace') {
        $core = Get-Module -Name LibTmux
        if (!$core -or $core.ModuleBase -cne (Join-Path $moduleRoot "LibTmux/$($release.ModuleVersion)")) {
            throw 'Installing Workspace must supply the exact core module in the private profile.'
        }
    }
    "PASS installed and imported $ModuleName $($module.Version) by name on PowerShell $($PSVersionTable.PSVersion) with PSResourceGet $($manager.Version)"
} finally { Stop-ResourceFeed $feed }
