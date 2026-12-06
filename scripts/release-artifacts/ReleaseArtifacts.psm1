# Binds a release to archives tested in its active or retained validation.
Set-StrictMode -Version Latest
Import-Module (Join-Path $PSScriptRoot '../plan-matrix/PlanMatrix.psm1') -Force

$script:Repository = 'libtmux/libtmux-powershell'
# The release workflow calls full CI, whose jobs appear under the caller name.
$script:Workflow = '.github/workflows/ci.yml'
$script:ReleaseWorkflow = '.github/workflows/release.yml'
$script:CallerJob = 'ci'
$script:ReleaseJob = 'gallery'
$script:PreserveStep = 'Preserve release receipts and package archives'

# At scope full the CI runs the whole table, tmux master and the refusal lanes,
# which the plan derives from the manifest. A call with any fewer jobs is not
# the proof a release needs.
function Get-RequiredJobs([string] $Manifest = (Join-Path $PSScriptRoot '../plan-matrix/matrix.json'), [string] $SourceCommit) {
    $table = if ($SourceCommit) {
        if ($SourceCommit -cnotmatch '^[0-9a-f]{40}\z') { Stop-Release 'The source commit must be a full lowercase SHA.' }
        $repository = Join-Path $PSScriptRoot '../..'
        $text = & git -C $repository show "${SourceCommit}:scripts/plan-matrix/matrix.json"
        if ($LASTEXITCODE) { Stop-Release 'Cannot read the Linux matrix at the validation commit.' }
        ($text -join "`n") | ConvertFrom-Json -AsHashtable
    } else { Read-MatrixManifest $Manifest }
    $names = Get-FullJobNames $table
    @($names | ForEach-Object { "$($script:CallerJob) / $_" })
}

# The job of the release workflow that calls the CI workflow.
function Get-CallerJobName { $script:CallerJob }

function Test-PositiveInteger($Value) {
    ($Value -is [int] -or $Value -is [long]) -and $Value -gt 0
}

function Get-Field($Table, [string] $Key) {
    if ($Table -is [System.Collections.IDictionary] -and $Table.Contains($Key)) { return $Table[$Key] }
    $null
}

function Get-Table($Table, [string] $Key) {
    $value = Get-Field $Table $Key
    if ($value -is [System.Collections.IDictionary]) { $value } else { @{} }
}

function Stop-Release([string] $Message) {
    throw [InvalidOperationException]::new($Message)
}

function Test-ReleaseRun($Run, [string] $SourceCommit, $RunId, [switch] $RetainedValidation) {
    $repository = Get-Table $Run 'repository'
    $head = Get-Table $Run 'head_repository'
    $attempt = Get-Field $Run 'run_attempt'
    $status = if ($RetainedValidation) { 'completed' } else { 'in_progress' }
    $conclusion = if ($RetainedValidation) { 'success' } else { $null }
    $valid = ($SourceCommit -cmatch '^[0-9a-f]{40}$') -and (Test-PositiveInteger $RunId) -and
    (Get-Field $Run 'id') -eq $RunId -and
    (Get-Field $repository 'full_name') -ceq $script:Repository -and
    (Get-Field $head 'full_name') -ceq $script:Repository -and
    (Test-PositiveInteger (Get-Field $repository 'id')) -and
    (Get-Field $repository 'id') -eq (Get-Field $head 'id') -and
    (Get-Field $Run 'path') -ceq $script:ReleaseWorkflow -and
    (Get-Field $Run 'event') -ceq 'workflow_dispatch' -and
    (Get-Field $Run 'head_branch') -ceq 'master' -and
    (Get-Field $Run 'head_sha') -ceq $SourceCommit -and
    (Get-Field $Run 'status') -ceq $status -and
    (Get-Field $Run 'conclusion') -ceq $conclusion -and
    (Test-PositiveInteger $attempt)
    if (!$valid) {
        Stop-Release ('Release run must be this same-repository master workflow_dispatch run ' +
            'of the release workflow, at the release commit')
    }
    if ($RetainedValidation) {
        $workflows = @(Get-Field $Run 'referenced_workflows')
        if ($workflows.Count -ne 1 -or
            (Get-Field $workflows[0] 'path') -cne "$($script:Repository)/$($script:Workflow)@$SourceCommit" -or
            (Get-Field $workflows[0] 'sha') -cne $SourceCommit -or
            (Get-Field $workflows[0] 'ref') -cne 'refs/heads/master') {
            Stop-Release 'Release run must have called the same-source master Linux workflow.'
        }
    }
}

function Get-ValidationStepConclusions {
    [ordered]@{
        'Resolve the tested package source'                         = 'success'
        'Verify the source, Linux gates and package artifact'       = 'success'
        'Validate the preserved package archives without uploading' = 'success'
        'Publish core, then workspace'                              = 'skipped'
        $script:PreserveStep                                        = 'success'
    }
}

