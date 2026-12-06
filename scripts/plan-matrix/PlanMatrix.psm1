# Plans the Linux CI matrix from matrix.json and the event. PlanMatrix.ps1 is
# the command line; tests/PlanMatrix.Tests.ps1 holds the rules to account.
Set-StrictMode -Version Latest

$script:Scopes = @('edges', 'full', 'custom')
$script:TmateModes = @('off', 'before-tests', 'on-failure')
$script:Events = @('push', 'pull_request', 'workflow_dispatch')
# Every item of tmux-ref is checked against this before it reaches a shell or a git command.
$script:RefPattern = '^[A-Za-z0-9._/-]{1,64}\z'
$script:AbbreviatedSha = '^[0-9a-f]{7,39}\z'
# A mistyped list should fail rather than fan out into a huge matrix.
$script:MaxRefs = 8
# The build job and the gate, which every run has.
$script:FixedJobs = 2
# Jobs named in the workflow that no matrix produces.
$script:PackageJob = 'build and pack PowerShell modules'
$script:GateJob = 'powershell gate'

function Stop-Plan([string] $Message) {
    throw [InvalidOperationException]::new($Message)
}

function Read-MatrixManifest {
    [CmdletBinding()]
    param([string] $Path = (Join-Path $PSScriptRoot 'matrix.json'))
    Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json -AsHashtable
}

function Split-List([string] $Value) {
    $items = [Collections.Generic.List[string]]::new()
    foreach ($each in $Value.Split(',')) {
        $item = $each.Trim()
        if ($item -and !$items.Contains($item)) { $items.Add($item) }
    }
    $items.ToArray()
}

function Resolve-PlanScope([string] $EventName, [string] $Scope) {
    if ($Scope) {
        if ($Scope -cnotin $script:Scopes) {
            Stop-Plan "scope must be one of $($script:Scopes -join ', '), not '$Scope'"
        }
        return $Scope
    }
    if ($EventName -cin $script:Events) { return 'edges' }
    Stop-Plan "no scope is defined for the '$EventName' event"
}

function Get-EdgeVersions([string[]] $Supported) {
    $edges = [Collections.Generic.List[string]]::new()
    if ($Supported.Count) {
        $edges.Add($Supported[0])
        if ($Supported[-1] -cne $Supported[0]) { $edges.Add($Supported[-1]) }
    }
    $edges.ToArray()
}

function Assert-ScopeInputs([string] $Scope, [string] $TmuxRef) {
    if ($TmuxRef -and $Scope -cne 'custom') { Stop-Plan 'tmux-ref is only used with scope custom' }
}

function Assert-PlanCells($Cells) {
    if (!@($Cells).Count) { Stop-Plan 'the plan has no test leg' }
}

function Select-PowerShellVersions($Manifest, [string] $Requested) {
    $available = [ordered]@{}
    foreach ($each in $Manifest.powershell) { $available[$each.version] = $each }
    $chosen = @(Split-List $Requested)
    foreach ($version in $chosen) {
        if (!$available.Contains($version)) {
            Stop-Plan "pwsh must name versions from $($available.Keys -join ', '), not '$version'"
        }
    }
    if ($chosen.Count) { foreach ($version in $chosen) { $available[$version] } } else { $Manifest.powershell }
}

function Test-PlanRef([string] $Item) {
    if ($Item -cnotmatch $script:RefPattern) {
        Stop-Plan "tmux-ref item '$Item' must match $($script:RefPattern -replace '\\z$', '$')"
    }
    if ($Item.StartsWith('-') -or $Item.Contains('..') -or $Item.EndsWith('.lock') -or $Item.EndsWith('/')) {
        Stop-Plan "tmux-ref item '$Item' is not a usable git ref"
    }
    if ($Item -cmatch $script:AbbreviatedSha) {
        Stop-Plan "tmux-ref item '$Item' looks like an abbreviated commit; give the full 40-hex SHA"
    }
    $Item
}

