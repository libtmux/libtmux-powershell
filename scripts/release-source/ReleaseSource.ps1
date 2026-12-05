<#
.SYNOPSIS
Resolve the commit a Gallery release publishes and check the release tag.

.DESCRIPTION
With -Commit, an optional annotated release tag must point at that commit.
With -FromTag, resolve the required annotated tag for a retained validation.
Both modes append `commit=<sha>` to GITHUB_OUTPUT.

.EXAMPLE
pwsh -NoLogo -NoProfile -File scripts/release-source/ReleaseSource.ps1 `
    -Tag v0.1.2 -Commit $env:GITHUB_SHA -GithubOutput $env:GITHUB_OUTPUT
#>
[CmdletBinding(DefaultParameterSetName = 'Run')]
param(
    [string] $Tag = '',
    [Parameter(Mandatory, ParameterSetName = 'Run')] [string] $Commit,
    [Parameter(Mandatory, ParameterSetName = 'Retained')] [switch] $FromTag,
    # The GITHUB_OUTPUT file.
    [Parameter(Mandatory)] [string] $GithubOutput
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Import-Module (Join-Path $PSScriptRoot 'ReleaseSource.psm1') -Force

try {
    $source = if ($FromTag) { Get-ReleaseTagCommit $Tag } else { Resolve-ReleaseSource -Commit $Commit -Tag $Tag }
} catch [InvalidOperationException] {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
[IO.File]::AppendAllText($GithubOutput, "commit=$source`n", [Text.UTF8Encoding]::new($false))
"Release source $source"