function Assert-ValidationArchive($Job, $Artifact) {
    $steps = @(Get-Field $Job 'steps')
    $expected = Get-ValidationStepConclusions
    foreach ($name in $expected.Keys) {
        $named = @($steps | Where-Object { (Get-Field $_ 'name') -ceq $name })
        if ($named.Count -ne 1 -or (Get-Field $named[0] 'status') -cne 'completed' -or
            (Get-Field $named[0] 'conclusion') -cne $expected[$name]) {
            Stop-Release "Release validation step '$name' must finish with conclusion '$($expected[$name])'."
        }
    }
    # The upload timestamp ties the archive to this attempt.
    $upload = $steps | Where-Object { (Get-Field $_ 'name') -ceq $script:PreserveStep }
    $started = Get-Field $upload 'started_at'
    $finished = Get-Field $upload 'completed_at'
    $created = Get-Field $Artifact 'created_at'
    if ($started -isnot [datetime] -or $finished -isnot [datetime] -or $created -isnot [datetime] -or
        $created.ToUniversalTime() -lt $started.ToUniversalTime() -or
        $created.ToUniversalTime() -gt $finished.ToUniversalTime()) {
        Stop-Release 'Retained package artifact creation must fall within the verified validation upload step.'
    }
}

function Test-ReleaseJobs($Jobs, $Run, [string] $SourceCommit, $RunId, [string[]] $Required,
    [switch] $RetainedValidation) {
    $rows = @(Get-Field $Jobs 'jobs')
    $own = @($rows | Where-Object { (Get-Field $_ 'name') -ceq $script:ReleaseJob })
    $called = @($rows | Where-Object { (Get-Field $_ 'name') -cne $script:ReleaseJob })
    $attempt = Get-Field $Run 'run_attempt'
    $calledNames = @($called | ForEach-Object { Get-Field $_ 'name' })
    $status = if ($RetainedValidation) { 'completed' } else { 'in_progress' }
    $valid = (Get-Field $Jobs 'total_count') -eq $rows.Count -and $own.Count -eq 1 -and
    (Test-PositiveInteger (Get-Field $own[0] 'id')) -and
    (Get-Field $own[0] 'run_id') -eq $RunId -and
    (Get-Field $own[0] 'run_attempt') -eq $attempt -and
    (Get-Field $own[0] 'head_sha') -ceq $SourceCommit -and
    (Get-Field $own[0] 'status') -ceq $status -and
    (!$RetainedValidation -or (Get-Field $own[0] 'conclusion') -ceq 'success') -and
    $called.Count -eq $Required.Count -and
    !@($calledNames | Where-Object { $_ -cnotin $Required }).Count -and
    !@($Required | Where-Object { $_ -cnotin $calledNames }).Count -and
    !@($called | Where-Object {
            !(Test-PositiveInteger (Get-Field $_ 'id')) -or (Get-Field $_ 'run_id') -ne $RunId -or
            (Get-Field $_ 'run_attempt') -ne $attempt -or (Get-Field $_ 'head_sha') -cne $SourceCommit -or
            (Get-Field $_ 'status') -cne 'completed' -or (Get-Field $_ 'conclusion') -cne 'success'
        }).Count
    if (!$valid) {
        Stop-Release ('Linux jobs must include the successful build, the supported cells, tmux master, ' +
            'the rejection cells and gate of the full-scope CI this run called, ' +
            'from this attempt, beside the one release job; only the full-scope CI ' +
            'runs them all')
    }
    @{ called = $called; gallery = $own[0] }
}

function Get-PackageArtifact($Artifacts, $Run, [string] $SourceCommit, $RunId, [string] $Name) {
    $all = @(Get-Field $Artifacts 'artifacts')
    $named = @($all | Where-Object { (Get-Field $_ 'name') -ceq $Name })
    if ((Get-Field $Artifacts 'total_count') -ne $all.Count -or $named.Count -ne 1) {
        Stop-Release 'CI package artifact must be uniquely identified in the complete artifact list'
    }
    $artifact = $named[0]
    $origin = Get-Table $artifact 'workflow_run'
    $repositoryId = (Get-Table $Run 'repository')['id']
    $digest = Get-Field $artifact 'digest'
    $valid = (Test-PositiveInteger (Get-Field $artifact 'id')) -and
    (Get-Field $artifact 'expired') -eq $false -and
    ($digest -is [string] -and $digest -cmatch '^sha256:[0-9a-f]{64}$') -and
    (Get-Field $origin 'id') -eq $RunId -and
    (Get-Field $origin 'head_sha') -ceq $SourceCommit -and
    (Get-Field $origin 'head_branch') -ceq 'master' -and
    (Get-Field $origin 'repository_id') -eq $repositoryId -and
    (Get-Field $origin 'head_repository_id') -eq $repositoryId
    if (!$valid) { Stop-Release 'CI package artifact must be unexpired and belong to the verified source and run' }
    $artifact
}