function Get-CustomRefs([string] $TmuxRef) {
    $items = @(Split-List $TmuxRef)
    if (!$items.Count) { Stop-Plan 'scope custom needs tmux-ref, a comma-separated list of tmux refs' }
    if ($items.Count -gt $script:MaxRefs) {
        Stop-Plan "tmux-ref names $($items.Count) refs; at most $($script:MaxRefs) fit one run"
    }
    foreach ($item in $items) { Test-PlanRef $item }
}

# A name in the table keeps its pinned commit. Any other ref is resolved to a commit
# and built from source when the job runs.
function Get-TmuxEntries($Manifest, [string] $Scope, [string] $TmuxRef) {
    $table = [ordered]@{}
    foreach ($each in @($Manifest.supported) + @($Manifest.development)) { $table[$each.tmux] = $each }
    $supported = [string[]] @($Manifest.supported | ForEach-Object { $_.tmux })
    if ($Scope -ceq 'full') { return @($table.Values) }
    if ($Scope -ceq 'edges') { return @(Get-EdgeVersions $supported | ForEach-Object { $table[$_] }) }
    @(Get-CustomRefs $TmuxRef | ForEach-Object {
            if ($table.Contains($_)) { $table[$_] } else { @{ tmux = $_; commit = '' } }
        })
}

function New-PlanCell($PowerShell, $Tmux) {
    [ordered]@{
        powershell  = $PowerShell.version
        tmux        = $Tmux.tmux
        tmux_commit = $Tmux.commit
        # Artifact names cannot hold a slash, which a branch name can.
        slug        = $Tmux.tmux.Replace('/', '-')
        tmate       = 'off'
    }
}

# The refusal lanes run on the first PowerShell version.
function Select-PlanLanes($Manifest, [string] $Scope) {
    if ($Scope -cne 'full') { return @{ reject = @(); old_daemon = @() } }
    $base = $Manifest.powershell[0]
    $client = $Manifest.supported[0]
    @{
        reject     = @($Manifest.rejected | ForEach-Object {
                [ordered]@{ powershell = $base.version
                    tmux = $_.tmux; tmux_commit = $_.commit }
            })
        old_daemon = @($Manifest.oldDaemon | ForEach-Object {
                [ordered]@{ powershell = $base.version
                    tmux = $_.tmux; tmux_commit = $_.commit
                    client_tmux = $client.tmux; client_commit = $client.commit }
            })
    }
}

# Gives exactly one leg the debug session, or fails.
function Set-PlanTmate([string] $EventName, [string] $Mode, $Cells, $Lanes) {
    if ($Mode -cnotin $script:TmateModes) {
        Stop-Plan "tmate must be one of $($script:TmateModes -join ', '), not '$Mode'"
    }
    if ($Mode -ceq 'off') { return }
    if ($EventName -cne 'workflow_dispatch') { Stop-Plan 'tmate is only available on a workflow_dispatch run' }
    $legs = @($Cells).Count + @($Lanes.reject).Count + @($Lanes.old_daemon).Count
    if ($legs -ne 1) {
        Stop-Plan "tmate needs exactly one leg and this run has $legs; use scope custom with one tmux-ref and one pwsh version"
    }
    @($Cells)[0].tmate = $Mode
}

function Test-MatrixJobPlanned($Plan) {
    $Plan.scope -cne 'edges' -or @($Plan.matrix.include | Where-Object { $_.tmate -cne 'off' }).Count -gt 0
}

function Assert-FullRetired($Manifest, [string[]] $Edges) {
    if (-not $Manifest.Contains('fullRetired')) { return @() }
    $supported = [string[]] @($Manifest.supported | ForEach-Object { $_.tmux })
    $retired = [string[]] @($Manifest.fullRetired)
    foreach ($version in $retired) {
        if ($version -cnotin $supported) {
            Stop-Plan "fullRetired entry '$version' is not in supported"
        }
        if ($version -cin $Edges) {
            Stop-Plan "fullRetired may not retire endpoint '$version'"
        }
    }
    $retired
}

