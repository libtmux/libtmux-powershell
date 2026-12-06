<#
.SYNOPSIS
Plan the Linux CI matrix from matrix.json and the event, or check the jobs that finished.

.DESCRIPTION
`plan` prints the plan and, when asked, appends workflow outputs and a job
summary. `edges` runs planned endpoint legs inside the build job, `reject` and
`old-daemon` run the consolidated refusal suites, and `gate` reads the NEEDS
environment variable, a `toJSON(needs)` document, and exits 1 when a job that
must have succeeded or been skipped did not.

Scopes: `edges` runs the oldest and newest supported release on every
PowerShell version, and is the default for a push, a pull request and a
dispatch. `full` runs endpoints on both PowerShell hosts, non-retired
intermediate minors and tmux master on the newest PowerShell, and both
consolidated refusal lanes, and is what a Gallery release is bound to. `custom`
runs only the tmux refs a dispatch names.

.EXAMPLE
pwsh -NoLogo -NoProfile -File scripts/plan-matrix/PlanMatrix.ps1 plan -EventName push
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)] [ValidateSet('plan', 'gate', 'edges', 'reject', 'old-daemon')] [string] $Action = 'plan',
    [string] $Manifest = (Join-Path $PSScriptRoot 'matrix.json'),
    # github.event_name
    [string] $EventName = '',
    [string] $Scope = '',
    [string] $TmuxRef = '',
    [string] $Pwsh = '',
    [string] $Tmate = '',
    # The GITHUB_OUTPUT file.
    [string] $GithubOutput,
    # The GITHUB_STEP_SUMMARY file.
    [string] $Summary,
    # Inputs for the edges action.
    [string] $MatrixJson = '',
    [string] $TmuxMapJson = '',
    [string] $PackageRoot = '',
    [string] $EvidenceRoot = '',
    [string] $DefaultPwshRoot = '',
    [string] $PowerShellInstallRoot = '',
    [string] $TargetsJson = '',
    [string] $ClientBinary = ''
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Import-Module (Join-Path $PSScriptRoot 'PlanMatrix.psm1') -Force

if ($Action -ceq 'gate') {
    $json = if ($env:NEEDS) { $env:NEEDS } else { '{}' }
    $problems = @(Test-GateNeeds ($json | ConvertFrom-Json -AsHashtable))
    foreach ($problem in $problems) { [Console]::Error.WriteLine("gate: $problem") }
    exit [int] ($problems.Count -gt 0)
}