# Returns the receipt for a run, its jobs and its artifacts, or throws why not.
function New-ReleaseReceipt {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Run,
        [Parameter(Mandatory)] $Jobs,
        [Parameter(Mandatory)] $Artifacts,
        [Parameter(Mandatory)] [string] $SourceCommit,
        [Parameter(Mandatory)] $RunId,
        [string[]] $RequiredJobs = (Get-RequiredJobs),
        [ValidateRange(1, [long]::MaxValue)] [long] $ValidationArtifactId
    )
    $retainedValidation = $ValidationArtifactId -gt 0
    Test-ReleaseRun $Run $SourceCommit $RunId -RetainedValidation:$retainedValidation
    $verified = Test-ReleaseJobs $Jobs $Run $SourceCommit $RunId $RequiredJobs -RetainedValidation:$retainedValidation
    $artifactName = if ($retainedValidation) { "gallery-release-$RunId" } else { 'port-package' }
    $artifact = Get-PackageArtifact $Artifacts $Run $SourceCommit $RunId $artifactName
    if ($retainedValidation) {
        Assert-ValidationArchive $verified.gallery $artifact
        if ($artifact['id'] -ne $ValidationArtifactId) {
            Stop-Release 'Retained release requires the approved validation artifact from the latest attempt.'
        }
    }
    [ordered]@{
        schemaVersion  = 1
        repository     = $script:Repository
        sourceCommit   = $SourceCommit
        workflowPath   = $script:Workflow
        runId          = $RunId
        runAttempt     = $Run['run_attempt']
        runUrl         = "https://github.com/$($script:Repository)/actions/runs/$RunId"
        artifactId     = $artifact['id']
        artifactName   = $artifact['name']
        artifactDigest = $artifact['digest']
        jobs           = @($verified.called | ForEach-Object { [ordered]@{ id = $_['id']; name = $_['name'] } })
    }
}

# The retained archive vouches for the earlier port-package receipt after expiry.
function Assert-RetainedReleaseEvidence($Provenance, $Validation, $Artifacts) {
    foreach ($key in 'schemaVersion', 'repository', 'sourceCommit', 'workflowPath', 'runId', 'runAttempt', 'runUrl') {
        if ((Get-Field $Provenance $key) -cne (Get-Field $Validation $key)) {
            Stop-Release "Retained release provenance $key differs from the verified validation run."
        }
    }
    $artifactId = Get-Field $Provenance 'artifactId'
    $digest = Get-Field $Provenance 'artifactDigest'
    if ((Get-Field $Provenance 'artifactName') -cne 'port-package' -or !(Test-PositiveInteger $artifactId) -or
        $artifactId -eq $Validation.artifactId -or $digest -cnotmatch '^sha256:[0-9a-f]{64}\z') {
        Stop-Release 'Retained release provenance does not identify the original package artifact.'
    }
    $original = @((Get-Field $Artifacts 'artifacts') | Where-Object { (Get-Field $_ 'name') -ceq 'port-package' })
    if ($original.Count -gt 1 -or ($original.Count -eq 1 -and
            ((Get-Field $original[0] 'id') -ne $artifactId -or (Get-Field $original[0] 'digest') -cne $digest))) {
        Stop-Release 'Retained release provenance differs from the original package artifact metadata.'
    }
    $recorded = @(Get-Field $Provenance 'jobs')
    if ($recorded.Count -ne $Validation.jobs.Count) {
        Stop-Release 'Retained release provenance omits Linux jobs from the validated attempt.'
    }
    foreach ($job in $Validation.jobs) {
        $named = @($recorded | Where-Object { (Get-Field $_ 'name') -ceq $job.name })
        if ($named.Count -ne 1 -or (Get-Field $named[0] 'id') -ne $job.id) {
            Stop-Release "Retained release provenance does not match validated job '$($job.name)'."
        }
    }
}

function Read-GitHubApi([string] $Path) {
    if (!$env:GH_TOKEN) { throw [InvalidOperationException]::new('GH_TOKEN is required to inspect the trusted CI artifacts') }
    $headers = @{
        Accept                 = 'application/vnd.github+json'
        Authorization          = "Bearer $($env:GH_TOKEN)"
        'X-GitHub-Api-Version' = '2022-11-28'
    }
    $response = Invoke-WebRequest -Uri "https://api.github.com/repos/$($script:Repository)/$Path" `
        -Headers $headers -TimeoutSec 30
    $response.Content | ConvertFrom-Json -AsHashtable
}

function Get-ValidationRunId([ValidateRange(1, [long]::MaxValue)] [long] $ValidationArtifactId) {
    $artifact = Read-GitHubApi "actions/artifacts/$ValidationArtifactId"
    $id = Get-Field $artifact 'id'
    if (!(Test-PositiveInteger $id) -or $id -ne $ValidationArtifactId) {
        Stop-Release 'GitHub must return the requested approved validation artifact ID.'
    }
    $runId = Get-Field (Get-Table $artifact 'workflow_run') 'id'
    if (!(Test-PositiveInteger $runId)) {
        Stop-Release 'The approved validation artifact must identify a positive GitHub Actions run ID.'
    }
    $runId
}

Export-ModuleMember -Function @(
    'Get-CallerJobName'
    'Get-RequiredJobs'
    'New-ReleaseReceipt'
    'Assert-RetainedReleaseEvidence'
    'Read-GitHubApi'
    'Get-ValidationRunId'
    'Get-ValidationStepConclusions'
)
