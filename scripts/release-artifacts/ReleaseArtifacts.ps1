<#
.SYNOPSIS
Bind the release to the archives its validation tested.

.DESCRIPTION
Reads the release run, its jobs and its artifacts from the GitHub API with
GH_TOKEN, requires the full-scope CI jobs to have succeeded at the release
commit, and writes a receipt that names the one `port-package` artifact. It
appends `artifact_id` to the GITHUB_OUTPUT file for the download step.

`-ValidationArtifactId` identifies the approved archive of a completed
validation. Selection appends its `artifact_id` and `run_id` to GITHUB_OUTPUT.
After downloading with digest checks, call again with `-PackageRoot` to
check the archived CI provenance against that validation.

.EXAMPLE
pwsh -NoLogo -NoProfile -File scripts/release-artifacts/ReleaseArtifacts.ps1 `
    -RunId 123 -SourceCommit $env:GITHUB_SHA -Output receipt.json -GithubOutput $env:GITHUB_OUTPUT
#>
[CmdletBinding(DefaultParameterSetName = 'Current')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Current')]
    [ValidateRange(1, [long]::MaxValue)] [long] $RunId,
    [Parameter(Mandatory)] [string] $SourceCommit,
    [Parameter(Mandatory, ParameterSetName = 'Current')] [string] $Output,
    [Parameter(Mandatory, ParameterSetName = 'Current')]
    [Parameter(Mandatory, ParameterSetName = 'SelectRetained')] [string] $GithubOutput,
    [Parameter(Mandatory, ParameterSetName = 'SelectRetained')]
    [Parameter(Mandatory, ParameterSetName = 'VerifyRetained')]
    [ValidateRange(1, [long]::MaxValue)] [long] $ValidationArtifactId,
    [Parameter(Mandatory, ParameterSetName = 'VerifyRetained')] [string] $PackageRoot
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Import-Module (Join-Path $PSScriptRoot 'ReleaseArtifacts.psm1') -Force
if ($SourceCommit -cnotmatch '^[0-9a-f]{40}\z') { throw 'The source commit must be a full lowercase SHA.' }

try {
    if ($ValidationArtifactId) { $RunId = Get-ValidationRunId -ValidationArtifactId $ValidationArtifactId }
    $run = Read-GitHubApi "actions/runs/$RunId"
    $attempt = $run['run_attempt']
    if (!(($attempt -is [int] -or $attempt -is [long]) -and $attempt -gt 0)) { throw 'CI run has no valid attempt' }
    $jobs = Read-GitHubApi "actions/runs/$RunId/attempts/$attempt/jobs?per_page=100"
    $artifacts = Read-GitHubApi "actions/runs/$RunId/artifacts?per_page=100"
    $receiptArguments = @{
        Run = $run; Jobs = $jobs; Artifacts = $artifacts; SourceCommit = $SourceCommit; RunId = $RunId
    }
    if ($ValidationArtifactId) {
        $receiptArguments.ValidationArtifactId = $ValidationArtifactId
        $receiptArguments.RequiredJobs = @(Get-RequiredJobs -SourceCommit $SourceCommit)
    }
    $receipt = New-ReleaseReceipt @receiptArguments
    if ($PSCmdlet.ParameterSetName -eq 'VerifyRetained') {
        $provenance = Get-Content -LiteralPath (Join-Path $PackageRoot 'release-provenance.json') -Raw |
            ConvertFrom-Json -AsHashtable
        Assert-RetainedReleaseEvidence -Provenance $provenance -Validation $receipt -Artifacts $artifacts
        'PASS retained release provenance matches the completed validation'
        return
    }
} catch [InvalidOperationException] {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
$utf8 = [Text.UTF8Encoding]::new($false)
if ($PSCmdlet.ParameterSetName -eq 'SelectRetained') {
    [IO.File]::AppendAllText($GithubOutput, "artifact_id=$($receipt.artifactId)`nrun_id=$($receipt.runId)`n", $utf8)
    'PASS completed validation and retained package artifact provenance'
    return
}
$null = New-Item -ItemType Directory -Path (Split-Path -Parent ([IO.Path]::GetFullPath($Output))) -Force
[IO.File]::WriteAllText($Output, (ConvertTo-Json -InputObject $receipt -Depth 6) + "`n", $utf8)
[IO.File]::AppendAllText($GithubOutput, "artifact_id=$($receipt.artifactId)`n", $utf8)
'PASS CI source, Linux gates and package artifact provenance'
