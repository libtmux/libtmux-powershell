# Checks workflow plans, release archive selection, the preview cleanup trigger and
# shared actions as text.
# CheckWorkflows.ps1 runs the check without a YAML parser.
Set-StrictMode -Version Latest
Import-Module (Join-Path $PSScriptRoot '../plan-matrix/PlanMatrix.psm1') -Force
Import-Module (Join-Path $PSScriptRoot '../release-artifacts/ReleaseArtifacts.psm1') -Force

$script:Tmate = 'mxschmitt/action-tmate'

# Maps each job id to its text.
function Get-WorkflowJobs([string] $Text) {
    $index = $Text.IndexOf("`njobs:`n", [StringComparison]::Ordinal)
    $body = if ($index -ge 0) { $Text.Substring($index + 7) } else { '' }
    $found = [ordered]@{}
    $name = $null
    foreach ($line in $body -split "`n") {
        $header = [regex]::Match($line, '^  ([A-Za-z0-9_-]+):\s*$')
        if ($header.Success) {
            $name = $header.Groups[1].Value
            $found[$name] = [Collections.Generic.List[string]]::new()
        } elseif ($name -and $line.StartsWith('    ')) {
            $found[$name].Add($line)
        } elseif ($line -and !$line.StartsWith(' ')) {
            $name = $null
        }
    }
    $jobs = [ordered]@{}
    foreach ($key in $found.Keys) { $jobs[$key] = $found[$key] -join "`n" }
    $jobs
}

function Get-JobField([string] $Job, [string] $Key) {
    $match = [regex]::Match($Job, "(?m)^    $([regex]::Escape($Key)): (.*)$")
    if ($match.Success) { $match.Groups[1].Value.Trim() } else { $null }
}

function Get-StepField([string] $Step, [string] $Key) {
    $match = [regex]::Match($Step, "(?m)^(?:        |      - )$([regex]::Escape($Key)): (.*)$")
    if ($match.Success) { $match.Groups[1].Value.Trim() } else { $null }
}

function Expand-MatrixName([string] $Template, $Cell) {
    [regex]::Replace($Template, '\$\{\{ matrix\.(\w+) \}\}', { param($m) [string] $Cell[$m.Groups[1].Value] })
}

function Get-JobSteps([string] $Job) {
    @([regex]::Split($Job, '(?m)^(?=      - )') | Select-Object -Skip 1)
}

# Returns what makes a debugging session unsafe or misplaced.
function Get-DebugSessionProblem([string] $Text, $Jobs) {
    $problems = [Collections.Generic.List[string]]::new()
    $found = 0
    foreach ($name in $Jobs.Keys) {
        foreach ($step in Get-JobSteps $Jobs[$name]) {
            if (!$step.Contains($script:Tmate)) { continue }
            $found++
            if ($name -cne 'matrix') { $problems.Add("${name}: a debugging session belongs only in the matrix") }
            if ($step -cnotmatch "uses: $([regex]::Escape($script:Tmate))@[0-9a-f]{40} #") {
                $problems.Add('a debugging session must be pinned to a full commit SHA')
            }
            if (!$step.Contains('limit-access-to-actor: true')) { $problems.Add('a debugging session must be limited to the actor') }
            if ($step -cnotmatch '(?m)^        timeout-minutes: \d+$') { $problems.Add('a debugging session needs its own time limit') }
            $condition = Get-StepField $step 'if'
            if (!$condition) { $condition = '' }
            if (!$condition.Contains("github.event_name == 'workflow_dispatch'") -or !$condition.Contains('matrix.tmate ==')) {
                $problems.Add('a debugging session runs only on a dispatch, on the leg the plan chose')
            }
        }
    }
    if ($found -ne 2) { $problems.Add('the matrix must offer a debugging session before the tests and after a failure') }
    if ((Get-JobField $Jobs['matrix'] 'timeout-minutes') -cne "`${{ matrix.tmate == 'off' && 20 || 50 }}") {
        $problems.Add('matrix: the job must cap its time and give the debugging leg more')
    }
    if (!$Jobs['port'].Contains('TMATE: ${{ inputs.tmate }}') -or !$Jobs['port'].Contains('-Tmate "${TMATE}"')) {
        $problems.Add('port: must pass the tmate input through env')
    }
    $problems.ToArray()
}

