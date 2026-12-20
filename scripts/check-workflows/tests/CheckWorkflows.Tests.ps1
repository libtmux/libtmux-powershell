# Proves the workflow checks pass this repository's workflows and report each
# fault planted in them: a rule that cannot fail checks nothing.
[CmdletBinding()]
param([string] $Root = (Split-Path (Split-Path (Split-Path $PSScriptRoot))))

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Import-Module (Join-Path $PSScriptRoot '../CheckWorkflows.psm1') -Force
Import-Module (Join-Path $PSScriptRoot '../../plan-matrix/PlanMatrix.psm1') -Force
$module = Get-Module CheckWorkflows
$manifest = Read-MatrixManifest (Join-Path $Root 'scripts/plan-matrix/matrix.json')
$ci = Get-Content -LiteralPath (Join-Path $Root '.github/workflows/ci.yml') -Raw
$release = Get-Content -LiteralPath (Join-Path $Root '.github/workflows/release.yml') -Raw
$cleanup = Get-Content -LiteralPath (Join-Path $Root '.github/workflows/docs-preview-cleanup.yml') -Raw

function Assert-That([bool] $Condition, [string] $Message) {
    if (!$Condition) { throw $Message }
}

function Assert-Empty($Problems, [string] $Label) {
    $found = @($Problems | Where-Object { $_ })
    Assert-That (!$found.Count) "$Label reported: $($found -join '; ')"
}

