# Proves a release binds only to a trusted, complete, same-source CI run, and
# that each way the proof can fail is refused.
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Import-Module (Join-Path $PSScriptRoot '../ReleaseArtifacts.psm1') -Force
Import-Module (Join-Path $PSScriptRoot '../../plan-matrix/PlanMatrix.psm1') -Force

$repository = 'libtmux/libtmux-powershell'
$source = 'a' * 40
$runId = 123
$bareNames = @(
    'plan', 'build and pack PowerShell modules'
    foreach ($shell in '7.4.20', '7.6.10') { foreach ($tmux in '3.3a', '3.4', '3.5', '3.6', '3.7a', '3.7b', '3.7c', '3.8', 'master') { "PowerShell $shell / tmux $tmux" } }
    'PowerShell 7.4.20 / tmux 3.2a rejected', 'PowerShell 7.4.20 / tmux 3.3 rejected'
    'PowerShell 7.4.20 / tmux 3.0a daemon behind a 3.3a client', 'PowerShell 7.4.20 / tmux 3.1c daemon behind a 3.3a client'
    'powershell gate'
)
# The release workflow calls ci.yml from a job named ci, and GitHub lists the
# called jobs as "<calling job> / <called job>".
$names = @($bareNames | ForEach-Object { "ci / $_" })

function Copy-Deep($Value) { ConvertTo-Json -InputObject $Value -Depth 10 | ConvertFrom-Json -AsHashtable }

function Assert-That([bool] $Condition, [string] $Message) {
    if (!$Condition) { throw $Message }
}

function New-Job([int] $Index, [string] $Name, [string] $Status = 'completed', $Conclusion = 'success') {
    @{ id = $Index + 1; run_id = $runId; run_attempt = 1; head_sha = $source; name = $Name; status = $Status; conclusion = $Conclusion }
}

# The called jobs, then the release job that is running this check.
function New-Jobs([string[]] $Names) {
    $rows = [Collections.Generic.List[object]]::new()
    for ($index = 0; $index -lt $Names.Count; $index++) { $rows.Add((New-Job $index $Names[$index])) }
    $rows.Add((New-Job $rows.Count 'gallery' 'in_progress' $null))
    @{ total_count = $rows.Count; jobs = $rows }
}

function New-Fixture {
    $repo = @{ id = 456; full_name = $repository }
    @{
        Run       = @{
            id = $runId; repository = $repo; head_repository = $repo.Clone(); path = '.github/workflows/release.yml'
            event = 'workflow_dispatch'; head_branch = 'master'; head_sha = $source; status = 'in_progress'
            conclusion = $null; run_attempt = 1
        }
        Jobs      = New-Jobs $names
        Artifacts = @{
            total_count = 1
            artifacts   = @(@{
                    id = 789; name = 'port-package'; expired = $false; digest = 'sha256:' + ('b' * 64)
                    workflow_run = @{ id = $runId; head_sha = $source; head_branch = 'master'; repository_id = 456; head_repository_id = 456 }
                })
        }
    }
}

function Get-Receipt($Fixture, [long] $ValidationArtifactId) {
    $arguments = @{
        Run = $Fixture.Run; Jobs = $Fixture.Jobs; Artifacts = $Fixture.Artifacts
        SourceCommit = $source; RunId = $runId
    }
    if ($ValidationArtifactId) { $arguments.ValidationArtifactId = $ValidationArtifactId }
    New-ReleaseReceipt @arguments
}

function Assert-Refused([string] $Pattern, $Fixture, [string] $Label, [long] $ValidationArtifactId) {
    try { $null = Get-Receipt $Fixture -ValidationArtifactId $ValidationArtifactId } catch [InvalidOperationException] {
        Assert-That ($_.Exception.Message -cmatch $Pattern) "$Label was refused for the wrong reason: $($_.Exception.Message)"
        return
    }
    throw "$Label was not refused."
}