# Returns what ci.yml does that breaks the plan or the release binding.
function Test-CiWorkflow([string] $Text, $Manifest = (Read-MatrixManifest)) {
    $problems = [Collections.Generic.List[string]]::new()
    $jobs = Get-WorkflowJobs $Text
    foreach ($needed in 'port', 'matrix', 'reject', 'reject-old-daemon', 'gate') {
        if (!$jobs.Contains($needed)) { $problems.Add("${needed}: missing job") }
    }
    if ($problems.Count) { return $problems.ToArray() }
    $full = New-MatrixPlan -Manifest $Manifest -EventName workflow_dispatch -Scope full
    if (@($full.reject).Count -gt 2) { $problems.Add("reject: workflow provides 2 slots, plan has $(@($full.reject).Count)") }
    if (@($full.old_daemon).Count -gt 2) { $problems.Add("reject-old-daemon: workflow provides 2 slots, plan has $(@($full.old_daemon).Count)") }

    $names = [ordered]@{
        'build and pack PowerShell modules' = Get-JobField $jobs['port'] 'name'
        'powershell gate'                   = Get-JobField $jobs['gate'] 'name'
    }
    foreach ($expected in $names.Keys) {
        if ($names[$expected] -cne $expected) { $problems.Add("the job named '$($names[$expected])' must be named '$expected'") }
    }
    $rendered = [Collections.Generic.List[string]]::new()
    $rendered.AddRange([string[]] @($names.Values | ForEach-Object { "$_" }))
    $matrixTemplate = Get-JobField $jobs['matrix'] 'name'
    if (!$matrixTemplate) { $matrixTemplate = '' }
    foreach ($cell in $full.matrix.include) { $rendered.Add((Expand-MatrixName $matrixTemplate $cell)) }
    if (@($full.reject).Count) { $rendered.Add((Get-JobField $jobs['reject'] 'name')) }
    if (@($full.old_daemon).Count) { $rendered.Add((Get-JobField $jobs['reject-old-daemon'] 'name')) }
    $caller = "$(Get-CallerJobName) / "
    $got = @($rendered | ForEach-Object { "$caller$_" })
    $required = @(Get-RequiredJobs)
    $drift = @(Compare-Object $got $required -CaseSensitive | ForEach-Object { $_.InputObject } | Sort-Object)
    if ($drift.Count) { $problems.Add("job names differ from the release gate's job set: $($drift -join ', ')") }

    if (!$jobs['matrix'].Contains('matrix: ${{ fromJSON(needs.port.outputs.matrix) }}')) {
        $problems.Add('matrix: the legs must come from the plan')
    }
    if (!$jobs['reject'].Contains('PlanMatrix.ps1 reject') -or !$jobs['reject'].Contains('REJECT_JSON: ${{ needs.port.outputs.reject }}')) {
        $problems.Add('reject: the legs must come from the plan')
    }
    if (!$jobs['reject-old-daemon'].Contains('PlanMatrix.ps1 old-daemon') -or !$jobs['reject-old-daemon'].Contains('OLD_DAEMON_JSON: ${{ needs.port.outputs.old_daemon }}')) {
        $problems.Add('reject-old-daemon: the legs must come from the plan')
    }
    foreach ($job in 'matrix', 'reject', 'reject-old-daemon') {
        if ((Get-JobField $jobs[$job] 'needs') -cne 'port') { $problems.Add("${job}: needs must be port") }
    }
    $internalOutputs = @('expected_jobs', 'scope', 'edge_tmux_0', 'edge_tmux_0_commit', 'edge_tmux_1', 'edge_tmux_1_commit')
    foreach ($outputKey in @((Get-PlanOutputs $full).Keys | Where-Object { $_ -cnotin $internalOutputs })) {
        $decl = "      ${outputKey}: `${{ steps.plan.outputs.${outputKey} }}"
        if (!$jobs['port'].Contains($decl)) { $problems.Add("port: must declare output '$outputKey'") }
    }
    if ($null -ne (Get-JobField $jobs['port'] 'needs')) { $problems.Add('port: must not wait on another job') }
    if (!$jobs['port'].Contains('PlanMatrix.ps1 plan') -or !$jobs['port'].Contains('PlanMatrix.ps1 edges')) {
        $problems.Add('port: must run the planner and edge matrix')
    }
    foreach ($pair in @(@('matrix', 'run_matrix'), @('reject', 'run_reject'), @('reject-old-daemon', 'run_old_daemon'))) {
        if ((Get-JobField $jobs[$pair[0]] 'if') -cne "needs.port.outputs.$($pair[1]) == 'true'") {
            $problems.Add("$($pair[0]): if must be the plan's $($pair[1]) output")
        }
    }

    if ((Get-JobField $jobs['gate'] 'needs') -cne '[port, matrix, reject, reject-old-daemon]') {
        $problems.Add('gate: needs must list the build, the matrix and both lanes')
    }
    if ((Get-JobField $jobs['gate'] 'if') -cne 'always()') { $problems.Add('gate: if must be always()') }
    if (!$jobs['gate'].Contains('PlanMatrix.ps1 gate') -or !$jobs['gate'].Contains('NEEDS: ${{ toJSON(needs) }}')) {
        $problems.Add('gate: must check the needs context with the plan script')
    }

    $head = $Text.Substring(0, $Text.IndexOf("`njobs:`n", [StringComparison]::Ordinal))
    $call = ''
    if ($head.Contains("`n  workflow_call:`n")) {
        $call = ($head -split "`n  workflow_call:`n", 2)[1]
        $call = ($call -split "`n  workflow_dispatch:", 2)[0]
    }
    if (!$call.Contains("      scope:`n") -or !$call.Contains("        required: true`n")) {
        $problems.Add('workflow_call: the scope input must be required')
    }
    $dispatch = if ($head.Contains("`n  workflow_dispatch:`n")) { ($head -split "`n  workflow_dispatch:`n", 2)[1] } else { '' }
    if (!$dispatch.Contains("        options: ['off', before-tests, on-failure]`n        default: 'off'`n")) {
        $problems.Add("workflow_dispatch: quote 'off' in the tmate options and default, which YAML reads as the boolean false")
    }
    foreach ($name in 'scope', 'tmux-ref', 'pwsh', 'tmate') {
        if ($dispatch -cnotmatch "(?m)^      $([regex]::Escape($name)):$") { $problems.Add("workflow_dispatch: missing the $name input") }
    }

    $number = 0
    foreach ($line in $Text -split "`n") {
        $number++
        $passedThroughEnv = $line -cmatch '^\s+[A-Z_]+: \$\{\{ inputs\.[a-z-]+ \}\}$'
        if ($line.Contains('inputs.') -and !$passedThroughEnv -and !$line.TrimStart().StartsWith('#')) {
            $problems.Add("line ${number}: pass an input to a script through env")
        }
    }

    $problems.AddRange([string[]] @(Get-DebugSessionProblem $Text $jobs))
    $group = "group: powershell-`${{ github.ref }}`${{ github.event_name == 'workflow_dispatch' && format('-{0}', github.run_id) || '' }}"
    if (!$Text.Contains("`n  $group`n")) { $problems.Add("concurrency: add github.run_id to a dispatch run's group") }
    if (!$Text.Contains("`n  cancel-in-progress: true`n")) { $problems.Add('concurrency: a superseded push must still be cancelled') }
    foreach ($each in @($Manifest.supported) + @($Manifest.rejected) + @($Manifest.oldDaemon)) {
        if ($Text.Contains($each.commit)) { $problems.Add("the source commit of tmux $($each.tmux) belongs in the manifest") }
    }
    if ($Text.Contains('autogen.sh')) { $problems.Add('ci: build tmux with libtmux/setup-tmux, not a script') }
    foreach ($each in @($Manifest.supported) + @($Manifest.development)) {
        if ($Text.Contains("'$($each.tmux)'")) { $problems.Add("tmux $($each.tmux) belongs in the manifest") }
    }
    $problems.ToArray()
}