# Replaces the first occurrence of `Old` and requires the named problem.
function Assert-Mutation([string] $Text, [string] $Old, [string] $New, [string] $Expected, [string] $Check = 'ci', [int] $Start = 0) {
    $at = $Text.IndexOf($Old, $Start, [StringComparison]::Ordinal)
    Assert-That ($at -ge 0) "The mutation must change the workflow: $Old"
    $changed = $Text.Remove($at, $Old.Length).Insert($at, $New)
    $problems = switch ($Check) {
        'ci' { @(Test-CiWorkflow $changed $manifest) }
        'release' { @(Test-ReleaseWorkflow $changed) }
        'cleanup' { @(Test-CleanupWorkflow $changed) }
    }
    Assert-That (@($problems | Where-Object { $_.Contains($Expected) }).Count -gt 0) `
        "Mutating '$Old' did not report '$Expected'; got: $($problems -join '; ')"
}

function Assert-CiMutation($Old, $New, $Expected) { Assert-Mutation $ci $Old $New $Expected }
function Assert-ReleaseMutation($Old, $New, $Expected) { Assert-Mutation $release $Old $New $Expected 'release' }
function Assert-CleanupMutation($Old, $New, $Expected) { Assert-Mutation $cleanup $Old $New $Expected 'cleanup' }

# ci.yml follows the plan.
Assert-Empty (Test-CiWorkflow $ci $manifest) 'ci.yml'
Assert-CiMutation 'matrix: ${{ fromJSON(needs.port.outputs.matrix) }}' "matrix: {tmux: ['3.8']}" 'matrix: the legs must come from the plan'
Assert-CiMutation 'REJECT_JSON: ${{ needs.port.outputs.reject }}' 'REJECT_JSON: []' 'reject: the legs must come from the plan'
Assert-CiMutation 'OLD_DAEMON_JSON: ${{ needs.port.outputs.old_daemon }}' 'OLD_DAEMON_JSON: []' 'reject-old-daemon: the legs must come from the plan'
Assert-CiMutation '      reject_powershell: ${{ steps.plan.outputs.reject_powershell }}' '' "port: must declare output 'reject_powershell'"

# A renamed job would not be found by the release gate.
Assert-CiMutation "name: PowerShell `${{ matrix.powershell }} / tmux `${{ matrix.tmux }}`n" "name: pwsh `${{ matrix.powershell }} on `${{ matrix.tmux }}`n" "job names differ from the release gate's job set"
Assert-CiMutation 'name: powershell gate' 'name: gate' "must be named 'powershell gate'"
Assert-CiMutation '    name: build and pack PowerShell modules' '    name: port modules' "must be named 'build and pack PowerShell modules'"

# A lane runs only when the plan asked for it.
Assert-CiMutation "if: needs.port.outputs.run_matrix == 'true'" 'if: always()' "matrix: if must be the plan's run_matrix output"
Assert-CiMutation "if: needs.port.outputs.run_reject == 'true'" 'if: always()' "reject: if must be the plan's run_reject output"
Assert-CiMutation "if: needs.port.outputs.run_old_daemon == 'true'" 'if: true' "reject-old-daemon: if must be the plan's run_old_daemon output"

# Downstream jobs wait on port only.
Assert-CiMutation "    name: build and pack PowerShell modules" "    needs: other`n    name: build and pack PowerShell modules" 'port: must not wait on another job'
$legName = "    needs: port`n    if: needs.port.outputs.run_matrix == 'true'`n    name: PowerShell `${{ matrix.powershell }} / tmux `${{ matrix.tmux }}`n"
Assert-CiMutation $legName $legName.Replace('needs: port', 'needs: other') 'matrix: needs must be port'

# tmux builds through libtmux/setup-tmux.
$gitRefInput = 'version: ${{ matrix.tmux_commit || format(''ref:{0}'', matrix.tmux) }}'
Assert-That ($ci.Contains($gitRefInput)) 'An unpinned tmux ref can select a release archive.'
Assert-CiMutation 'name: Select the tmux build' "name: Build tmux`n        run: sh autogen.sh`n      - name: Select the tmux build" 'build tmux with libtmux/setup-tmux'

# The gate keeps checking the plan.
Assert-CiMutation 'run: pwsh -NoLogo -NoProfile -File scripts/plan-matrix/PlanMatrix.ps1 gate' 'run: true' 'gate: must check the needs context'
Assert-CiMutation 'needs: [port, matrix, reject, reject-old-daemon]' 'needs: [port, matrix]' 'gate: needs must list'
Assert-CiMutation "    if: always()`n    name: powershell gate" "    name: powershell gate" 'gate: if must be always()'

# The CI can be called at a scope.
Assert-CiMutation "  workflow_call:`n" "  workflow_dispatch_2:`n" 'the scope input must be required'
$scopeInput = "        description: How much of the tmux table to cover. The release workflow passes full.`n        required: true`n"
Assert-CiMutation $scopeInput $scopeInput.Replace('required: true', 'required: false') 'the scope input must be required'

# YAML reads a bare off as the boolean false.
Assert-CiMutation "        default: 'off'`n" "        default: off`n" "quote 'off' in the tmate options"
Assert-CiMutation "options: ['off', before-tests, on-failure]" 'options: [off, before-tests, on-failure]' "quote 'off' in the tmate options"
Assert-CiMutation "      pwsh:`n" "      shell:`n" 'missing the pwsh input'

# An input reaches a script through env, never through the script text.
Assert-CiMutation '-TmuxRef "${TMUX_REF}"' '-TmuxRef "${{ inputs.tmux-ref }}"' 'pass an input to a script through env'

# A pin copied back into the workflow, which belongs in the manifest.
$commit = $manifest.supported[0].commit
Assert-CiMutation "run: printf 'TMUX_BINARY=%s\n' `"`${TMUX_BUILD}`"" "run: echo $commit; printf 'TMUX_BINARY=%s\n' `"`${TMUX_BUILD}`"" 'belongs in the manifest'
Assert-CiMutation "      - name: Select the tmux build`n" "      - name: Select the '$($manifest.supported[-1].tmux)' build`n" "tmux $($manifest.supported[-1].tmux) belongs in the manifest"

# The debugging session stays pinned, limited and bounded.
$sha = '35b54afac29c97fb54faba5b513f8fbd1882f113'
Assert-CiMutation "action-tmate@$sha # v3.24" 'action-tmate@v3.24' 'pinned to a full commit SHA'
Assert-CiMutation "          limit-access-to-actor: true`n" "          limit-access-to-actor: false`n" 'limited to the actor'
Assert-CiMutation "        timeout-minutes: 30`n        continue-on-error: true`n" "        continue-on-error: true`n" 'own time limit'
Assert-CiMutation "if: github.event_name == 'workflow_dispatch' && matrix.tmate == 'before-tests'" "if: matrix.tmate == 'before-tests'" 'runs only on a dispatch'
Assert-CiMutation "if: failure() && github.event_name == 'workflow_dispatch' && matrix.tmate == 'on-failure'" "if: failure() && github.event_name == 'workflow_dispatch'" 'on the leg the plan chose'
Assert-CiMutation "timeout-minutes: `${{ matrix.tmate == 'off' && 20 || 50 }}" 'timeout-minutes: 20' 'give the debugging leg more'
Assert-CiMutation "          TMATE: `${{ inputs.tmate }}`n" '' 'pass the tmate input through env'
Assert-CiMutation "      tmate:`n" "      debug:`n" 'missing the tmate input'

# A debugging session can be neither dropped nor moved out of the matrix.
$start = $ci.IndexOf("      - name: Debug session after a failure", [StringComparison]::Ordinal)
$end = $ci.IndexOf("`n`n", $start, [StringComparison]::Ordinal) + 2
$block = $ci.Substring($start, $end - $start)
$dropped = $ci.Remove($start, $end - $start)
Assert-That (@(Test-CiWorkflow $dropped $manifest) -contains 'the matrix must offer a debugging session before the tests and after a failure') 'A dropped debugging session passed.'
$gate = $dropped.IndexOf('      - name: Require every planned job', [StringComparison]::Ordinal)
$moved = $dropped.Insert($gate, $block)
Assert-That (@(Test-CiWorkflow $moved $manifest) -contains 'gate: a debugging session belongs only in the matrix') `
    'A debugging session moved into the gate passed.'

# A dispatch run must not share a cancelling group.
$group = "format('-{0}', github.run_id) || '' }}"
Assert-CiMutation $group "'' }}" "add github.run_id to a dispatch run's group"
Assert-CiMutation "`${{ github.event_name == 'workflow_dispatch' && format('-{0}', github.run_id) || '' }}" '-${{ github.run_id }}' "add github.run_id to a dispatch run's group"
Assert-CiMutation "  cancel-in-progress: true`n" "  cancel-in-progress: false`n" 'a superseded push must still be cancelled'
Assert-That (@(Test-CiWorkflow $ci.Replace("  reject:`n", "  rejected:`n") $manifest) -contains 'reject: missing job') `
    'A removed job passed.'

# Same-run validation requires successful full CI. Promotion selects a retained
# artifact and waits for CI to be skipped.
Assert-Empty (Test-ReleaseWorkflow $release) 'release.yml'
Assert-ReleaseMutation 'uses: ./.github/workflows/ci.yml' 'uses: libtmux/other/.github/workflows/ci.yml@v1' 'must call the CI workflow of this commit'
Assert-ReleaseMutation "      scope: full`n" "      scope: edges`n" 'at scope full'
Assert-ReleaseMutation "  ci:`n" "  ci:`n    name: tests`n" 'must keep the name'
Assert-ReleaseMutation "    needs: ci`n" "    needs: []`n" 'must wait for CI'
Assert-ReleaseMutation "      validation_artifact_id:`n" "      ci_run_id:`n" 'may not accept a generic CI run'
Assert-ReleaseMutation "      validation_artifact_id:`n" "      validation_run_id:`n" 'may not accept a generic CI run'
Assert-ReleaseMutation "      validation_artifact_id:`n" "      previous_run:`n" 'validation_artifact_id must be an optional string'
$master = "github.repository == 'libtmux/libtmux-powershell' && github.ref == 'refs/heads/master'"
Assert-ReleaseMutation "$master && inputs.validation_artifact_id == ''" $master 'full CI runs on master only without a validation artifact'
Assert-ReleaseMutation "refs/heads/master' && inputs.validation_artifact_id == ''" "refs/heads/dev' && inputs.validation_artifact_id == ''" 'full CI runs on master only without a validation artifact'
Assert-ReleaseMutation "!cancelled() && $master" $master 'gallery: require successful full CI or a selected validation artifact'
Assert-ReleaseMutation "needs.ci.result == 'success'" "needs.ci.result != 'failure'" 'gallery: require successful full CI or a selected validation artifact'
Assert-ReleaseMutation "needs.ci.result == 'skipped'" "needs.ci.result == 'failure'" 'gallery: require successful full CI or a selected validation artifact'

# Resolve the approved commit from the current run or the historical tag.
Assert-ReleaseMutation 'VALIDATION_ARTIFACT_ID: ${{ inputs.validation_artifact_id }}' 'VALIDATION_ARTIFACT_ID: ${{ github.run_id }}' 'gallery: resolve the tested commit through the release source script'
Assert-ReleaseMutation 'SOURCE_COMMIT: ${{ steps.source.outputs.commit }}' "SOURCE_COMMIT: `${{ steps.source.outputs.commit }}`n          VALIDATION_ARTIFACT_ID: `${{ github.run_id }}" 'gallery: resolve the tested commit through the release source script'
Assert-ReleaseMutation '@{ FromTag = $true }' '@{ Commit = $env:GITHUB_SHA }' 'gallery: resolve the tested commit through the release source script'
Assert-ReleaseMutation '@{ Commit = $env:GITHUB_SHA }' '@{ Commit = $env:RELEASE_TAG }' 'gallery: resolve the tested commit through the release source script'
Assert-ReleaseMutation 'ReleaseSource.ps1 @selection' 'ReleaseSource.ps1' 'gallery: resolve the tested commit through the release source script'

# Both branches must validate the chosen source and run before transferring
# packages. The transfer consumes only those verified IDs.
Assert-ReleaseMutation 'CI_RUN_ID: ${{ github.run_id }}' 'CI_RUN_ID: ${{ inputs.validation_artifact_id }}' 'gallery: verify the current run before downloading'
Assert-ReleaseMutation "id: provenance`n        if: inputs.validation_artifact_id == ''" "id: provenance`n        if: inputs.validation_artifact_id != ''" 'gallery: verify the current run before downloading'
Assert-ReleaseMutation "id: retained`n        if: inputs.validation_artifact_id != ''" "id: retained`n        if: inputs.validation_artifact_id == ''" 'gallery: verify the retained validation run before downloading'
Assert-ReleaseMutation '-ValidationArtifactId "${VALIDATION_ARTIFACT_ID}"' '-ValidationArtifactId "${CI_RUN_ID}"' 'gallery: verify the retained validation run before downloading'
Assert-ReleaseMutation 'artifact-ids: ${{ steps.retained.outputs.artifact_id || steps.provenance.outputs.artifact_id }}' 'artifact-ids: ${{ steps.provenance.outputs.artifact_id }}' 'gallery: download the verified artifact from the selected run'
Assert-ReleaseMutation 'run-id: ${{ steps.retained.outputs.run_id || github.run_id }}' 'run-id: ${{ github.run_id }}' 'gallery: download the verified artifact from the selected run'
Assert-ReleaseMutation 'digest-mismatch: error' 'digest-mismatch: warn' 'gallery: download the verified artifact from the selected run'
Assert-ReleaseMutation "github-token: `${{ inputs.validation_artifact_id && github.token || '' }}" 'github-token: ${{ github.token }}' 'gallery: download the verified artifact from the selected run'
$download = [regex]::Match($release, '(?m)^      - uses: actions/download-artifact@[^\r\n]+').Value
Assert-ReleaseMutation $download "$download`n$download" 'gallery: expected one download step'
Assert-ReleaseMutation 'digest-mismatch: error' "digest-mismatch: error`n          repository: another/project" 'gallery: download the verified artifact from the selected run'

$lookupFlags = '-ValidationArtifactId "${VALIDATION_ARTIFACT_ID}" -SourceCommit "${SOURCE_COMMIT}"'
$reordered = '-SourceCommit "${SOURCE_COMMIT}" -ValidationArtifactId "${VALIDATION_ARTIFACT_ID}"'
Assert-That ($release.Contains($lookupFlags)) 'The flags must be present before changing their order.'
Assert-Empty (Test-ReleaseWorkflow ($release.Replace($lookupFlags, $reordered))) 'reordered artifact lookup flags'

# A validation run keeps the step names inspected when its artifact is reused.
$resolveLabel = 'Resolve the tested package source'
$preserveLabel = 'Preserve release receipts and package archives'
Assert-ReleaseMutation "name: $resolveLabel" 'name: Resolve the tag' "gallery: expected one validation step named '$resolveLabel'"
Assert-ReleaseMutation "name: $preserveLabel" 'name: Keep the archives' "gallery: expected one validation step named '$preserveLabel'"

# Verify the downloaded retained receipt before the publisher can use it.
$receiptStart = $release.IndexOf('      - name: Verify the retained validation receipt', [StringComparison]::Ordinal)
Assert-That ($receiptStart -gt 0) 'The retained receipt step is missing.'
Assert-Mutation $release '-ValidationArtifactId "${VALIDATION_ARTIFACT_ID}"' '-ValidationArtifactId "${CI_RUN_ID}"' 'gallery: verify the retained receipt after downloading' 'release' $receiptStart
Assert-Mutation $release '-PackageRoot "${RUNNER_TEMP}/release-packages"' '-PackageRoot "${RUNNER_TEMP}/other-packages"' 'gallery: verify the retained receipt after downloading' 'release' $receiptStart
Assert-ReleaseMutation 'name: Verify the retained validation receipt' "name: Verify the retained validation receipt`n        continue-on-error: true" 'gallery: a failed receipt step must stop the release'
Assert-ReleaseMutation 'if: inputs.publish' 'if: always()' 'gallery: validate the downloaded packages before publishing'
Assert-ReleaseMutation '-SourceCommit "${SOURCE_COMMIT}" -ReleaseTag "${RELEASE_TAG}"' '-SourceCommit "${GITHUB_SHA}"' 'gallery: validate the downloaded packages before publishing'

# The preview cleanup runs on a close GitHub starts, for a same-repository pull request only.
Assert-Empty (Test-CleanupWorkflow $cleanup) 'docs-preview-cleanup.yml'
Assert-CleanupMutation "  pull_request:`n" "  pull_request_target:`n" 'must run on pull_request closed'
Assert-CleanupMutation "    types: [closed]`n" "    types: [closed]`n  pull_request_target:`n    types: [closed]`n" 'must run on pull_request closed'
Assert-CleanupMutation '    if: github.event.pull_request.head.repo.full_name == github.repository' '    if: always()' 'only a same-repository pull request'

# No run line calls apt or apt-get; the shared action does.
Assert-That (@(Get-RawAptProblem 'ci.yml' $ci).Count -eq 0) 'ci.yml calls apt directly.'
$sample = "jobs:`n  build:`n    steps:`n      - name: Install tmux`n        run: |`n          sudo apt-get update`n"
Assert-That ((Get-RawAptProblem 'ci.yml' $sample) -ceq "ci.yml:6: job build, step 'Install tmux' calls apt-get directly; use libtmux/.github/actions/apt-get") 'A raw apt-get was not reported with its place and the fix.'
foreach ($command in 'apt-get install --yes tmux', 'sudo apt install tmux', 'sudo -E apt-get update', 'DEBIAN_FRONTEND=noninteractive apt-get update',
    'sudo timeout 60 apt-get update', 'sudo apt-get update || true', 'true && sudo apt-get update') {
    $problems = @(Get-RawAptProblem 'ci.yml' "jobs:`n  a:`n    steps:`n      - run: $command`n")
    Assert-That ($problems.Count -eq 1 -and $problems[0].Contains('use libtmux/.github/actions/apt-get')) `
        "A way to call apt went unreported: $command"
}
$clean = "jobs:`n  build:`n    steps:`n      - name: Install tmux`n        run: |`n          # sudo apt-get update`n          echo `"apt is slow`"`n      - name: Not a script`n        with:`n          note: sudo apt-get update`n"
Assert-Empty (Get-RawAptProblem 'ci.yml' $clean) 'A comment, an echo and a non-script line'

# No workflow starts Python.
foreach ($file in Get-ChildItem -LiteralPath (Join-Path $Root '.github/workflows') -Filter '*.yml') {
    Assert-Empty (Get-PythonProblem $file.Name (Get-Content -LiteralPath $file.FullName -Raw)) "$($file.Name) Python rule"
}
$python = "jobs:`n  a:`n    steps:`n      - name: Check`n        run: python3 -c 'print(1)'`n"
Assert-That (@(Get-PythonProblem 'x.yml' $python).Count -eq 1) 'A python3 call went unreported.'
Assert-That (@(Get-PythonProblem 'x.yml' "      - uses: actions/setup-python@abc`n").Count -eq 1) 'A setup-python step went unreported.'
Assert-Empty (Get-PythonProblem 'x.yml' "      - run: echo pythonic`n") 'A word that only starts with python'

# A shared action is pinned to a full commit.
Assert-Empty (Get-UnpinnedActionProblem 'ci.yml' $ci) 'ci.yml pins'
foreach ($action in 'libtmux/.github/actions/apt-get', 'libtmux/setup-tmux') {
    foreach ($ref in 'main', 'v1', 'bd3bae7', '') {
        Assert-That (@(Get-UnpinnedActionProblem 'x.yml' "      - uses: $action@$ref`n").Count -eq 1) `
            "A shared action $action at '$ref' went unreported."
    }
}
'PASS workflow checks: this repository passes and each planted fault is reported'