function Get-FullMatrixCells($Manifest, [string] $RequestedPwsh) {
    $shells = @(Select-PowerShellVersions $Manifest $RequestedPwsh)
    $supported = @($Manifest.supported)
    $development = @($Manifest.development)
    $supportedNames = [string[]] @($supported | ForEach-Object { $_.tmux })
    $edges = Get-EdgeVersions $supportedNames
    $retired = @(Assert-FullRetired $Manifest $edges)
    $cells = [Collections.Generic.List[object]]::new()
    if ($RequestedPwsh) {
        foreach ($tmux in @($supported | Where-Object { $_.tmux -cnotin $retired }) + $development) {
            foreach ($shell in $shells) { $cells.Add((New-PlanCell $shell $tmux)) }
        }
        return $cells.ToArray()
    }
    $primaryShell = $shells[-1]
    foreach ($tmux in $supported) {
        if ($tmux.tmux -cin $retired) { continue }
        $targetShells = if ($tmux.tmux -cin $edges) { $shells } else { @($primaryShell) }
        foreach ($shell in $targetShells) { $cells.Add((New-PlanCell $shell $tmux)) }
    }
    foreach ($tmux in $development) { $cells.Add((New-PlanCell $primaryShell $tmux)) }
    $cells.ToArray()
}

function New-MatrixPlan {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Manifest,
        [Parameter(Mandatory)] [string] $EventName,
        [string] $Scope = '',
        [string] $TmuxRef = '',
        [string] $Pwsh = '',
        [string] $Tmate = ''
    )
    $chosen = Resolve-PlanScope $EventName $Scope
    Assert-ScopeInputs $chosen $TmuxRef
    $cells = @(if ($chosen -ceq 'full') {
            Get-FullMatrixCells $Manifest $Pwsh
        } else {
            foreach ($tmux in @(Get-TmuxEntries $Manifest $chosen $TmuxRef)) {
                foreach ($shell in @(Select-PowerShellVersions $Manifest $Pwsh)) { New-PlanCell $shell $tmux }
            }
        })
    Assert-PlanCells $cells
    $lanes = Select-PlanLanes $Manifest $chosen
    Set-PlanTmate $EventName $(if ($Tmate) { $Tmate } else { 'off' }) $cells $lanes
    $plan = [ordered]@{
        scope      = $chosen
        matrix     = [ordered]@{ include = $cells }
        reject     = @($lanes.reject)
        old_daemon = @($lanes.old_daemon)
    }
    $matrixJobs = if (Test-MatrixJobPlanned $plan) { $cells.Count } else { 0 }
    $rejectJobs = if (@($lanes.reject).Count) { 1 } else { 0 }
    $oldDaemonJobs = if (@($lanes.old_daemon).Count) { 1 } else { 0 }
    $plan.expected_jobs = $script:FixedJobs + $matrixJobs + $rejectJobs + $oldDaemonJobs
    $plan
}

# Names the jobs a plan produces, as the workflow names them.
function Get-PlanJobNames($Plan) {
    $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($name in @($script:PackageJob, $script:GateJob)) { $null = $names.Add($name) }
    if (Test-MatrixJobPlanned $Plan) {
        foreach ($each in $Plan.matrix.include) { $null = $names.Add("PowerShell $($each.powershell) / tmux $($each.tmux)") }
    }
    if (@($Plan.reject).Count) { $null = $names.Add('unsupported tmux versions rejected') }
    if (@($Plan.old_daemon).Count) { $null = $names.Add('old daemons rejected behind supported client') }
    , $names
}

# Names every job of a full-scope run, which is what a release is bound to.
function Get-FullJobNames($Manifest) {
    Get-PlanJobNames (New-MatrixPlan -Manifest $Manifest -EventName workflow_dispatch -Scope full)
}

function Get-NeedResult($Needs, [string] $Job) {
    if ($Needs.ContainsKey($Job) -and $Needs[$Job] -is [System.Collections.IDictionary] -and $Needs[$Job].Contains('result')) {
        return [string] $Needs[$Job]['result']
    }
    ''
}

