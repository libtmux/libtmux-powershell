. "$PSScriptRoot/Sandbox.ps1"
$null = Enter-TestSandbox

if (-not ('LibTmux.Testing.SocketCreatedSignal' -as [type])) {
    Add-Type -Path "$PSScriptRoot/SocketCreatedSignal.cs"
}

# Before tmux 3.7 a pane text wait attaches no control client: the library polls and reports it.
# A development build or release candidate of 3.7 ranks below 3.7 and polls too.
function Test-PollingExpected {
    param([Parameter(Mandatory)] [string] $TmuxPath)

    $banner = (& $TmuxPath -V)
    if ($banner -notmatch '^\S+ (?:next-)?(\d+\.\d+)') { throw "Unreadable tmux version banner: $banner" }
    $release = [version] $Matches[1]
    $floor = [version] '3.7'
    $release -lt $floor -or ($release -eq $floor -and $banner -match ' next-|-rc')
}

# tmux reads a pane directory from the kernel, so it reports the physical path
# even when the test reached the directory through a symlink such as /tmp.
function Resolve-PhysicalDirectory([string] $Path) {
    $fullPath = [IO.Path]::GetFullPath($Path)
    $root = [IO.Path]::GetPathRoot($fullPath)
    $resolved = $root
    foreach ($segment in [IO.Path]::GetRelativePath($root, $fullPath).Split(
        [IO.Path]::DirectorySeparatorChar, [StringSplitOptions]::RemoveEmptyEntries)) {
        $candidate = [IO.Path]::Combine($resolved, $segment)
        $target = [IO.DirectoryInfo]::new($candidate).ResolveLinkTarget($true)
        $resolved = if ($target) { Resolve-PhysicalDirectory $target.FullName } else { $candidate }
    }
    $resolved
}

function New-OwnedTmuxStartInfo {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Creates only a local ProcessStartInfo value without starting a process.')]
    param($Fixture, [string[]] $Arguments)

    $start = [System.Diagnostics.ProcessStartInfo]::new($Fixture.TmuxPath)
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.WorkingDirectory = $Fixture.DirectoryPath
    Clear-TestSandboxSelector $start
    $start.Environment['SHELL'] = '/bin/sh'
    foreach ($argument in @('-S', $Fixture.SocketPath, '-f', '/dev/null') + $Arguments) {
        $start.ArgumentList.Add($argument)
    }
    $start
}

function Invoke-OwnedTmux {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)] $Fixture,
        [Parameter(Mandatory)] [string[]] $Arguments,
        [switch] $AllowFailure,
        [scriptblock] $OnStarted,
        [System.Threading.CancellationToken] $CancellationToken = $Fixture.CancellationToken,
        [TimeSpan] $WaitTimeout = [TimeSpan]::FromSeconds(1),
        [int] $KillWaitMilliseconds = 1000,
        [switch] $KillProcessOnly
    )

    if ($CancellationToken.IsCancellationRequested) {
        throw [System.OperationCanceledException]::new($CancellationToken)
    }
    if ($Fixture.Closed) { throw 'The owned tmux fixture has been closed.' }
    $process = [System.Diagnostics.Process]::new()
    $process.StartInfo = New-OwnedTmuxStartInfo $Fixture $Arguments
    $started = $false
    try {
        $started = $process.Start()
        $Fixture.ClientProcesses.Add($process)
        $null = $Fixture.OwnedProcessIds.Add($process.Id)
        $output = $process.StandardOutput.ReadToEndAsync()
        $errorOutput = $process.StandardError.ReadToEndAsync()
        if ($OnStarted) { & $OnStarted $process }
        try {
            $null = $process.WaitForExitAsync($CancellationToken).WaitAsync(
                $WaitTimeout).GetAwaiter().GetResult()
        } catch {
            if ($_.Exception.InnerException) { throw $_.Exception.InnerException }
            throw
        }
        $result = [pscustomobject]@{
            ExitCode = $process.ExitCode
            StdOut = $output.GetAwaiter().GetResult()
            StdErr = $errorOutput.GetAwaiter().GetResult()
        }
        if ($result.ExitCode -ne 0 -and -not $AllowFailure) {
            throw "tmux $($Arguments[0]) failed ($($result.ExitCode)): $($result.StdErr.Trim())"
        }
        $result
    } finally {
        if ($started -and -not $process.HasExited) {
            $process.Kill(-not $KillProcessOnly)
            if (-not $process.WaitForExit($KillWaitMilliseconds)) { throw 'Owned tmux client did not exit.' }
        }
        if (-not $started) { $process.Dispose() }
    }
}