# A trusted run keeps the artifact and the source identity.
$receipt = Get-Receipt (New-Fixture)
Assert-That ($receipt.sourceCommit -ceq $source -and $receipt.repository -ceq $repository -and $receipt.runId -eq $runId) `
    'The receipt lost the source identity.'
Assert-That ($receipt.artifactId -eq 789 -and $receipt.artifactDigest -ceq ('sha256:' + ('b' * 64))) `
    'The receipt lost the artifact identity.'
Assert-That ($receipt.workflowPath -ceq '.github/workflows/ci.yml') 'The receipt names the wrong workflow.'
Assert-That ($receipt.runUrl -ceq "https://github.com/$repository/actions/runs/$runId") 'The receipt names the wrong run.'
Assert-That (!@(Compare-Object @($receipt.jobs | ForEach-Object { $_.name }) $names -CaseSensitive).Count) `
    'The receipt lists the wrong jobs.'
Assert-That ('gallery' -cnotin @($receipt.jobs | ForEach-Object { $_.name })) 'The receipt names the release job.'

# A stale, forked, pull request, wrong-workflow or unfinished run is refused.
$runChanges = @(
    @{ head_sha = 'c' * 40 }, @{ event = 'pull_request' }, @{ event = 'push' }, @{ event = 'schedule' }, @{ head_branch = 'feature' }
    @{ repository = @{ id = 456; full_name = 'other/repository' } }
    @{ head_repository = @{ id = 999; full_name = 'fork/repository' } }
    @{ path = '.github/workflows/other.yml' }, @{ path = '.github/workflows/ci.yml' }
    @{ status = 'completed'; conclusion = 'success' }, @{ status = 'queued' }, @{ conclusion = 'failure' }, @{ id = 999 }
)
foreach ($change in $runChanges) {
    $fixture = New-Fixture
    foreach ($key in $change.Keys) { $fixture.Run[$key] = $change[$key] }
    Assert-Refused 'Release run' $fixture "A run changed by $(($change.Keys) -join ',')"
}

# A missing, failed, duplicate, foreign, other-attempt or truncated job list is refused.
foreach ($kind in 'missing', 'failed', 'duplicate', 'foreign', 'attempt', 'truncated') {
    $fixture = New-Fixture
    $rows = $fixture.Jobs.jobs
    switch ($kind) {
        'missing' { $rows.RemoveAt(1); $fixture.Jobs.total_count-- }
        'failed' { $rows[1].conclusion = 'failure' }
        'duplicate' { $rows[1].name = $names[0] }
        'foreign' { $rows[1].head_sha = 'c' * 40 }
        'attempt' { $rows[1].run_attempt = 2 }
        'truncated' { $fixture.Jobs.total_count++ }
    }
    Assert-Refused 'Linux jobs' $fixture "A job list that is $kind"
}

# An unrelated, expired, ambiguous or unverified artifact is refused.
foreach ($kind in 'missing', 'expired', 'duplicate', 'foreign', 'source', 'digest', 'truncated') {
    $fixture = New-Fixture
    $artifact = $fixture.Artifacts.artifacts[0]
    switch ($kind) {
        'missing' { $artifact.name = 'evidence-other' }
        'expired' { $artifact.expired = $true }
        'duplicate' { $fixture.Artifacts.artifacts = @($artifact, (Copy-Deep $artifact)); $fixture.Artifacts.total_count++ }
        'foreign' { $artifact.workflow_run.id = 999 }
        'source' { $artifact.workflow_run.head_sha = 'c' * 40 }
        'digest' { $artifact.digest = $null }
        'truncated' { $fixture.Artifacts.total_count++ }
    }
    Assert-Refused 'package artifact' $fixture "An artifact that is $kind"
}

# The required jobs are the whole table the plan derives.
$manifest = Read-MatrixManifest (Join-Path $PSScriptRoot '../../plan-matrix/matrix.json')
$required = @(Get-RequiredJobs)
Assert-That (!@(Compare-Object $required $names -CaseSensitive).Count) 'The required jobs differ from the full table.'
$fullNames = Get-FullJobNames $manifest
$derived = @($fullNames | ForEach-Object { "ci / $_" })
Assert-That (!@(Compare-Object $required $derived -CaseSensitive).Count) 'The required jobs differ from the plan.'

# A call that covered only the edges, or dropped the master cells, is refused.
$edges = Get-PlanJobNames (New-MatrixPlan -Manifest $manifest -EventName push)
Assert-That ($edges.Count -lt $bareNames.Count) 'The edges plan is as large as the full plan.'
$fixture = New-Fixture
$fixture.Jobs = New-Jobs @($edges | Sort-Object | ForEach-Object { "ci / $_" })
Assert-Refused 'only the full-scope CI' $fixture 'A call that only covered the edges'
$fixture = New-Fixture
$fixture.Jobs = New-Jobs @($names | Where-Object { !$_.EndsWith('tmux master') })
Assert-Refused 'Linux jobs' $fixture 'A full call with the master cells missing'
$fixture = New-Fixture
$fixture.Jobs = New-Jobs $bareNames
Assert-Refused 'Linux jobs' $fixture 'Jobs that are not named for the calling job'

# The one release job must sit beside the called jobs, still running.
$cases = [ordered]@{
    absent   = { param($rows) $rows.RemoveAt($rows.Count - 1) }
    twice    = { param($rows) $rows.Add((New-Job 99 'gallery' 'in_progress' $null)) }
    stranger = { param($rows) $rows.Add((New-Job 99 'publish elsewhere')) }
    finished = { param($rows) $rows[$rows.Count - 1].status = 'completed'; $rows[$rows.Count - 1].conclusion = 'success' }
    foreign  = { param($rows) $rows[$rows.Count - 1].head_sha = 'c' * 40 }
    attempt  = { param($rows) $rows[$rows.Count - 1].run_attempt = 2 }
}
foreach ($kind in $cases.Keys) {
    $fixture = New-Fixture
    & $cases[$kind] $fixture.Jobs.jobs
    $fixture.Jobs.total_count = $fixture.Jobs.jobs.Count
    Assert-Refused 'Linux jobs' $fixture "A release job that is $kind"
}

# A called job that has not finished is refused.
$fixture = New-Fixture
$fixture.Jobs.jobs[0].status = 'in_progress'
$fixture.Jobs.jobs[0].conclusion = $null
Assert-Refused 'Linux jobs' $fixture 'A called job that has not finished'

function New-ValidationFixture {
    $fixture = New-Fixture
    $fixture.Run.status = 'completed'
    $fixture.Run.conclusion = 'success'
    $fixture.Run.referenced_workflows = @(@{
            path = "$repository/.github/workflows/ci.yml@$source"; sha = $source; ref = 'refs/heads/master'
        })
    $gallery = $fixture.Jobs.jobs[-1]
    $gallery.status = 'completed'
    $gallery.conclusion = 'success'
    $gallery.steps = @(
        @{ name = 'Resolve the tested package source'; status = 'completed'; conclusion = 'success' }
        @{ name = 'Verify the source, Linux gates and package artifact'; status = 'completed'; conclusion = 'success' }
        @{ name = 'Validate the preserved package archives without uploading'; status = 'completed'; conclusion = 'success' }
        @{ name = 'Publish core, then workspace'; status = 'completed'; conclusion = 'skipped' }
        @{
            name = 'Preserve release receipts and package archives'; status = 'completed'; conclusion = 'success'
            started_at = [datetime] '2026-12-05T23:07:34Z'; completed_at = [datetime] '2026-12-05T23:07:35Z'
        }
    )
    $artifact = Copy-Deep $fixture.Artifacts.artifacts[0]
    $artifact.id = 901
    $artifact.name = "gallery-release-$runId"
    $artifact.digest = 'sha256:' + ('d' * 64)
    $artifact.created_at = [datetime] '2026-12-05T23:07:35Z'
    $fixture.Artifacts.artifacts = @($artifact)
    return $fixture
}

# Validation can outlive its original package artifact.
$fixture = New-ValidationFixture
$validation = Get-Receipt $fixture -ValidationArtifactId 901
Assert-That ($validation.artifactId -eq 901 -and $validation.artifactName -ceq "gallery-release-$runId" -and
    $validation.artifactDigest -ceq ('sha256:' + ('d' * 64))) 'The completed validation did not select its retained archive.'
$archived = Get-Receipt (New-Fixture)
Assert-RetainedReleaseEvidence -Provenance $archived -Validation $validation -Artifacts $fixture.Artifacts

# A successful rerun at the approved source still needs approval of its own archive.
$rerun = New-ValidationFixture
$rerun.Run.run_attempt = 2
foreach ($job in $rerun.Jobs.jobs) {
    $job.run_attempt = 2
    $job.id += 1000
}
$upload = $rerun.Jobs.jobs[-1].steps[-1]
$upload.started_at = $upload.started_at.AddHours(1)
$upload.completed_at = $upload.completed_at.AddHours(1)
$rerun.Artifacts.artifacts[0].id = 902
$rerun.Artifacts.artifacts[0].digest = 'sha256:' + ('e' * 64)
$rerun.Artifacts.artifacts[0].created_at = $upload.completed_at
$replacement = Get-Receipt $rerun -ValidationArtifactId 902
Assert-That ($replacement.runId -eq $runId -and $replacement.sourceCommit -ceq $source -and
    $replacement.runAttempt -eq 2 -and $replacement.artifactId -eq 902) 'The rerun must itself be eligible.'
Assert-Refused 'approved validation artifact' $rerun 'The replacement archive for the same run and source' `
    -ValidationArtifactId 901