# The build job must succeed. Each downstream lane must succeed when the plan
# scheduled it and be skipped when the plan left it out, so a skipped lane
# that was planned cannot pass.
function Test-GateNeeds($Needs) {
    $problems = [Collections.Generic.List[string]]::new()
    $portResult = Get-NeedResult $Needs 'port'
    if ($portResult -cne 'success') {
        $problems.Add("port finished $(if ($portResult) { $portResult } else { 'missing' }), not success")
    }
    $outputs = @{}
    if ($Needs.ContainsKey('port') -and $Needs['port'] -is [System.Collections.IDictionary] -and $Needs['port'].Contains('outputs')) {
        $outputs = $Needs['port']['outputs']
    }
    foreach ($pair in @(@('matrix', 'run_matrix'), @('reject', 'run_reject'), @('reject-old-daemon', 'run_old_daemon'))) {
        $planned = $outputs.Contains($pair[1]) -and $outputs[$pair[1]] -ceq 'true'
        $wanted = if ($planned) { 'success' } else { 'skipped' }
        $result = Get-NeedResult $Needs $pair[0]
        if ($result -cne $wanted) {
            $problems.Add("$($pair[0]) finished $(if ($result) { $result } else { 'missing' }), not $wanted")
        }
    }
    $problems.ToArray()
}

function Get-PlanSummary($Plan) {
    $lines = [Collections.Generic.List[string]]::new()
    $lines.Add("### tmux plan: $($Plan.scope)")
    $lines.Add('')
    $lines.Add("Expected jobs in this workflow: $($Plan.expected_jobs)")
    $lines.Add('')
    $mode = if (Test-MatrixJobPlanned $Plan) { 'job' } else { 'inline in build job' }
    foreach ($each in $Plan.matrix.include) { $lines.Add("- PowerShell $($each.powershell) with tmux $($each.tmux) ($mode)") }
    foreach ($each in $Plan.reject) { $lines.Add("- tmux $($each.tmux) is refused") }
    foreach ($each in $Plan.old_daemon) { $lines.Add("- tmux $($each.tmux) daemon is refused") }
    ($lines -join "`n") + "`n"
}

# Flattens a plan into single-line workflow outputs.
function Get-PlanOutputs($Plan) {
    $runMatrix = Test-MatrixJobPlanned $Plan
    $edgeTargets = [Collections.Generic.List[object]]::new()
    if (-not $runMatrix) {
        $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach ($each in $Plan.matrix.include) {
            if ($seen.Add($each.tmux)) { $edgeTargets.Add($each) }
        }
    }
    $reject = @($Plan.reject)
    $oldDaemon = @($Plan.old_daemon)
    [ordered]@{
        scope                    = $Plan.scope
        matrix                   = ConvertTo-Json -InputObject $Plan.matrix -Compress -Depth 6
        run_matrix               = if ($runMatrix) { 'true' } else { 'false' }
        edge_tmux_0              = if ($edgeTargets.Count -gt 0) { $edgeTargets[0].tmux } else { '' }
        edge_tmux_0_commit       = if ($edgeTargets.Count -gt 0) { $edgeTargets[0].tmux_commit } else { '' }
        edge_tmux_1              = if ($edgeTargets.Count -gt 1) { $edgeTargets[1].tmux } else { '' }
        edge_tmux_1_commit       = if ($edgeTargets.Count -gt 1) { $edgeTargets[1].tmux_commit } else { '' }
        reject                   = ConvertTo-Json -InputObject $reject -Compress -Depth 6
        run_reject               = if ($reject.Count) { 'true' } else { 'false' }
        reject_powershell        = if ($reject.Count) { $reject[0].powershell } else { '' }
        reject_tmux_0            = if ($reject.Count -gt 0) { $reject[0].tmux } else { '' }
        reject_tmux_0_commit     = if ($reject.Count -gt 0) { $reject[0].tmux_commit } else { '' }
        reject_tmux_1            = if ($reject.Count -gt 1) { $reject[1].tmux } else { '' }
        reject_tmux_1_commit     = if ($reject.Count -gt 1) { $reject[1].tmux_commit } else { '' }
        old_daemon               = ConvertTo-Json -InputObject $oldDaemon -Compress -Depth 6
        run_old_daemon           = if ($oldDaemon.Count) { 'true' } else { 'false' }
        old_daemon_powershell    = if ($oldDaemon.Count) { $oldDaemon[0].powershell } else { '' }
        old_daemon_client_tmux   = if ($oldDaemon.Count) { $oldDaemon[0].client_tmux } else { '' }
        old_daemon_client_commit = if ($oldDaemon.Count) { $oldDaemon[0].client_commit } else { '' }
        old_daemon_tmux_0        = if ($oldDaemon.Count -gt 0) { $oldDaemon[0].tmux } else { '' }
        old_daemon_tmux_0_commit = if ($oldDaemon.Count -gt 0) { $oldDaemon[0].tmux_commit } else { '' }
        old_daemon_tmux_1        = if ($oldDaemon.Count -gt 1) { $oldDaemon[1].tmux } else { '' }
        old_daemon_tmux_1_commit = if ($oldDaemon.Count -gt 1) { $oldDaemon[1].tmux_commit } else { '' }
        expected_jobs            = [string] $Plan.expected_jobs
    }
}