function ConvertTo-OwnedTmuxDiagnosticText {
    param([string] $Text)

    if ($Text.Length -gt 512) { $Text = $Text.Substring(0, 512) }
    $text = ($Text -replace '[\x00-\x1f\x7f]+', ' ' -replace
        '(?<![\w])(?:[A-Za-z]:[\\/]|/)[^\s''";,]+', '<path>').Trim()
    if ($text.Length -gt 160) { $text = $text.Substring(0, 160) + '...' }
    $text
}

function Get-OwnedTmuxReadinessDiagnostic {
    param($Fixture, [LibTmux.Testing.SocketCreatedSignal] $Signal, [switch] $NoClientProbe)

    $socketExists = [bool] (Test-Path -LiteralPath $Fixture.SocketPath)
    $daemonExited = $Fixture.ServerProcess.HasExited
    $daemonExitCode = if ($daemonExited) { [string] $Fixture.ServerProcess.ExitCode } else { 'pending' }
    $daemonStderr = if ($Fixture.ServerError.IsCompletedSuccessfully) {
        ConvertTo-OwnedTmuxDiagnosticText $Fixture.ServerError.Result
    } else { 'pending' }
    $runningClients = 0
    foreach ($client in $Fixture.ClientProcesses) {
        if (-not $client.HasExited) { $runningClients++ }
    }

    $clientProbe = if ($NoClientProbe) {
        'skipped (failure capture)'
    } elseif (-not $socketExists) {
        'skipped (socket absent)'
    } elseif ($daemonExited) {
        'skipped (daemon exited)'
    } else {
        try {
            # -N prevents this read-only probe from starting a replacement server.
            $result = Invoke-OwnedTmux $Fixture -Arguments @('-N', 'list-sessions') -AllowFailure `
                -CancellationToken ([System.Threading.CancellationToken]::None) `
                -WaitTimeout ([TimeSpan]::FromMilliseconds(250)) -KillWaitMilliseconds 100 -KillProcessOnly
            $stderr = ConvertTo-OwnedTmuxDiagnosticText $result.StdErr
            "exitCode=$($result.ExitCode), stderr=$stderr"
        } catch {
            $clientError = ConvertTo-OwnedTmuxDiagnosticText $_.Exception.Message
            "error=$($_.Exception.GetType().Name): $clientError"
        }
    }

    $watcher = if ($Signal) {
        "watcherCreated=$($Signal.CreatedEvents); watcherErrors=$($Signal.ErrorEvents); "
    } else { '' }
    "socketExists=$socketExists; daemonExited=$daemonExited; daemonExitCode=$daemonExitCode; " +
        "daemonStderr=$daemonStderr; ownedClients=$($Fixture.ClientProcesses.Count); " +
        "runningClients=$runningClients; ${watcher}clientProbe=$clientProbe"
}

function Test-OwnedTmuxSocketReady {
    param($Fixture, [System.Threading.CancellationToken] $CancellationToken)

    if ($Fixture.ServerProcess.HasExited -or -not (Test-Path -LiteralPath $Fixture.SocketPath)) {
        return $false
    }
    try {
        # -N prevents a probe of this socket from starting another server.
        $result = Invoke-OwnedTmux $Fixture -Arguments @('-N', 'display-message', '-p', '#{pid}') `
            -AllowFailure -CancellationToken $CancellationToken -WaitTimeout ([TimeSpan]::FromMilliseconds(250)) `
            -KillWaitMilliseconds 100 -KillProcessOnly
    } catch [TimeoutException] {
        return $false
    }
    if ($result.ExitCode -ne 0) { return $false }
    $daemonPid = 0
    if (-not [int]::TryParse($result.StdOut.Trim(), [ref] $daemonPid) -or
        $daemonPid -ne $Fixture.ServerPid) {
        throw 'The socket did not identify the owned foreground tmux process.'
    }
    return $true
}