function Get-ReleaseJobCondition([string] $Job) {
    $condition = Get-JobField $Job 'if'
    if ($condition -cmatch '^>[+-]?$') {
        $condition = [regex]::Match($Job, '(?m)^    if: >[+-]?\r?\n((?: {6}\S[^\r\n]*(?:\r?\n|$))+)').Groups[1].Value
    }
    if ($condition) { ($condition.Trim() -creplace '\s+', ' ') -creplace '^\$\{\{\s*|\s*\}\}$' }
}

function Test-ReleaseWorkflow([string] $Text) {
    $jobs = Get-WorkflowJobs $Text
    $caller = $jobs['ci']
    $gallery = $jobs['gallery']
    if (!$caller -or !$gallery) { 'the release needs both ci and gallery jobs'; return }

    $master = "github.repository == 'libtmux/libtmux-powershell' && github.ref == 'refs/heads/master'"
    $sameRun = "inputs.validation_artifact_id == ''"
    $retained = "inputs.validation_artifact_id != ''"
    if ((Get-JobField $caller 'uses') -cne './.github/workflows/ci.yml') {
        'ci: the release must call the CI workflow of this commit'
    }
    if ($caller -cnotmatch '(?m)^      scope:\s+full$') { 'ci: the release must call the CI workflow at scope full' }
    if ((Get-JobField $caller 'name') -or (Get-CallerJobName) -cne 'ci') {
        'ci: the calling job must keep the name the job set expects'
    }
    if ((Get-ReleaseJobCondition $caller) -cne "$master && $sameRun") {
        'ci: full CI runs on master only without a validation artifact'
    }
    if ((Get-JobField $gallery 'needs') -cne 'ci') { 'gallery: it must wait for CI' }
    $gate = "!cancelled() && $master && (($sameRun && needs.ci.result == 'success') || ($retained && needs.ci.result == 'skipped'))"
    if ((Get-ReleaseJobCondition $gallery) -cne $gate) {
        'gallery: require successful full CI or a selected validation artifact on master'
    }
    if ($Text -cnotmatch '(?m)^      validation_artifact_id:\r?\n(?: {8}[^\r\n]+\r?\n)*?        required: false\r?\n        type: string$') {
        'workflow_dispatch: validation_artifact_id must be an optional string'
    }
    if ($Text -match '(?m)^      (?:ci_run_id|validation_run_id):') {
        'workflow_dispatch: a release may not accept a generic CI run'
    }

    $steps = @(Get-JobSteps $gallery)
    $names = @($steps | ForEach-Object { Get-StepField $_ 'name' })
    foreach ($label in (Get-ValidationStepConclusions).Keys) {
        if (@($names | Where-Object { $_ -ceq $label }).Count -ne 1) {
            "gallery: expected one validation step named '$label'"
        }
    }

    $source = $steps | Where-Object { (Get-StepField $_ 'id') -ceq 'source' }
    $galleryEnv = ($gallery -split '(?m)^    steps:', 2)[0]
    if (!$galleryEnv.Contains('VALIDATION_ARTIFACT_ID: ${{ inputs.validation_artifact_id }}') -or
        !$galleryEnv.Contains('RELEASE_TAG: ${{ inputs.release_tag }}') -or
        $gallery -cmatch '(?m)^          (VALIDATION_ARTIFACT_ID|RELEASE_TAG):' -or
        $source -cnotmatch 'if\s*\(\$env:VALIDATION_ARTIFACT_ID\)\s*\{\s*@\{\s*FromTag\s*=\s*\$true' -or
        $source -cnotmatch '\belse\s*\{\s*@\{\s*Commit\s*=\s*\$env:GITHUB_SHA' -or
        $source -cnotmatch 'ReleaseSource\.ps1\s+@selection\b' -or $source -cnotmatch '-Tag\s+\$env:RELEASE_TAG\b') {
        'gallery: resolve the tested commit through the release source script'
    }

    $artifactScript = 'scripts/release-artifacts/ReleaseArtifacts.ps1'
    $boundSource = 'SOURCE_COMMIT: ${{ steps.source.outputs.commit }}'
    $sourceArgument = '-SourceCommit\s+"\$\{SOURCE_COMMIT\}"'
    $artifactArgument = '-ValidationArtifactId\s+"\$\{VALIDATION_ARTIFACT_ID\}"'
    $archiveArgument = '-PackageRoot\s+"\$\{RUNNER_TEMP\}/release-packages"'
    $provenance = $steps | Where-Object { (Get-StepField $_ 'id') -ceq 'provenance' }
    if ((Get-StepField $provenance 'if') -cne $sameRun -or
        $provenance -cnotmatch [regex]::Escape($artifactScript) -or
        $provenance -cnotmatch [regex]::Escape($boundSource) -or
        $provenance -cnotmatch 'CI_RUN_ID: \$\{\{ github\.run_id \}\}' -or
        $provenance -cnotmatch '-RunId\s+"\$\{CI_RUN_ID\}"' -or $provenance -cnotmatch $sourceArgument) {
        'gallery: verify the current run before downloading'
    }
    $lookup = $steps | Where-Object { (Get-StepField $_ 'id') -ceq 'retained' }
    if ((Get-StepField $lookup 'if') -cne $retained -or
        $lookup -cnotmatch [regex]::Escape($artifactScript) -or $lookup -cnotmatch [regex]::Escape($boundSource) -or
        $lookup -cnotmatch $artifactArgument -or $lookup -cnotmatch $sourceArgument) {
        'gallery: verify the retained validation run before downloading'
    }

    $download = @($steps | Where-Object { (Get-StepField $_ 'uses') -match '^actions/download-artifact@' })
    $bindings = @(
        'artifact-ids: ${{ steps.retained.outputs.artifact_id || steps.provenance.outputs.artifact_id }}'
        'run-id: ${{ steps.retained.outputs.run_id || github.run_id }}'
        "github-token: `${{ inputs.validation_artifact_id && github.token || '' }}"
        'path: ${{ runner.temp }}/release-packages'
        'digest-mismatch: error'
    )
    if ($download.Count -ne 1) { 'gallery: expected one download step'; return }
    $missing = @($bindings | Where-Object { $download[0] -cnotmatch ('(?m)^          ' + [regex]::Escape($_) + '$') })
    $downloadIndex = [array]::IndexOf($steps, $download[0])
    if ($missing.Count -or $download[0] -cmatch '(?m)^          (repository|name):' -or
        (Get-StepField $download[0] 'if') -or $downloadIndex -le [array]::IndexOf($steps, $provenance) -or
        $downloadIndex -le [array]::IndexOf($steps, $lookup)) {
        'gallery: download the verified artifact from the selected run'
    }

    $receipt = $steps | Where-Object { (Get-StepField $_ 'name') -ceq 'Verify the retained validation receipt' }
    $receiptIndex = [array]::IndexOf($steps, $receipt)
    if ($receiptIndex -le $downloadIndex -or (Get-StepField $receipt 'if') -cne $retained -or
        $receipt -cnotmatch [regex]::Escape($artifactScript) -or $receipt -cnotmatch [regex]::Escape($boundSource) -or
        $receipt -cnotmatch $artifactArgument -or $receipt -cnotmatch $sourceArgument -or $receipt -cnotmatch $archiveArgument) {
        'gallery: verify the retained receipt after downloading'
    }
    if ((Get-StepField $receipt 'continue-on-error') -cnotin @($null, 'false')) {
        'gallery: a failed receipt step must stop the release'
    }

    $publishers = @($steps | Where-Object { $_ -cmatch '(?m)-File\s+eng/Publish\.ps1\b' })
    if ($publishers.Count -ne 2 -or [array]::IndexOf($steps, $publishers[0]) -le $receiptIndex -or
        (Get-StepField $publishers[0] 'if') -or $publishers[0] -cmatch '\s-Publish(?:\s|$)' -or
        (Get-StepField $publishers[1] 'if') -cne 'inputs.publish' -or $publishers[1] -cnotmatch '\s-Publish(?:\s|$)') {
        'gallery: validate the downloaded packages before publishing'
    }
    foreach ($publisher in $publishers) {
        if ($publisher -cnotmatch $archiveArgument -or $publisher -cnotmatch $sourceArgument -or
            $publisher -cnotmatch [regex]::Escape($boundSource) -or $publisher -cnotmatch '-ReleaseTag\s+"\$\{RELEASE_TAG\}"') {
            'gallery: validate the downloaded packages before publishing'
            break
        }
    }
}