function Clear-EdgeBuildEvidence([string] $BuildDir) {
    foreach ($pattern in 'test-Product.json', 'test-Documentation.json', 'guide-skips-*.json') {
        Get-ChildItem -LiteralPath $BuildDir -Filter $pattern -ErrorAction SilentlyContinue | Remove-Item -Force
    }
}

function Save-EdgeCellEvidence([string] $BuildDir, [string] $PackageRoot, [string] $TargetDir) {
    $null = New-Item -ItemType Directory -Path $TargetDir -Force
    foreach ($pattern in 'test-Product.json', 'test-Documentation.json', 'guide-skips-*.json') {
        Get-ChildItem -LiteralPath $BuildDir -Filter $pattern -ErrorAction SilentlyContinue |
            Copy-Item -Destination $TargetDir -Force
    }
    $packageEvidence = Join-Path $PackageRoot 'package-evidence.json'
    if (Test-Path -LiteralPath $packageEvidence) {
        Copy-Item -LiteralPath $packageEvidence -Destination $TargetDir -Force
    }
}

function Resolve-EdgePwsh([string] $Version, [string] $DefaultPwshRoot, [string] $InstallRoot, [string] $InstallerPath) {
    $defaultBinary = Join-Path $DefaultPwshRoot 'pwsh'
    $bootstrapBinary = [Environment]::ProcessPath
    if (Test-Path -LiteralPath $defaultBinary) {
        $bootstrapBinary = $defaultBinary
        $found = (& $defaultBinary -NoLogo -NoProfile -Command '$PSVersionTable.PSVersion.ToString()').Trim()
        if ($LASTEXITCODE -eq 0 -and $found -ceq $Version) { return $defaultBinary }
    }
    if (-not $bootstrapBinary -or -not (Test-Path -LiteralPath $bootstrapBinary)) {
        Stop-Plan 'no PowerShell executable found to run the installer'
    }
    $targetDir = Join-Path $InstallRoot "powershell-$Version"
    $targetBinary = Join-Path $targetDir 'pwsh'
    if (-not (Test-Path -LiteralPath $targetBinary)) {
        $null = & $bootstrapBinary -NoLogo -NoProfile -File $InstallerPath -Version $Version -Destination $targetDir
        if ($LASTEXITCODE) { Stop-Plan "installing PowerShell $Version failed (exit $LASTEXITCODE)" }
        if (-not (Test-Path -LiteralPath $targetBinary)) { Stop-Plan "installed PowerShell $Version missing at $targetBinary" }
    }
    [string] $targetBinary
}

function Invoke-EdgeCommand([string] $Pwsh, [string[]] $Arguments) {
    & $Pwsh -NoLogo -NoProfile @Arguments
    if ($LASTEXITCODE) { Stop-Plan "command failed with exit ${LASTEXITCODE}: $($Arguments -join ' ')" }
}

