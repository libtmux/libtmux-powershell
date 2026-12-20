<#
.SYNOPSIS
Check that the workflows follow the plan, the release gate and the shared-action rules.

.DESCRIPTION
Reads `.github/workflows/*.yml` as text and exits 1 if it finds a problem.
`ci.yml` must use the plan and keep the job names the release gate expects.
`release.yml` must verify the archives from its full CI or an explicitly
selected validation artifact. `docs-preview-cleanup.yml` must run on
`pull_request` closed, for a same-repository pull request only. Workflows must
pin shared libtmux actions to full commit SHAs and use the shared action for
apt-get. They cannot use Python.

.EXAMPLE
pwsh -NoLogo -NoProfile -File scripts/check-workflows/CheckWorkflows.ps1
#>
[CmdletBinding()]
param([string] $Root = (Split-Path (Split-Path $PSScriptRoot)))

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Import-Module (Join-Path $PSScriptRoot 'CheckWorkflows.psm1') -Force

$problems = @(Test-RepositoryWorkflows $Root)
foreach ($problem in $problems) { [Console]::Error.WriteLine($problem) }
if ($problems.Count) { exit 1 }
'PASS workflows follow the plan, the release gate and the shared-action rules'