# Prove that partial, stale, untrusted and publishing runs cannot supply a retained archive.
$cases = [ordered]@{
    WrongRun         = { param($f) $f.Run.id = 999 }
    WrongSource      = { param($f) $f.Run.head_sha = 'e' * 40 }
    WrongWorkflow    = { param($f) $f.Run.referenced_workflows[0].sha = 'e' * 40 }
    WrongAttempt     = { param($f) $f.Run.run_attempt = 2 }
    FailedRun        = { param($f) $f.Run.conclusion = 'failure' }
    MissingJob       = { param($f) $f.Jobs.jobs.RemoveAt(1); $f.Jobs.total_count-- }
    NoValidation     = { param($f) $f.Jobs.jobs[-1].steps[2].conclusion = 'skipped' }
    Published        = { param($f) $f.Jobs.jobs[-1].steps[3].conclusion = 'success' }
    ExpiredArchive   = { param($f) $f.Artifacts.artifacts[0].expired = $true }
    StaleArchive     = { param($f) $f.Artifacts.artifacts[0].created_at = [datetime] '2026-12-05T23:07:33Z' }
    LateArchive      = { param($f) $f.Artifacts.artifacts[0].created_at = [datetime] '2026-12-05T23:07:36Z' }
    MissingTime      = { param($f) $f.Artifacts.artifacts[0].created_at = $null }
    DuplicateArchive = {
        param($f)
        $item = Copy-Deep $f.Artifacts.artifacts[0]
        $item.id = 902
        $f.Artifacts.artifacts += $item
        $f.Artifacts.total_count++
    }
}
foreach ($kind in $cases.Keys) {
    $fixture = New-ValidationFixture
    & $cases[$kind] $fixture
    Assert-Refused 'Release run|Linux jobs|validation step|package artifact' $fixture $kind -ValidationArtifactId 901
}