if ($Action -ceq 'edges') {
    try {
        $matrixPayload = if ($MatrixJson) { $MatrixJson } else { [string] $env:MATRIX_JSON }
        $cells = ($matrixPayload | ConvertFrom-Json -AsHashtable).include
        $tmuxMap = if ($TmuxMapJson) {
            $TmuxMapJson | ConvertFrom-Json -AsHashtable
        } else {
            $map = @{}
            if ($env:EDGE_TMUX_0) { $map[$env:EDGE_TMUX_0] = [string] $env:EDGE_TMUX_0_BINARY }
            if ($env:EDGE_TMUX_1) { $map[$env:EDGE_TMUX_1] = [string] $env:EDGE_TMUX_1_BINARY }
            $map
        }
        $pkgRoot = if ($PackageRoot) { $PackageRoot } else { Join-Path $env:RUNNER_TEMP 'port-package' }
        $evRoot = if ($EvidenceRoot) { $EvidenceRoot } else { Join-Path $env:RUNNER_TEMP 'edges-evidence' }
        $pwshDefault = if ($DefaultPwshRoot) { $DefaultPwshRoot } else { Join-Path $env:RUNNER_TEMP 'powershell' }
        $pwshInstall = if ($PowerShellInstallRoot) { $PowerShellInstallRoot } else { [string] $env:RUNNER_TEMP }
        $repoRoot = Split-Path (Split-Path $PSScriptRoot)
        Invoke-EdgeMatrix -Cells $cells -TmuxMap $tmuxMap -PackageRoot $pkgRoot -EvidenceRoot $evRoot `
            -RepoRoot $repoRoot -DefaultPwshRoot $pwshDefault -PowerShellInstallRoot $pwshInstall
    } catch [InvalidOperationException] {
        [Console]::Error.WriteLine("edges: $($_.Exception.Message)")
        exit 1
    }
    exit 0
}

if ($Action -ceq 'reject' -or $Action -ceq 'old-daemon') {
    try {
        $pkgRoot = if ($PackageRoot) { $PackageRoot } else { Join-Path $env:RUNNER_TEMP 'port-package' }
        $pwshExe = if ($DefaultPwshRoot) { Join-Path $DefaultPwshRoot 'pwsh' } else { Join-Path $env:RUNNER_TEMP 'powershell/pwsh' }
        $repoRoot = Split-Path (Split-Path $PSScriptRoot)
        if ($Action -ceq 'reject') {
            $payload = if ($TargetsJson) { $TargetsJson } else { [string] $env:REJECT_JSON }
            $targets = @($payload | ConvertFrom-Json -AsHashtable)
            $tmuxMap = if ($TmuxMapJson) { $TmuxMapJson | ConvertFrom-Json -AsHashtable } else {
                $m = @{}
                if ($env:REJECT_TMUX_0) { $m[$env:REJECT_TMUX_0] = [string] $env:REJECT_TMUX_0_BINARY }
                if ($env:REJECT_TMUX_1) { $m[$env:REJECT_TMUX_1] = [string] $env:REJECT_TMUX_1_BINARY }
                $m
            }
            Invoke-RejectLane -Targets $targets -TmuxMap $tmuxMap -Pwsh $pwshExe -PackageRoot $pkgRoot -RepoRoot $repoRoot
        } else {
            $payload = if ($TargetsJson) { $TargetsJson } else { [string] $env:OLD_DAEMON_JSON }
            $targets = @($payload | ConvertFrom-Json -AsHashtable)
            $client = if ($ClientBinary) { $ClientBinary } else { [string] $env:CLIENT_BINARY }
            $tmuxMap = if ($TmuxMapJson) { $TmuxMapJson | ConvertFrom-Json -AsHashtable } else {
                $m = @{}
                if ($env:OLD_DAEMON_TMUX_0) { $m[$env:OLD_DAEMON_TMUX_0] = [string] $env:OLD_DAEMON_TMUX_0_BINARY }
                if ($env:OLD_DAEMON_TMUX_1) { $m[$env:OLD_DAEMON_TMUX_1] = [string] $env:OLD_DAEMON_TMUX_1_BINARY }
                $m
            }
            Invoke-OldDaemonLane -Targets $targets -TmuxMap $tmuxMap -ClientBinary $client -Pwsh $pwshExe -PackageRoot $pkgRoot -RepoRoot $repoRoot
        }
    } catch [InvalidOperationException] {
        [Console]::Error.WriteLine("${Action}: $($_.Exception.Message)")
        exit 1
    }
    exit 0
}

try {
    $plan = New-MatrixPlan -Manifest (Read-MatrixManifest $Manifest) -EventName $EventName -Scope $Scope `
        -TmuxRef $TmuxRef -Pwsh $Pwsh -Tmate $Tmate
} catch [InvalidOperationException] {
    [Console]::Error.WriteLine("plan: $($_.Exception.Message)")
    exit 1
}

ConvertTo-Json -InputObject $plan -Depth 6
$utf8 = [Text.UTF8Encoding]::new($false)
if ($GithubOutput) {
    $lines = (Get-PlanOutputs $plan).GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)`n" }
    [IO.File]::AppendAllText($GithubOutput, ($lines -join ''), $utf8)
}
if ($Summary) { [IO.File]::AppendAllText($Summary, (Get-PlanSummary $plan), $utf8) }