function Invoke-EdgeMatrix {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Cells,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $TmuxMap,
        [Parameter(Mandatory)] [string] $PackageRoot,
        [Parameter(Mandatory)] [string] $EvidenceRoot,
        [Parameter(Mandatory)] [string] $RepoRoot,
        [Parameter(Mandatory)] [string] $DefaultPwshRoot,
        [Parameter(Mandatory)] [string] $PowerShellInstallRoot,
        [scriptblock] $PwshResolver,
        [scriptblock] $StepRunner
    )
    $installer = Join-Path $RepoRoot 'scripts/install-powershell/InstallPowerShell.ps1'
    $verifier = Join-Path $RepoRoot 'scripts/verify-package/VerifyPackage.ps1'
    $runner = Join-Path $RepoRoot 'eng/Test.ps1'
    $buildDir = Join-Path $RepoRoot 'build'
    $resolvePwsh = if ($PwshResolver) { $PwshResolver } else {
        { param($v) Resolve-EdgePwsh $v $DefaultPwshRoot $PowerShellInstallRoot $installer }
    }
    $runStep = if ($StepRunner) { $StepRunner } else {
        { param($p, $a) Invoke-EdgeCommand $p $a }
    }
    $failures = [Collections.Generic.List[string]]::new()
    $originalPath = $env:PATH
    $originalTmux = $env:TMUX_BINARY
    foreach ($cell in @($Cells)) {
        $pwshVersion = [string] $cell['powershell']
        $tmuxName = [string] $cell['tmux']
        $slug = [string] $cell['slug']
        Write-Host "=== Edge cell: PowerShell $pwshVersion / tmux $tmuxName ==="
        if (-not $TmuxMap.Contains($tmuxName) -or [string]::IsNullOrWhiteSpace([string] $TmuxMap[$tmuxName])) {
            $failures.Add("PowerShell $pwshVersion / tmux ${tmuxName}: missing tmux binary path")
            continue
        }
        $tmuxBinary = [string] $TmuxMap[$tmuxName]
        $tmuxDir = Split-Path $tmuxBinary
        $evidenceDir = Join-Path $EvidenceRoot "powershell-$pwshVersion-tmux-$slug"
        try {
            $pwsh = & $resolvePwsh $pwshVersion
            $env:PATH = $tmuxDir + [IO.Path]::PathSeparator + $originalPath
            $env:TMUX_BINARY = $tmuxBinary
            Clear-EdgeBuildEvidence $buildDir
            & $runStep $pwsh @('-File', $verifier, '-PackageRoot', $PackageRoot, '-ExpectedTmux', $tmuxBinary)
            & $runStep $pwsh @('-File', $runner, '-Suite', 'InstallByName', '-PackageRoot', $PackageRoot)
            & $runStep $pwsh @('-File', $runner, '-Suite', 'Product', '-PackageRoot', $PackageRoot)
            & $runStep $pwsh @('-File', $runner, '-Suite', 'Documentation', '-PackageRoot', $PackageRoot)
            Write-Host "PASS edge cell: PowerShell $pwshVersion / tmux $tmuxName"
        } catch {
            $message = $_.Exception.Message
            Write-Host "::error::Edge cell failed (PowerShell $pwshVersion / tmux $tmuxName): $message"
            $failures.Add("PowerShell $pwshVersion / tmux ${tmuxName}: $message")
        } finally {
            Save-EdgeCellEvidence $buildDir $PackageRoot $evidenceDir
            $env:PATH = $originalPath
            $env:TMUX_BINARY = $originalTmux
        }
    }
    if ($failures.Count) {
        Stop-Plan "edge matrix failed ($($failures.Count) cell(s)): $($failures -join '; ')"
    }
}