$fixture = New-ValidationFixture
$validation = Get-Receipt $fixture -ValidationArtifactId 901
$cases = [ordered]@{
    OtherRun     = { param($p) $p.runId = 999 }
    OtherSource  = { param($p) $p.sourceCommit = 'e' * 40 }
    OtherAttempt = { param($p) $p.runAttempt = 2 }
    MissingJob   = { param($p) $p.jobs = @($p.jobs | Select-Object -Skip 1) }
    OtherJobId   = { param($p) $p.jobs[1].id = 999 }
    BadDigest    = { param($p) $p.artifactDigest = 'bad' }
}
foreach ($kind in $cases.Keys) {
    $provenance = Copy-Deep $archived
    & $cases[$kind] $provenance
    $refused = $false
    try { Assert-RetainedReleaseEvidence -Provenance $provenance -Validation $validation -Artifacts $fixture.Artifacts }
    catch [InvalidOperationException] { $refused = $_.Exception.Message -cmatch 'Retained release provenance' }
    Assert-That $refused "Archived provenance case $kind was not refused."
}

# A present original artifact must agree with its recorded identity, even when expired.
$original = (New-Fixture).Artifacts.artifacts[0]
$original.expired = $true
$fixture.Artifacts.artifacts += $original
$fixture.Artifacts.total_count++
Assert-RetainedReleaseEvidence -Provenance $archived -Validation $validation -Artifacts $fixture.Artifacts
$original.digest = 'sha256:' + ('c' * 64)
$refused = $false
try { Assert-RetainedReleaseEvidence -Provenance $archived -Validation $validation -Artifacts $fixture.Artifacts }
catch [InvalidOperationException] { $refused = $_.Exception.Message -cmatch 'Retained release provenance' }
Assert-That $refused 'A different original archive digest was accepted as retained evidence.'