# A missed notification still allows an identity check on the explicitly owned socket.
function Wait-OwnedTmuxSocketReady {
    param(
        $Fixture,
        [System.Threading.Tasks.Task] $Signal,
        [System.Threading.CancellationToken] $CancellationToken = [System.Threading.CancellationToken]::None,
        [TimeSpan] $HangGuard = [TimeSpan]::FromSeconds(1)
    )

    $deadline = [System.Threading.CancellationTokenSource]::CreateLinkedTokenSource($CancellationToken)
    try {
        $deadline.CancelAfter($HangGuard)
        $ready = [System.Threading.Tasks.Task]::WhenAny([System.Threading.Tasks.Task[]] @(
            $Signal, $Fixture.ServerProcess.WaitForExitAsync($deadline.Token)))
        $probeInterval = [TimeSpan]::FromMilliseconds(100)
        while ($true) {
            $deadline.Token.ThrowIfCancellationRequested()
            try { $null = $ready.WaitAsync($probeInterval, $deadline.Token).GetAwaiter().GetResult() }
            catch [TimeoutException] {}
            if ($Fixture.ServerProcess.HasExited) { return }
            if ($Signal.IsCompleted) { $null = $Signal.GetAwaiter().GetResult() }
            elseif (-not (Test-Path -LiteralPath $Fixture.SocketPath)) { continue }

            if (-not [LibTmux.Testing.SocketCreatedSignal]::WaitListening(
                    $Fixture.SocketPath, $Fixture.ServerProcess, $deadline.Token)) { return }
            if (Test-OwnedTmuxSocketReady $Fixture $deadline.Token) { return }
            $null = [Threading.Tasks.Task]::Delay($probeInterval, $deadline.Token).GetAwaiter().GetResult()
        }
    } catch [OperationCanceledException] {
        if ($CancellationToken.IsCancellationRequested -or -not $deadline.IsCancellationRequested) { throw }
    } finally {
        $deadline.Dispose()
    }
    throw [System.TimeoutException]::new('The owned tmux socket did not become ready.')
}