function Invoke-RejectLane {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Targets,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $TmuxMap,
        [Parameter(Mandatory)] [string] $Pwsh,
        [Parameter(Mandatory)] [string] $PackageRoot,
        [Parameter(Mandatory)] [string] $RepoRoot,
        [scriptblock] $StepRunner
    )
    $verifier = Join-Path $RepoRoot 'scripts/verify-package/VerifyPackage.ps1'
    $runner = Join-Path $RepoRoot 'eng/Test.ps1'
    $runStep = if ($StepRunner) { $StepRunner } else { { param($p, $a) Invoke-EdgeCommand $p $a } }
    $origPath, $origTmux, $origRejected = $env:PATH, $env:TMUX_BINARY, $env:LIBTMUX_REQUIRE_REJECTED
    $failures = [Collections.Generic.List[string]]::new()
    try {
        foreach ($entry in @($Targets)) {
            $tmux = [string] $entry['tmux']
            if (-not $TmuxMap.Contains($tmux) -or [string]::IsNullOrWhiteSpace([string] $TmuxMap[$tmux])) {
                $failures.Add("tmux ${tmux}: missing binary path")
                continue
            }
            $binary = [string] $TmuxMap[$tmux]
            $env:PATH = (Split-Path $binary) + [IO.Path]::PathSeparator + $origPath
            $env:TMUX_BINARY = $binary
            $env:LIBTMUX_REQUIRE_REJECTED = $tmux
            try {
                & $runStep $Pwsh @('-File', $verifier, '-PackageRoot', $PackageRoot, '-ExpectedTmux', $binary)
                & $runStep $Pwsh @('-File', $runner, '-Suite', 'VersionCheck', '-PackageRoot', $PackageRoot)
            } catch {
                $failures.Add("tmux ${tmux}: $($_.Exception.Message)")
            }
        }
    } finally {
        $env:PATH, $env:TMUX_BINARY, $env:LIBTMUX_REQUIRE_REJECTED = $origPath, $origTmux, $origRejected
    }
    if ($failures.Count) { Stop-Plan "reject lane failed ($($failures.Count)): $($failures -join '; ')" }
}

function Invoke-OldDaemonLane {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] $Targets,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $TmuxMap,
        [Parameter(Mandatory)] [string] $ClientBinary,
        [Parameter(Mandatory)] [string] $Pwsh,
        [Parameter(Mandatory)] [string] $PackageRoot,
        [Parameter(Mandatory)] [string] $RepoRoot,
        [scriptblock] $StepRunner
    )
    if ([string]::IsNullOrWhiteSpace($ClientBinary)) { Stop-Plan 'old-daemon lane requires a client tmux binary path' }
    $runner = Join-Path $RepoRoot 'eng/Test.ps1'
    $runStep = if ($StepRunner) { $StepRunner } else { { param($p, $a) Invoke-EdgeCommand $p $a } }
    $origPath, $origTmux, $origDaemon, $origReq = $env:PATH, $env:TMUX_BINARY, $env:LIBTMUX_OLD_DAEMON, $env:LIBTMUX_REQUIRE_OLD_DAEMON
    $failures = [Collections.Generic.List[string]]::new()
    try {
        $env:PATH = (Split-Path $ClientBinary) + [IO.Path]::PathSeparator + $origPath
        $env:TMUX_BINARY = $ClientBinary
        foreach ($entry in @($Targets)) {
            $tmux = [string] $entry['tmux']
            if (-not $TmuxMap.Contains($tmux) -or [string]::IsNullOrWhiteSpace([string] $TmuxMap[$tmux])) {
                $failures.Add("daemon ${tmux}: missing binary path")
                continue
            }
            $env:LIBTMUX_OLD_DAEMON = [string] $TmuxMap[$tmux]
            $env:LIBTMUX_REQUIRE_OLD_DAEMON = $tmux
            try {
                & $runStep $Pwsh @('-File', $runner, '-Suite', 'VersionCheck', '-PackageRoot', $PackageRoot)
            } catch {
                $failures.Add("daemon ${tmux}: $($_.Exception.Message)")
            }
        }
    } finally {
        $env:PATH, $env:TMUX_BINARY, $env:LIBTMUX_OLD_DAEMON, $env:LIBTMUX_REQUIRE_OLD_DAEMON = $origPath, $origTmux, $origDaemon, $origReq
    }
    if ($failures.Count) { Stop-Plan "old-daemon lane failed ($($failures.Count)): $($failures -join '; ')" }
}

Export-ModuleMember -Function Read-MatrixManifest, New-MatrixPlan, Test-MatrixJobPlanned, Get-PlanJobNames, Get-FullJobNames,
Test-GateNeeds, Get-PlanSummary, Get-PlanOutputs, Split-List, Invoke-EdgeMatrix, Invoke-RejectLane, Invoke-OldDaemonLane
