# Outer integration: checks source isolation with disposable Git repositories.
param([string] $BootstrapScript = (Join-Path (Split-Path $PSScriptRoot) 'eng/BootstrapReview.ps1'))

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$root = Split-Path $PSScriptRoot
# The script runs in this process, so the sandbox it enters shows here. Start with none, and
# with a selector it must remove.
foreach ($name in @('TMUX_TMPDIR', 'LIBTMUX_TEST_SANDBOX', 'LIBTMUX_TEST_SANDBOX_OWNER')) {
    [Environment]::SetEnvironmentVariable($name, [NullString]::Value)
}
$env:LIBTMUX_SOCKET_PATH = '/decoy/socket'
$temporary = Join-Path ([IO.Path]::GetTempPath()) ('libtmux-bootstrap-test-' + [Guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $temporary

function Invoke-Git([string[]] $Arguments) {
    & git @Arguments
    if ($LASTEXITCODE) { throw "git $($Arguments[0]) failed in the bootstrap test." }
}

function Assert-BootstrapFailure([string] $Script, [string] $Output, [string] $Reason, [string] $CoreSource = '') {
    $failure = $null
    try {
        if ($CoreSource) { & $Script -OutputDirectory $Output -CoreSource $CoreSource }
        else { & $Script -OutputDirectory $Output }
    } catch {
        $failure = $_
    }
    if (!$failure) { throw "Bootstrap accepted an invalid source or output: $Reason" }
    if ($failure.Exception.Message -notmatch $Reason) {
        throw "Bootstrap failed for the wrong reason: $($failure.Exception.Message)"
    }
}

try {
    $checkout = Join-Path $temporary 'port'
    Invoke-Git @('clone', '--quiet', '--shared', $root, $checkout)
    $script = Join-Path $checkout 'eng/BootstrapReview.ps1'
    $candidate = $BootstrapScript
    if (!(Test-Path -LiteralPath $candidate)) { throw 'The source bootstrap script is missing.' }
    Copy-Item -LiteralPath $candidate -Destination $script
    Invoke-Git @('-C', $checkout, 'add', '--', 'eng/BootstrapReview.ps1')
    Invoke-Git @('-C', $checkout, '-c', 'user.name=Bootstrap Test', '-c', 'user.email=bootstrap@example.invalid',
        'commit', '--quiet', '--allow-empty', '-m', 'Add bootstrap test candidate')

    $existing = Join-Path $temporary 'existing'
    $null = New-Item -ItemType Directory -Path $existing
    Set-Content -LiteralPath (Join-Path $existing 'sentinel') -Value 'keep'
    Assert-BootstrapFailure $script $existing 'already exists'
    if ((Get-Content -LiteralPath (Join-Path $existing 'sentinel') -Raw).Trim() -cne 'keep') {
        throw 'Bootstrap changed an existing output directory.'
    }
    $sandbox = [Environment]::GetEnvironmentVariable('LIBTMUX_TEST_SANDBOX')
    if (!$sandbox -or [Environment]::GetEnvironmentVariable('TMUX_TMPDIR') -cne $sandbox -or
        $null -ne [Environment]::GetEnvironmentVariable('LIBTMUX_SOCKET_PATH')) {
        throw 'Bootstrap did not enter the test sandbox.'
    }

    Add-Content -LiteralPath (Join-Path $checkout 'README.md') -Value 'dirty'
    $dirtyOutput = Join-Path $temporary 'dirty-output'
    Assert-BootstrapFailure $script $dirtyOutput 'uncommitted changes'
    if (Test-Path -LiteralPath $dirtyOutput) { throw 'Bootstrap created output for a dirty source.' }
    Invoke-Git @('-C', $checkout, 'restore', '--', 'README.md')

    $wrongCore = Join-Path $temporary 'wrong-core'
    Invoke-Git @('init', '--quiet', $wrongCore)
    Set-Content -LiteralPath (Join-Path $wrongCore 'README.md') -Value 'wrong revision'
    Invoke-Git @('-C', $wrongCore, 'add', '--', 'README.md')
    Invoke-Git @('-C', $wrongCore, '-c', 'user.name=Bootstrap Test', '-c', 'user.email=bootstrap@example.invalid',
        'commit', '--quiet', '-m', 'Create wrong core revision')
    $wrongOutput = Join-Path $temporary 'wrong-output'
    Assert-BootstrapFailure $script $wrongOutput 'revision' $wrongCore
    if (Test-Path -LiteralPath $wrongOutput) { throw 'Bootstrap created output for the wrong core revision.' }

    $insideOutput = Join-Path $checkout 'bootstrap-output'
    Assert-BootstrapFailure $script $insideOutput 'outside both source checkouts' $wrongCore
    if (Test-Path -LiteralPath $insideOutput) { throw 'Bootstrap wrote inside the source checkout.' }

    $sourceLink = Join-Path $temporary 'source-link'
    $null = New-Item -ItemType SymbolicLink -Path $sourceLink -Target $checkout
    $linkedOutput = Join-Path $sourceLink 'bootstrap-output'
    Assert-BootstrapFailure $script $linkedOutput 'outside both source checkouts' $wrongCore
    if (Test-Path -LiteralPath $insideOutput) { throw 'Bootstrap followed an output link into source.' }

    $onlyPython3 = Join-Path $temporary 'only-python3'
    $null = New-Item -ItemType Directory -Path $onlyPython3
    foreach ($name in @('git', 'dotnet', 'python3')) {
        $sourceName = if ($name -eq 'python3') { @('python3', 'python') } else { @($name) }
        $binary = Get-Command $sourceName -CommandType Application -ErrorAction Stop | Select-Object -First 1
        $null = New-Item -ItemType SymbolicLink -Path (Join-Path $onlyPython3 $name) -Target $binary.Source
    }
    $originalPath = $env:PATH
    try {
        $env:PATH = $onlyPython3
        Assert-BootstrapFailure $script $existing 'already exists'
    } finally { $env:PATH = $originalPath }

    $fallback = Join-Path $temporary 'python-fallback'
    $null = New-Item -ItemType Directory -Path $fallback
    foreach ($name in @('git', 'dotnet', 'python')) {
        $sourceName = if ($name -eq 'python') { @('python3', 'python') } else { @($name) }
        $binary = Get-Command $sourceName -CommandType Application -ErrorAction Stop | Select-Object -First 1
        $null = New-Item -ItemType SymbolicLink -Path (Join-Path $fallback $name) -Target $binary.Source
    }
    $oldPython = Join-Path $fallback 'python3'
    # The shebang names this pwsh by path: the PATH set below holds no pwsh for `env` to find.
    Set-Content -LiteralPath $oldPython -Value "#!$([Environment]::ProcessPath) -NoProfile`n'Python 3.8.18'"
    [IO.File]::SetUnixFileMode($oldPython, [IO.UnixFileMode]::UserRead -bor
        [IO.UnixFileMode]::UserWrite -bor [IO.UnixFileMode]::UserExecute)
    try {
        $env:PATH = $fallback
        Assert-BootstrapFailure $script $existing 'already exists'
    } finally { $env:PATH = $originalPath }

    'PASS bootstrap source guards and Python interpreter selection'

    Invoke-Git @('-C', $wrongCore, 'checkout', '--quiet', '--detach', 'HEAD')
    $detachedRevision = & git -C $wrongCore rev-parse HEAD
    $buildScript = Join-Path $checkout 'eng/Build.ps1'
    Copy-Item -LiteralPath (Join-Path $root 'eng/Build.ps1') -Destination $buildScript
    & {
        # Stop at the pack boundary after checking the actual source receipt and arguments.
        $packReached = 'Detached source reached dotnet pack.'
        function dotnet {
            $outputIndex = [Array]::IndexOf($args, '-o')
            if ($args[0] -cne 'pack' -or $outputIndex -lt 0 -or
                $args -cnotcontains "-p:RepositoryCommit=$detachedRevision" -or
                $args -cnotcontains '-p:RepositoryBranch=') {
                throw 'Packing a detached source passed incorrect repository metadata.'
            }
            $receipt = Get-ChildItem -LiteralPath $args[$outputIndex + 1] -Filter 'source-*.json' |
                Get-Content -Raw | ConvertFrom-Json
            if ($receipt.revision -cne $detachedRevision -or $receipt.branch -cne '') {
                throw 'The source receipt did not record the detached revision and empty branch.'
            }
            throw $packReached
        }
        try { & $buildScript -PackCore -CoreSource $wrongCore }
        catch {
            if ($_.Exception.Message -cne $packReached) { throw }
            return
        }
        throw 'The build did not attempt to pack the detached source.'
    }
    'PASS detached core source provenance'

    Invoke-Git @('-C', $wrongCore, 'checkout', '--quiet', '-b', 'inventory-test')
    $badIndex = Join-Path $temporary 'unreadable-index'
    Set-Content -LiteralPath $badIndex -Value 'bad' -NoNewline
    $priorIndex = $env:GIT_INDEX_FILE
    try {
        $env:GIT_INDEX_FILE = $badIndex
        & {
            function dotnet {
                $outputIndex = [Array]::IndexOf($args, '-o')
                $receipt = Get-ChildItem -LiteralPath $args[$outputIndex + 1] -Filter 'source-*.json' |
                    Get-Content -Raw | ConvertFrom-Json
                throw "Pack ran after source enumeration failed and recorded $($receipt.files.Count) files."
            }
            try { & $buildScript -PackCore -CoreSource $wrongCore }
            catch {
                if ($_.Exception.Message -cne 'Cannot enumerate dependency source files.') { throw }
                return
            }
            throw 'The build accepted a source whose files could not be enumerated.'
        }
    } finally { $env:GIT_INDEX_FILE = $priorIndex }
    if (Get-ChildItem -LiteralPath (Join-Path $checkout 'build/nuget') -Force) {
        throw 'Refusing the unreadable source left output in the local package feed.'
    }
    'PASS unreadable core source inventory refused before pack'
} finally {
    Remove-Item -LiteralPath $temporary -Recurse -Force
}