# The command looks up the immutable ID before consulting the run or writing outputs.
$entry = Join-Path $PSScriptRoot '../ReleaseArtifacts.ps1'
$source = & git -C (Join-Path $PSScriptRoot '../../..') rev-parse HEAD
Assert-That ($LASTEXITCODE -eq 0 -and $source -cmatch '^[0-9a-f]{40}\z') 'The fixture needs the checked-out source commit.'
$fixture = New-ValidationFixture
$lookup = 'actions/artifacts/901'
$runPath = "actions/runs/$runId"
$jobsPath = "$runPath/attempts/1/jobs?per_page=100"
$listPath = "$runPath/artifacts?per_page=100"
$readOrder = @($lookup, $runPath, $jobsPath, $listPath)
$replies = @{
    $lookup   = $fixture.Artifacts.artifacts[0]
    $runPath  = $fixture.Run
    $jobsPath = $fixture.Jobs
    $listPath = $fixture.Artifacts
}
$api = @{ replies = @{}; reads = [Collections.Generic.List[string]]::new() }
$stub = {
    param([string] $Uri, [hashtable] $Headers, [int] $TimeoutSec)
    $prefix = 'https://api.github.com/repos/libtmux/libtmux-powershell/'
    if (!$Uri.StartsWith($prefix, [StringComparison]::Ordinal) -or
        $Headers.Authorization -cne 'Bearer fixture-token' -or $TimeoutSec -le 0) { throw 'Unexpected API call.' }
    $endpoint = $Uri.Substring($prefix.Length)
    $api.reads.Add($endpoint)
    if (!$api.replies.Contains($endpoint)) { throw [InvalidOperationException]::new('Fixture HTTP 404') }
    @{ Content = ConvertTo-Json -InputObject $api.replies[$endpoint] -Depth 15 }
}.GetNewClosure()