# Returns what stops the preview cleanup from starting, or lets a fork's close reach the cleanup role.
function Test-CleanupWorkflow([string] $Text) {
    if ($Text -cnotmatch '(?m)^on:\r?\n  pull_request:\r?\n    types: \[closed\]\r?$' -or $Text -cmatch '(?m)^  pull_request_target:') {
        'the cleanup must run on pull_request closed; GitHub does not start it on pull_request_target'
    }
    $cleanup = (Get-WorkflowJobs $Text)['cleanup']
    if (!$cleanup -or (Get-JobField $cleanup 'if') -cne 'github.event.pull_request.head.repo.full_name == github.repository') {
        'cleanup: only a same-repository pull request may reach the cleanup role'
    }
}

# Lists each `run` script line as an object with its line number, job, step and text.
function Get-RunLine([string] $Text) {
    $lines = $Text -split "`n"
    $found = [Collections.Generic.List[object]]::new()
    $job = $null
    $step = $null
    $inJobs = $false
    $index = 0
    while ($index -lt $lines.Count) {
        $line = $lines[$index]
        $index++
        $inJobs = $inJobs -or $line -ceq 'jobs:'
        $header = [regex]::Match($line, '^  ([A-Za-z0-9_-]+):\s*$')
        if ($inJobs -and $header.Success) { $job = $header.Groups[1].Value; $step = $null }
        $named = [regex]::Match($line, '^\s*- name: (.*)$')
        if ($named.Success) { $step = $named.Groups[1].Value.Trim() }
        $start = [regex]::Match($line, '^(\s*)(- )?run:\s*(.*)$')
        if (!$start.Success) { continue }
        if ($start.Groups[2].Success) { $step = $null }
        $indent = $start.Groups[1].Length + $(if ($start.Groups[2].Success) { 2 } else { 0 })
        if ([regex]::IsMatch($start.Groups[3].Value, '^[|>][+-]?\d*\s*(#.*)?$')) {
            while ($index -lt $lines.Count -and
                (!$lines[$index].Trim() -or ($lines[$index].Length - $lines[$index].TrimStart().Length) -gt $indent)) {
                $found.Add([pscustomobject]@{ Number = $index + 1; Job = $job; Step = $step; Line = $lines[$index] })
                $index++
            }
        } else {
            $found.Add([pscustomobject]@{ Number = $index; Job = $job; Step = $step; Line = $start.Groups[3].Value.TrimStart('''', '"') })
        }
    }
    @($found | Where-Object { !$_.Line.TrimStart().StartsWith('#') })
}

function Get-Where($Row) {
    $place = if ($Row.Job) { "job $($Row.Job), " } else { '' }
    $place + $(if ($Row.Step) { "step '$($Row.Step)'" } else { 'an unnamed step' })
}

$script:RawApt = [regex]::new(
    '(?:^|[;&|(`])\s*(?:\w+=\S*\s+)*' +
    '(?:(?:sudo|env|time|timeout|nice)\s+(?:(?:-\S+|\w+=\S*|\d+[smh]?)\s+)*)*' +
    '(apt(?:-get)?)(?![\w./-])')

# Returns each `run` line that calls apt or apt-get without the shared action.
function Get-RawAptProblem([string] $Path, [string] $Text) {
    foreach ($row in Get-RunLine $Text) {
        $call = $script:RawApt.Match($row.Line.Trim())
        if ($call.Success) {
            "${Path}:$($row.Number): $(Get-Where $row) calls $($call.Groups[1].Value) directly; use libtmux/.github/actions/apt-get"
        }
    }
}

# Returns each `run` line that starts Python, and each setup-python step.
function Get-PythonProblem([string] $Path, [string] $Text) {
    foreach ($row in Get-RunLine $Text) {
        if ($row.Line -cmatch '(^|[\s;&|(`/])python3?(\s|$)') {
            "${Path}:$($row.Number): $(Get-Where $row) starts Python; write the step in PowerShell"
        }
    }
    $number = 0
    foreach ($line in $Text -split "`n") {
        $number++
        if ($line -cmatch '^\s*(- )?uses: actions/setup-python@') { "${Path}:${number}: sets up Python; no step needs it" }
    }
}

# Returns each use of a libtmux/.github or libtmux/setup-tmux action that is not pinned to a full commit.
function Get-UnpinnedActionProblem([string] $Path, [string] $Text) {
    $number = 0
    foreach ($line in $Text -split "`n") {
        $number++
        $use = [regex]::Match($line, '^\s*(?:- )?uses: libtmux/(?:\.github/actions/([\w-]+)|(setup-tmux))@(\S*)')
        if ($use.Success -and $use.Groups[3].Value -cnotmatch '^[0-9a-f]{40}$') {
            $name = if ($use.Groups[1].Success) { $use.Groups[1].Value } else { $use.Groups[2].Value }
            "${Path}:${number}: the $name action must be pinned to a full commit SHA"
        }
    }
}

# Returns every problem of every workflow in a repository checkout.
function Test-RepositoryWorkflows([string] $Root) {
    $workflows = Join-Path $Root '.github/workflows'
    $problems = [Collections.Generic.List[string]]::new()
    $ci = Get-Content -LiteralPath (Join-Path $workflows 'ci.yml') -Raw
    $manifest = Read-MatrixManifest (Join-Path $Root 'scripts/plan-matrix/matrix.json')
    foreach ($problem in Test-CiWorkflow $ci $manifest) { $problems.Add("ci.yml: $problem") }
    foreach ($problem in Test-ReleaseWorkflow (Get-Content -LiteralPath (Join-Path $workflows 'release.yml') -Raw)) {
        $problems.Add("release.yml: $problem")
    }
    foreach ($problem in Test-CleanupWorkflow (Get-Content -LiteralPath (Join-Path $workflows 'docs-preview-cleanup.yml') -Raw)) {
        $problems.Add("docs-preview-cleanup.yml: $problem")
    }
    foreach ($file in Get-ChildItem -LiteralPath $workflows -Filter '*.yml') {
        $text = Get-Content -LiteralPath $file.FullName -Raw
        $path = ".github/workflows/$($file.Name)"
        $found = @(Get-RawAptProblem $path $text)
        $found += @(Get-PythonProblem $path $text)
        $found += @(Get-UnpinnedActionProblem $path $text)
        foreach ($problem in $found) {
            if ($problem) { $problems.Add($problem) }
        }
    }
    $problems.ToArray()
}

Export-ModuleMember -Function Get-WorkflowJobs, Test-CiWorkflow, Test-ReleaseWorkflow, Test-CleanupWorkflow,
Get-RawAptProblem, Get-PythonProblem, Get-UnpinnedActionProblem, Test-RepositoryWorkflows