function New-OwnedTmuxFixture {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Creates only explicitly owned test resources; confirmation would prevent deterministic setup.')]
    [CmdletBinding()]
    param(
        [System.Threading.CancellationToken] $CancellationToken = [System.Threading.CancellationToken]::None,
        [string] $TmuxPath = (Get-Command tmux -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source,
        [System.Threading.Tasks.Task] $SocketReadyTask,
        [TimeSpan] $SocketReadyTimeout = [TimeSpan]::FromSeconds(1)
    )

    Assert-TestSandbox
    if ($CancellationToken.IsCancellationRequested) {
        throw [System.OperationCanceledException]::new($CancellationToken)
    }
    $root = if ($env:LIBTMUX_POWERSHELL_TEST_ROOT) { $env:LIBTMUX_POWERSHELL_TEST_ROOT } else { '/tmp' }
    $directory = Join-Path $root ('libtmux-powershell-' + [Guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $directory -ErrorAction Stop
    $fixture = [pscustomobject]@{
        TmuxPath = $TmuxPath
        DirectoryPath = $directory
        SocketPath = Join-Path $directory 'socket'
        ServerProcess = [System.Diagnostics.Process]::new()
        ServerPid = 0
        ServerStarted = $false
        ServerOutput = $null
        ServerError = $null
        ClientProcesses = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
        PaneProcesses = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
        PaneProcessIds = [System.Collections.Generic.HashSet[int]]::new()
        OwnedProcessIds = [System.Collections.Generic.HashSet[int]]::new()
        CancellationToken = $CancellationToken
        Closed = $false
    }
    $signal = $null
    $setupStage = 'directory permissions'
    try {
        [System.IO.File]::SetUnixFileMode($directory, [System.IO.UnixFileMode]::UserRead -bor
            [System.IO.UnixFileMode]::UserWrite -bor [System.IO.UnixFileMode]::UserExecute)
        $setupStage = 'socket watcher registration'
        $signal = [LibTmux.Testing.SocketCreatedSignal]::new($directory)
        $fixture.ServerProcess.StartInfo = New-OwnedTmuxStartInfo $fixture @('-D')
        $setupStage = 'foreground daemon startup'
        $fixture.ServerStarted = $fixture.ServerProcess.Start()
        $fixture.ServerPid = $fixture.ServerProcess.Id
        $null = $fixture.OwnedProcessIds.Add($fixture.ServerPid)
        $fixture.ServerOutput = $fixture.ServerProcess.StandardOutput.ReadToEndAsync()
        $fixture.ServerError = $fixture.ServerProcess.StandardError.ReadToEndAsync()
        $socketSignal = if ($SocketReadyTask) { $SocketReadyTask } else { $signal.Ready }
        $setupStage = 'socket readiness'
        Wait-OwnedTmuxSocketReady $fixture $socketSignal $CancellationToken $SocketReadyTimeout
        if ($fixture.ServerProcess.HasExited) {
            throw "Owned tmux server exited before socket readiness ($($fixture.ServerProcess.ExitCode))."
        }
        if ($CancellationToken.IsCancellationRequested) {
            throw [System.OperationCanceledException]::new($CancellationToken)
        }
        $setupStage = 'detached fixture session creation'
        $null = Invoke-OwnedTmux $fixture -Arguments @('new-session', '-d', '-s', 'fixture', '-x', '80', '-y', '24', 'exec /bin/sh')
        $setupStage = 'stable fixture window setup'
        $null = Invoke-OwnedTmux $fixture -Arguments @('set-window-option', '-t', 'fixture:0', 'automatic-rename', 'off')
        $setupStage = 'fixture process identity read'
        $identity = Invoke-OwnedTmux $fixture -Arguments @('display-message', '-p', '#{pid} #{pane_pid}')
        $ids = $identity.StdOut.Trim().Split(' ')
        if ([int] $ids[0] -ne $fixture.ServerPid) {
            throw 'The socket did not identify the owned foreground tmux process.'
        }
        $fixture.PaneProcesses.Add([System.Diagnostics.Process]::GetProcessById([int] $ids[1]))
        $null = $fixture.PaneProcessIds.Add([int] $ids[1])
        $null = $fixture.OwnedProcessIds.Add([int] $ids[1])
        $fixture
    } catch {
        $failure = $_.Exception
        if ($failure -is [System.Management.Automation.MethodInvocationException] -and $failure.InnerException) {
            $failure = $failure.InnerException
        }
        if ($failure -is [System.TimeoutException]) {
            $diagnosticFailure = $null
            $message = "Owned tmux fixture timed out during $setupStage."
            if ($setupStage -eq 'socket readiness') {
                try {
                    $diagnostics = Get-OwnedTmuxReadinessDiagnostic $fixture $signal
                } catch {
                    $diagnosticFailure = $_.Exception
                    $diagnostics = "diagnostics unavailable ($($diagnosticFailure.GetType().Name))"
                }
                $message += " $diagnostics"
            }
            $failure = [System.TimeoutException]::new($message, $failure)
            if ($diagnosticFailure) { $failure.Data['OwnedTmuxDiagnosticFailure'] = $diagnosticFailure }
        }
        $failure.Data['OwnedTmuxFixture'] = $fixture
        try {
            Remove-OwnedTmuxFixture $fixture
        } catch {
            $failure.Data['OwnedTmuxCleanupFailure'] = $_.Exception
        }
        throw $failure
    } finally {
        if ($signal) { $signal.Dispose() }
    }
}

function Register-OwnedTmuxPane {
    [CmdletBinding()]
    param([Parameter(Mandatory, Position = 0)] $Fixture)

    if ($Fixture.Closed -or -not $Fixture.ServerStarted -or
        $Fixture.ServerProcess.HasExited -or $Fixture.ServerProcess.Id -ne $Fixture.ServerPid) {
        throw 'The owned tmux daemon is no longer running.'
    }
    $identity = Invoke-OwnedTmux $Fixture -Arguments @('display-message', '-p', '#{pid}') `
        -CancellationToken ([System.Threading.CancellationToken]::None)
    if ([int] $identity.StdOut.Trim() -ne $Fixture.ServerPid) {
        throw 'The socket no longer identifies the owned tmux daemon.'
    }
    $panes = Invoke-OwnedTmux $Fixture -Arguments @('list-panes', '-a', '-F', '#{pane_pid}') `
        -AllowFailure -CancellationToken ([System.Threading.CancellationToken]::None)
    if ($panes.ExitCode -ne 0) {
        if ($panes.ExitCode -eq 1 -and $panes.StdOut.Trim().Length -eq 0 -and
            $panes.StdErr.Trim() -ceq 'no current target') {
            $sessions = Invoke-OwnedTmux $Fixture -Arguments @('-N', 'list-sessions', '-F', '#{session_id}') `
                -AllowFailure -CancellationToken ([System.Threading.CancellationToken]::None)
            if ($sessions.ExitCode -eq 0 -and $sessions.StdOut.Trim().Length -eq 0 -and
                $sessions.StdErr.Trim().Length -eq 0) {
                return
            }
        }
        throw "tmux list-panes failed ($($panes.ExitCode)): $($panes.StdErr.Trim())"
    }
    foreach ($line in $panes.StdOut.Split("`n", [System.StringSplitOptions]::RemoveEmptyEntries)) {
        $panePid = [int] $line.Trim()
        if (-not $Fixture.PaneProcessIds.Add($panePid)) { continue }
        $null = $Fixture.OwnedProcessIds.Add($panePid)
        try {
            $Fixture.PaneProcesses.Add([System.Diagnostics.Process]::GetProcessById($panePid))
        } catch [System.ArgumentException] {
            # A pane that exited between listing and registration needs no wait.
            continue
        }
    }
}

function Remove-OwnedTmuxFixture {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Teardown must run unconditionally for resources created by this fixture.')]
    [CmdletBinding()]
    param([Parameter(Mandatory, Position = 0)] $Fixture)

    if ($Fixture.Closed) { return }
    try {
        if ($Fixture.ServerStarted -and -not $Fixture.ServerProcess.HasExited) {
            try {
                Register-OwnedTmuxPane $Fixture
            } catch {
                $registrationFailure = $_
                try {
                    if (-not $Fixture.ServerProcess.HasExited) {
                        $Fixture.ServerProcess.Kill($true)
                        if (-not $Fixture.ServerProcess.WaitForExit(1000)) {
                            throw 'Owned tmux daemon did not exit after forced cleanup.'
                        }
                    }
                } catch {
                    $registrationFailure.Exception.Data['OwnedTmuxCleanupFailure'] = $_.Exception
                }
                $PSCmdlet.ThrowTerminatingError($registrationFailure)
            }
            $killResult = $null
            try {
                $killResult = Invoke-OwnedTmux $Fixture -Arguments @('kill-server') -AllowFailure `
                    -CancellationToken ([System.Threading.CancellationToken]::None)
            } finally {
                if (-not $Fixture.ServerProcess.WaitForExit(1000)) {
                    $clientExit = if ($killResult) { $killResult.ExitCode } else { 'not sent' }
                    $socketExists = Test-Path -LiteralPath $Fixture.SocketPath
                    $state = ([string] (& /bin/ps -o stat= -p $Fixture.ServerPid 2>$null)).Trim()
                    $Fixture.ServerProcess.Kill($true)
                    $forcedExit = $Fixture.ServerProcess.WaitForExit(1000)
                    throw "Owned tmux daemon did not exit after kill-server (client exit: $clientExit; process state: $state; socket exists: $socketExists; forced exit: $forcedExit)."
                }
            }
        }
        foreach ($pane in $Fixture.PaneProcesses) {
            if (-not $pane.WaitForExit(1000)) { throw 'Owned tmux pane process did not exit.' }
        }
        foreach ($client in $Fixture.ClientProcesses) {
            if (-not $client.HasExited) { throw 'Owned tmux client remains alive after teardown.' }
        }
    } finally {
        # Preserve the directory and process handles while cleanup can still be retried.
        $children = $Fixture.ClientProcesses.ToArray() + $Fixture.PaneProcesses.ToArray()
        $daemonExited = !$Fixture.ServerStarted -or $Fixture.ServerProcess.HasExited
        if ($daemonExited -and !$children.Where({ !$_.HasExited }, 'First')) {
            if (Test-Path -LiteralPath $Fixture.DirectoryPath) {
                Remove-Item -LiteralPath $Fixture.DirectoryPath -Recurse -Force -ErrorAction Stop
            }
            $Fixture.Closed = $true
            $Fixture.ServerProcess.Dispose()
            foreach ($process in $children) { $process.Dispose() }
        }
    }
}

function Invoke-WithOwnedTmux {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)] [scriptblock] $Body,
        [scriptblock] $Setup,
        [System.Threading.CancellationToken] $CancellationToken = [System.Threading.CancellationToken]::None
    )

    $fixture = New-OwnedTmuxFixture -CancellationToken $CancellationToken
    $failure = $null
    try {
        if ($Setup) { & $Setup $fixture }
        & $Body $fixture
    } catch {
        $failure = $_.Exception
        try {
            $failure.Data['OwnedTmuxDiagnostic'] = Get-OwnedTmuxReadinessDiagnostic $fixture -NoClientProbe
            [Console]::Error.WriteLine("Owned tmux fixture failure: $($failure.Data['OwnedTmuxDiagnostic'])")
        } catch {
            $failure.Data['OwnedTmuxDiagnosticFailure'] = $_.Exception
        }
        throw
    } finally {
        try {
            Remove-OwnedTmuxFixture $fixture
        } catch {
            $cleanup = $_.Exception
            $cleanup.Data['OwnedTmuxFixture'] = $fixture
            if (-not $failure) { throw }
            if (-not $failure.Data.Contains('OwnedTmuxFixture')) {
                $failure.Data['OwnedTmuxFixture'] = $fixture
            }
            $prior = $failure.Data['OwnedTmuxCleanupFailure']
            $failure.Data['OwnedTmuxCleanupFailure'] = if ($prior) {
                [AggregateException]::new([Exception[]] @($prior, $cleanup))
            } else { $cleanup }
        }
    }
}