$directory = [IO.Directory]::CreateTempSubdirectory('libtmux-artifact-approval-').FullName
$output = Join-Path $directory 'github-output'
$previousToken = $env:GH_TOKEN
$previousRequest = Get-Item Function:global:Invoke-WebRequest -ErrorAction SilentlyContinue
$previousError = [Console]::Error
$errors = [IO.StringWriter]::new()
try {
    $env:GH_TOKEN = 'fixture-token'
    Set-Item Function:global:Invoke-WebRequest $stub
    [Console]::SetError($errors)
    $api.replies = Copy-Deep $replies
    $null = & $entry -ValidationArtifactId 901 -SourceCommit $source -GithubOutput $output
    Assert-That (([IO.File]::ReadAllText($output)) -ceq "artifact_id=901`nrun_id=$runId`n") 'The selected IDs were lost.'
    Assert-That (($api.reads -join '|') -ceq ($readOrder -join '|')) 'Artifact lookup must precede run validation.'

    $stored = Get-Receipt (New-Fixture)
    $stored | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $directory 'release-provenance.json')
    $api.reads.Clear()
    $result = & $entry -ValidationArtifactId 901 -SourceCommit $source -PackageRoot $directory
    Assert-That ($result -clike 'PASS retained release provenance*') 'Verification lost its approval binding.'
    Assert-That (($api.reads -join '|') -ceq ($readOrder -join '|')) 'Verification must also resolve the approved artifact.'

    $cases = [ordered]@{
        WrongId      = { param($r) $r[$lookup].id = 902; 'requested approved validation artifact ID' }
        MissingId    = { param($r) $r[$lookup].Remove('id'); 'requested approved validation artifact ID' }
        DeletedId    = { param($r) $r.Remove($lookup); 'Fixture HTTP 404' }
        MissingRunId = { param($r) $r[$lookup].workflow_run.Remove('id'); 'positive GitHub Actions run ID' }
        TextRunId    = { param($r) $r[$lookup].workflow_run.id = [string] $runId; 'positive GitHub Actions run ID' }
        ZeroRunId    = { param($r) $r[$lookup].workflow_run.id = 0; 'positive GitHub Actions run ID' }
        NoMembership = { param($r) $r[$listPath] = @{ total_count = 0; artifacts = @() }; 'package artifact' }
    }
    foreach ($kind in $cases.Keys) {
        $api.replies = Copy-Deep $replies
        $expected = & $cases[$kind] $api.replies
        $expectedReads = if ($kind -ceq 'NoMembership') { $readOrder } else { @($lookup) }
        $api.reads.Clear()
        $null = $errors.GetStringBuilder().Clear()
        [IO.File]::WriteAllText($output, "sentinel`n")
        $null = & $entry -ValidationArtifactId 901 -SourceCommit $source -GithubOutput $output
        Assert-That ($LASTEXITCODE -eq 1 -and $errors.ToString().Contains($expected)) "$kind must refuse the approved ID."
        Assert-That (($api.reads -join '|') -ceq ($expectedReads -join '|')) "$kind read unrelated evidence."
        Assert-That (([IO.File]::ReadAllText($output)) -ceq "sentinel`n") "$kind wrote workflow outputs."
    }

    # The live release still receives its port-package receipt through -RunId.
    $fresh = New-Fixture
    $api.replies = @{ $runPath = $fresh.Run; $jobsPath = $fresh.Jobs; $listPath = $fresh.Artifacts }
    $api.reads.Clear()
    [IO.File]::WriteAllText($output, '')
    $receiptPath = Join-Path $directory 'fresh-provenance.json'
    $null = & $entry -RunId $runId -SourceCommit $source -Output $receiptPath -GithubOutput $output
    $written = Get-Content -LiteralPath $receiptPath -Raw | ConvertFrom-Json -AsHashtable
    Assert-That ($written.artifactId -eq 789 -and ([IO.File]::ReadAllText($output)) -ceq "artifact_id=789`n") `
        'The current release lost its package receipt.'
    Assert-That (($api.reads -join '|') -ceq ((@($runPath, $jobsPath, $listPath)) -join '|')) `
        'The current release should read its own run directly.'
} finally {
    [Console]::SetError($previousError)
    $errors.Dispose()
    Remove-Item Function:global:Invoke-WebRequest -ErrorAction SilentlyContinue
    if ($previousRequest) { Set-Item Function:global:Invoke-WebRequest $previousRequest.ScriptBlock }
    $env:GH_TOKEN = $previousToken
    Remove-Item -LiteralPath $directory -Recurse -Force
}

'PASS release artifact provenance accepts trusted active and retained validations and refuses invalid evidence'
