param([switch] $Child)

# Integration: real tmux lifecycles and a fresh PowerShell host exercise isolation.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

if (-not $Child) {
    $start = [System.Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
    foreach ($argument in @('-NoProfile', '-File', $PSCommandPath, '-Child')) {
        $start.ArgumentList.Add($argument)
    }
    # The child starts with every variable the sandbox removes and none of the sandbox's own.
    $start.Environment['TMUX'] = '/borrowed/server,123,0'
    $start.Environment['TMUX_PANE'] = '%999'
    $start.Environment['LIBTMUX_SOCKET'] = 'borrowed'
    $start.Environment['LIBTMUX_SOCKET_PATH'] = '/borrowed/socket'
    $start.Environment['LIBTMUX_SOCKET_NAME'] = 'borrowed'
    $start.Environment['LIBTMUX_SOCKET_OTHER'] = 'borrowed'
    foreach ($name in @('TMUX_TMPDIR', 'LIBTMUX_TEST_SANDBOX', 'LIBTMUX_TEST_SANDBOX_OWNER')) {
        $null = $start.Environment.Remove($name)
    }
    $process = [System.Diagnostics.Process]::Start($start)
    try {
        if (-not $process.WaitForExit(30000)) {
            throw 'The owned tmux fixture self-check exceeded its deadline.'
        }
        exit $process.ExitCode
    } finally {
        if (-not $process.HasExited) {
            $process.Kill($true)
            $null = $process.WaitForExit(1000)
        }
        $process.Dispose()
    }
}

. "$PSScriptRoot/support/OwnedTmux.ps1"

function Assert-True([bool] $Condition, [string] $Message) {
    if (-not $Condition) { throw $Message }
}

function Assert-CleanedUp($Fixture) {
    Assert-True (-not (Test-Path -LiteralPath $Fixture.DirectoryPath)) 'Owned directory remains.'
    foreach ($processId in $Fixture.OwnedProcessIds) {
        $remaining = Get-Process -Id $processId -ErrorAction SilentlyContinue
        try {
            Assert-True ($null -eq $remaining) "Owned process $processId remains alive."
        } finally {
            if ($remaining) { $remaining.Dispose() }
        }
    }
}

foreach ($name in @('TMUX', 'TMUX_PANE', 'LIBTMUX_SOCKET', 'LIBTMUX_SOCKET_PATH', 'LIBTMUX_SOCKET_NAME', 'LIBTMUX_SOCKET_OTHER')) {
    Assert-True ($null -eq [Environment]::GetEnvironmentVariable($name)) "The sandbox left $name set."
}
Assert-True (@(Get-TestSandboxViolation).Count -eq 0) 'The sandbox does not hold in the self-check process.'

$fixture = New-OwnedTmuxFixture
try {
    Assert-True (Test-Path -LiteralPath $fixture.SocketPath) 'Fixture did not start an owned tmux server.'
    $sessions = Invoke-OwnedTmux $fixture -Arguments @('list-sessions', '-F', '#{session_name}')
    Assert-True ($sessions.StdOut.Trim() -eq 'fixture') 'Fixture session was not created.'
    $automaticRename = Invoke-OwnedTmux $fixture -Arguments @('show-window-options', '-v', '-t', 'fixture:0', 'automatic-rename')
    Assert-True ($automaticRename.StdOut.Trim() -ceq 'off') 'Owned fixture permits an asynchronous anchor window rename.'
    Assert-True ($fixture.ServerPid -eq $fixture.ServerProcess.Id) 'Fixture did not retain the actual daemon process.'
    $createdPane = Invoke-OwnedTmux $fixture -Arguments @('split-window', '-d', '-P', '-F', '#{pane_pid}', 'exec /bin/sh')
    $createdPanePid = [int] $createdPane.StdOut.Trim()
    foreach ($name in @('TMUX', 'TMUX_PANE')) {
        $environment = Invoke-OwnedTmux $fixture -Arguments @('show-environment', '-g', $name) -AllowFailure
        Assert-True ($environment.ExitCode -ne 0) "Owned server inherited $name."
    }
    Assert-True ($null -eq $env:TMUX -and $null -eq $env:TMUX_PANE) 'Fixture set TMUX in its parent.'
} finally {
    Remove-OwnedTmuxFixture $fixture
}
Assert-CleanedUp $fixture
Assert-True ($fixture.OwnedProcessIds.Contains($createdPanePid)) 'Teardown did not track the later-created pane process.'
Remove-OwnedTmuxFixture $fixture

# A process that holds a borrowed TMUX gets no fixture, and a start info built in
# one still carries none of it.
$env:TMUX = '/borrowed/server,123,0'
$env:TMUX_PANE = '%999'
try {
    $holder = [pscustomobject]@{ TmuxPath = '/missing-libtmux-powershell'; DirectoryPath = '/'; SocketPath = '/missing' }
    $startInfo = New-OwnedTmuxStartInfo $holder @('list-sessions')
    Assert-True (-not $startInfo.Environment.ContainsKey('TMUX') -and -not $startInfo.Environment.ContainsKey('TMUX_PANE')) `
        'Fixture start info carried a borrowed TMUX.'
    $refusal = $null
    try { New-OwnedTmuxFixture -TmuxPath '/missing-libtmux-powershell' | Out-Null } catch { $refusal = $_.Exception }
    Assert-True ($null -ne $refusal -and $refusal.Message.Contains('TMUX is set; TMUX_PANE is set') -and
        $null -eq $refusal.Data['OwnedTmuxFixture']) 'Fixture started in a process that holds a borrowed TMUX.'
    Assert-True (-not $refusal.Message.Contains('borrowed')) 'The refusal printed a borrowed value.'
} finally {
    $env:TMUX = $null
    $env:TMUX_PANE = $null
}

$emptyFixture = New-OwnedTmuxFixture
try {
    $null = Invoke-OwnedTmux $emptyFixture -Arguments @('set-option', '-g', 'exit-empty', 'off')
    $null = Invoke-OwnedTmux $emptyFixture -Arguments @('kill-session', '-t', 'fixture')
    Assert-True (-not $emptyFixture.ServerProcess.HasExited) 'Empty-server test lost its owned daemon.'
    $sessions = Invoke-OwnedTmux $emptyFixture -Arguments @('-N', 'list-sessions', '-F', '#{session_id}')
    Assert-True ($sessions.StdOut.Trim().Length -eq 0) 'Empty-server test retained a session.'
} finally {
    Remove-OwnedTmuxFixture $emptyFixture
}
Assert-CleanedUp $emptyFixture

foreach ($failBody in $false, $true) {
    $ownedState = @{ Fixture = $null; Client = $null; Tracked = $null }
    $bodyError = [InvalidOperationException]::new('deliberate fixture body failure')
    $failure = $null
    try {
        try {
            Invoke-WithOwnedTmux {
                param($owned)
                $ownedState.Fixture = $owned
                $ownedState.Client = [Diagnostics.Process]::Start('/bin/sleep', '30')
                $ownedState.Tracked = [Diagnostics.Process]::GetProcessById($ownedState.Client.Id)
                $owned.ClientProcesses.Add($ownedState.Tracked)
                $null = $owned.OwnedProcessIds.Add($ownedState.Client.Id)
                if ($failBody) { throw $bodyError }
            }
        } catch { $failure = $_.Exception }
        Assert-True ($null -ne $failure) 'Teardown accepted a live client.'
        $cleanupFailure = if ($failBody) { $failure.Data['OwnedTmuxCleanupFailure'] } else { $failure }
        Assert-True ($cleanupFailure.Message -ceq 'Owned tmux client remains alive after teardown.') 'Teardown lost the live-client failure.'
        if ($failBody) {
            Assert-True ([object]::ReferenceEquals($failure, $bodyError)) 'Teardown replaced the body failure.'
        }
        $retained = $failure.Data['OwnedTmuxFixture']
        Assert-True ([object]::ReferenceEquals($retained, $ownedState.Fixture)) 'Scoped teardown lost the fixture needed for retry.'
        Assert-True (!$retained.Closed -and (Test-Path -LiteralPath $retained.DirectoryPath)) 'Teardown removed the open fixture.'
        Assert-True ($retained.ServerProcess.HasExited -and !$ownedState.Tracked.HasExited) 'Teardown discarded its process handles.'
        $ownedState.Client.Kill()
        Assert-True ($ownedState.Client.WaitForExit(1000)) 'The controlled client did not exit.'
        Remove-OwnedTmuxFixture $retained
        Assert-CleanedUp $retained
    } finally {
        if ($ownedState.Client) {
            if (!$ownedState.Client.HasExited) { $ownedState.Client.Kill() }
            $null = $ownedState.Client.WaitForExit(1000)
            $ownedState.Client.Dispose()
        }
        if ($ownedState.Fixture) { Remove-OwnedTmuxFixture $ownedState.Fixture }
    }
}

foreach ($failBody in $false, $true) {
    $ownedFixtures = [Collections.Generic.List[object]]::new()
    $bodyError = [InvalidOperationException]::new('nested body failure')
    $failure = $null
    try {
        try {
            & {
                Set-Item Function:\Remove-Item -Value {
                    [CmdletBinding()]
                    param([string] $LiteralPath, [switch] $Recurse, [switch] $Force)
                    Write-Error 'injected directory removal failure'
                }
                Invoke-WithOwnedTmux -ErrorAction Continue {
                    param($outer)
                    $ownedFixtures.Add($outer)
                    Invoke-WithOwnedTmux -ErrorAction Continue {
                        param($inner)
                        $ownedFixtures.Add($inner)
                        if ($failBody) { throw $bodyError }
                    }
                }
            }
        } catch { $failure = $_.Exception }
        Assert-True ($null -ne $failure -and $ownedFixtures.Count -eq 2) 'Nested teardown accepted a failed directory removal.'
        Assert-True ([object]::ReferenceEquals($failure.Data['OwnedTmuxFixture'], $ownedFixtures[1])) 'Nested teardown lost its inner fixture.'
        $cleanup = $failure.Data['OwnedTmuxCleanupFailure']
        if ($failBody) {
            Assert-True ([object]::ReferenceEquals($failure, $bodyError)) 'Nested teardown replaced the body error.'
            Assert-True ($cleanup -is [AggregateException]) 'Nested teardown lost one of its cleanup errors.'
            $errors = $cleanup.Flatten().InnerExceptions
        } else {
            $errors = @($failure, $cleanup)
        }
        Assert-True ($errors.Count -eq 2) 'Nested teardown did not retain both cleanup errors.'
        for ($i = 0; $i -lt 2; $i++) {
            $retained = $errors[$i].Data['OwnedTmuxFixture']
            Assert-True ([object]::ReferenceEquals($retained, $ownedFixtures[1 - $i])) 'A cleanup error lost its fixture.'
            Assert-True (!$retained.Closed -and (Test-Path -LiteralPath $retained.DirectoryPath)) 'Teardown closed a fixture whose directory remains.'
            Remove-OwnedTmuxFixture $retained
            Assert-CleanedUp $retained
        }
    } finally {
        foreach ($owned in $ownedFixtures) { Remove-OwnedTmuxFixture $owned }
    }
}

$registrationFixture = New-OwnedTmuxFixture
$script:OriginalInvokeOwnedTmux = (Get-Command Invoke-OwnedTmux).ScriptBlock
$falseEmptyFailure = $null
try {
    Set-Item Function:\Invoke-OwnedTmux -Value {
        [CmdletBinding()]
        param($Fixture, [string[]] $Arguments, [switch] $AllowFailure,
            [Threading.CancellationToken] $CancellationToken)

        if ($Arguments[0] -ceq 'list-panes') {
            [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = 'no current target' }
            return
        }
        & $script:OriginalInvokeOwnedTmux $Fixture -Arguments $Arguments -AllowFailure:$AllowFailure `
            -CancellationToken $CancellationToken
    }
    try { Register-OwnedTmuxPane $registrationFixture }
    catch { $falseEmptyFailure = $_ }
} finally {
    Set-Item Function:\Invoke-OwnedTmux -Value $script:OriginalInvokeOwnedTmux
    Remove-Variable OriginalInvokeOwnedTmux -Scope Script
}
Assert-True ($null -ne $falseEmptyFailure -and
    $falseEmptyFailure.Exception.Message -eq 'tmux list-panes failed (1): no current target') `
    'Pane registration accepted a failed list while the owned session was present.'

$originalRegister = (Get-Command Register-OwnedTmuxPane).ScriptBlock
$registrationFailure = $null
try {
    Set-Item Function:\Register-OwnedTmuxPane -Value { throw 'injected pane registration failure' }
    try {
        Remove-OwnedTmuxFixture $registrationFixture
    } catch {
        $registrationFailure = $_
    }
} finally {
    Set-Item Function:\Register-OwnedTmuxPane -Value $originalRegister
    if (-not $registrationFixture.Closed) { Remove-OwnedTmuxFixture $registrationFixture }
}
Assert-True ($null -ne $registrationFailure) 'Teardown accepted pane registration failure.'
Assert-True ($registrationFailure.Exception.Message -eq 'injected pane registration failure') `
    'Teardown masked the pane registration failure.'
Assert-CleanedUp $registrationFixture

$script:OriginalStartInfo = (Get-Command New-OwnedTmuxStartInfo).ScriptBlock
$script:OriginalRemoveFixture = (Get-Command Remove-OwnedTmuxFixture).ScriptBlock
$setupFailure = $null
try {
    Set-Item Function:\New-OwnedTmuxStartInfo -Value { throw 'injected fixture setup failure' }
    Set-Item Function:\Remove-OwnedTmuxFixture -Value {
        param($Fixture)
        & $script:OriginalRemoveFixture $Fixture
        throw 'injected fixture cleanup failure'
    }
    try { New-OwnedTmuxFixture | Out-Null } catch { $setupFailure = $_ }
} finally {
    Set-Item Function:\New-OwnedTmuxStartInfo -Value $script:OriginalStartInfo
    Set-Item Function:\Remove-OwnedTmuxFixture -Value $script:OriginalRemoveFixture
    Remove-Variable OriginalStartInfo, OriginalRemoveFixture -Scope Script
}
Assert-True ($null -ne $setupFailure) 'Fixture accepted injected setup failure.'
Assert-True ($setupFailure.Exception.Message -eq 'injected fixture setup failure') 'Fixture cleanup masked the setup failure.'
Assert-True ($setupFailure.Exception.Data['OwnedTmuxCleanupFailure'].Message -eq 'injected fixture cleanup failure') 'Fixture did not retain the cleanup failure.'
Assert-CleanedUp $setupFailure.Exception.Data['OwnedTmuxFixture']

$borrowed = New-OwnedTmuxFixture
$originalDiagnostic = (Get-Command Get-OwnedTmuxReadinessDiagnostic).ScriptBlock
$script:OriginalRemoveFixture = (Get-Command Remove-OwnedTmuxFixture).ScriptBlock
try {
    foreach ($secondaryFailure in @($false, $true)) {
        $failure = $null
        $state = @{ Fixture = $null; Cause = [InvalidOperationException]::new('deliberate test failure');
            SocketExists = $null; ClientCount = 0 }
        try {
            if ($secondaryFailure) {
                Set-Item Function:\Get-OwnedTmuxReadinessDiagnostic -Value { throw 'injected body diagnostic failure' }
                Set-Item Function:\Remove-OwnedTmuxFixture -Value {
                    param($Fixture)
                    & $script:OriginalRemoveFixture $Fixture
                    throw 'injected body cleanup failure'
                }
            }
            try {
                Invoke-WithOwnedTmux {
                    param($owned)
                    $state.Fixture = $owned
                    if (-not $secondaryFailure) {
                        $exited = $owned.ServerProcess.WaitForExitAsync()
                        $null = Invoke-OwnedTmux $owned -Arguments @('kill-server')
                        $null = $exited.WaitAsync([TimeSpan]::FromSeconds(1)).GetAwaiter().GetResult()
                        $null = $owned.ServerError.GetAwaiter().GetResult()
                        $text = "daemon failed at $($owned.DirectoryPath)/private-file " + ('x' * 600)
                        $owned.ServerError = [Threading.Tasks.Task]::FromResult($text)
                        $state.SocketExists = [bool] (Test-Path -LiteralPath $owned.SocketPath)
                        $state.ClientCount = $owned.ClientProcesses.Count
                    }
                    throw $state.Cause
                }
            } catch {
                $failure = $_.Exception
            }
        } finally {
            Set-Item Function:\Get-OwnedTmuxReadinessDiagnostic -Value $originalDiagnostic
            Set-Item Function:\Remove-OwnedTmuxFixture -Value $script:OriginalRemoveFixture
        }
        Assert-CleanedUp $state.Fixture
        Assert-True ([object]::ReferenceEquals($failure, $state.Cause)) 'Scoped fixture replaced the original test failure.'
        if ($secondaryFailure) {
            Assert-True ($failure.Data['OwnedTmuxDiagnosticFailure'].Message -eq
                'injected body diagnostic failure') 'Scoped fixture lost the diagnostic failure.'
            Assert-True ($failure.Data['OwnedTmuxCleanupFailure'].Message -eq
                'injected body cleanup failure') 'Scoped fixture lost the cleanup failure.'
        } else {
            $diagnostic = $failure.Data['OwnedTmuxDiagnostic']
            Assert-True ($diagnostic -is [string]) 'Scoped fixture discarded daemon diagnostics before disposal.'
            Assert-True ($diagnostic -match 'daemonExited=True; daemonExitCode=0') 'Body failure omitted the completed daemon exit.'
            Assert-True ($diagnostic -match 'daemonStderr=daemon failed at <path>') 'Body failure lost or exposed the completed daemon stderr.'
            Assert-True ($diagnostic -notmatch [regex]::Escape($state.Fixture.DirectoryPath) -and
                $diagnostic.Length -le 512) 'Body diagnostics exposed a local path or exceeded their bound.'
            Assert-True ($diagnostic.Contains("socketExists=$($state.SocketExists)") -and
                $diagnostic.Contains("ownedClients=$($state.ClientCount); runningClients=0") -and
                $diagnostic -match 'clientProbe=skipped \(failure capture\)') 'Body failure omitted socket/client facts or ran a new probe.'
        }
    }
    $result = Invoke-OwnedTmux $borrowed -Arguments @('has-session', '-t', 'fixture')
    Assert-True ($result.ExitCode -eq 0) 'Cleanup affected a borrowed server.'
} finally {
    Set-Item Function:\Get-OwnedTmuxReadinessDiagnostic -Value $originalDiagnostic
    Set-Item Function:\Remove-OwnedTmuxFixture -Value $script:OriginalRemoveFixture
    Remove-Variable OriginalRemoveFixture -Scope Script
    Remove-OwnedTmuxFixture $borrowed
}
Assert-CleanedUp $borrowed

$setupState = @{ Fixture = $null }
$failed = $false
try {
    Invoke-WithOwnedTmux -Setup {
        param($owned)
        $setupState.Fixture = $owned
        Invoke-OwnedTmux $owned -Arguments @('not-a-tmux-command') | Out-Null
    } -Body { throw 'Body ran after setup failed.' }
} catch {
    $failed = $_.Exception.Message -match 'not-a-tmux-command'
}
Assert-True $failed 'Scoped fixture did not report setup failure.'
Assert-CleanedUp $setupState.Fixture

$falseCommand = (Get-Command false -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
foreach ($badExecutable in @($falseCommand, '/nonexistent-libtmux-powershell')) {
    $bootstrapState = $null
    try {
        New-OwnedTmuxFixture -TmuxPath $badExecutable | Out-Null
        throw 'Fixture accepted a server that failed to start.'
    } catch {
        $bootstrapState = $_.Exception.Data['OwnedTmuxFixture']
    }
    Assert-True ($null -ne $bootstrapState) 'Failed server startup did not provide cleanup evidence.'
    Assert-CleanedUp $bootstrapState
}

# Integration: the socket watch must report a Unix socket created by bind(),
# which an FSEvents directory watch never does on macOS.
$watchDirectory = Join-Path '/tmp' ('libtmux-powershell-' + [Guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $watchDirectory
$watch = [LibTmux.Testing.SocketCreatedSignal]::new($watchDirectory)
$boundSocket = Join-Path $watchDirectory 'socket'
$bound = [Net.Sockets.Socket]::new([Net.Sockets.AddressFamily]::Unix,
    [Net.Sockets.SocketType]::Stream, [Net.Sockets.ProtocolType]::Unspecified)
try {
    $bound.Bind([Net.Sockets.UnixDomainSocketEndPoint]::new($boundSocket))
    Assert-True ($watch.Ready.Wait(1000) -and $watch.CreatedEvents -eq 1) 'The socket watch did not report a bound Unix socket.'
    $deadline = [System.Threading.CancellationTokenSource]::new(50)
    $alive = [System.Diagnostics.Process]::GetCurrentProcess()
    try {
        $cancelled = $false
        try { $null = [LibTmux.Testing.SocketCreatedSignal]::WaitListening($boundSocket, $alive, $deadline.Token) }
        catch [OperationCanceledException] { $cancelled = $true }
        Assert-True $cancelled 'A bound socket that never listens must honor the readiness deadline.'
    } finally {
        $alive.Dispose()
        $deadline.Dispose()
    }
} finally {
    $bound.Dispose()
    $watch.Dispose()
    Remove-Item -LiteralPath $watchDirectory -Recurse -Force
}

# A real owned socket must become usable even if its watcher misses creation.
$missedSignal = [System.Threading.Tasks.TaskCompletionSource[bool]]::new()
$missedFixture = New-OwnedTmuxFixture -SocketReadyTask $missedSignal.Task
try {
    $identity = Invoke-OwnedTmux $missedFixture -Arguments @('-N', 'display-message', '-p', '#{pid}')
    Assert-True ([int] $identity.StdOut.Trim() -eq $missedFixture.ServerPid) `
        'A silent socket watcher did not retain the owned daemon identity.'
    $retryTmux = Join-Path $missedFixture.DirectoryPath 'retry-tmux'
    [IO.File]::WriteAllText($retryTmux, @'
#!/bin/sh
if [ ! -f first-readiness-probe ]; then
    : > first-readiness-probe
    exit 1
fi
exec tmux "$@"
'@, [Text.UTF8Encoding]::new($false))
    [IO.File]::SetUnixFileMode($retryTmux, [IO.UnixFileMode]::UserRead -bor
        [IO.UnixFileMode]::UserWrite -bor [IO.UnixFileMode]::UserExecute)
    $retryFixture = $missedFixture.PSObject.Copy()
    $retryFixture.TmuxPath = $retryTmux
    $probeRetried = $true
    try { Wait-OwnedTmuxSocketReady $retryFixture ([Threading.Tasks.Task]::CompletedTask) }
    catch [TimeoutException] { $probeRetried = $false }
    Assert-True (Test-Path (Join-Path $missedFixture.DirectoryPath 'first-readiness-probe')) `
        'The first socket identity probe did not run.'
    Assert-True $probeRetried 'A failed first identity probe stopped readiness after socket creation.'

    $wrongOwner = $missedFixture.PSObject.Copy()
    $wrongOwner.ServerPid = $PID
    $wrongOwnerFailure = $null
    try { Wait-OwnedTmuxSocketReady $wrongOwner $missedSignal.Task }
    catch { $wrongOwnerFailure = $_.Exception.Message }
    Assert-True ($wrongOwnerFailure -ceq 'The socket did not identify the owned foreground tmux process.') `
        'A listening socket with a different daemon PID was accepted.'
} finally {
    Remove-OwnedTmuxFixture $missedFixture
}
Assert-CleanedUp $missedFixture

# Integration: a live owned daemon without a socket must retain timeout diagnostics.
$fakeDirectory = Join-Path '/tmp' ('libtmux-powershell-' + [Guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $fakeDirectory
$fakeTmux = Join-Path $fakeDirectory 'fake-tmux'
try {
    [IO.File]::WriteAllText($fakeTmux, @'
#!/bin/sh
for arg in "$@"; do
    if [ "$arg" = '-D' ]; then exec /bin/sleep 30; fi
done
printf 'fake client unavailable\n' >&2
exit 9
'@, [Text.UTF8Encoding]::new($false))
    [IO.File]::SetUnixFileMode($fakeTmux, [IO.UnixFileMode]::UserRead -bor
        [IO.UnixFileMode]::UserWrite -bor [IO.UnixFileMode]::UserExecute)
    $readinessFailure = $null
    try { New-OwnedTmuxFixture -TmuxPath $fakeTmux -SocketReadyTimeout ([TimeSpan]::FromMilliseconds(50)) | Out-Null }
    catch { $readinessFailure = $_.Exception }
    Assert-True ($readinessFailure -is [TimeoutException]) 'Missing socket did not preserve the timeout.'
    Assert-True ($readinessFailure.InnerException -is [TimeoutException]) 'Readiness diagnostics replaced the original timeout.'
    Assert-True ($readinessFailure.Message -match 'socketExists=False') 'Timeout omitted socket state.'
    Assert-True ($readinessFailure.Message -match 'daemonExited=False') 'Timeout omitted daemon state.'
    Assert-True ($readinessFailure.Message -match 'daemonExitCode=pending; daemonStderr=pending') 'Timeout omitted daemon exit and stderr state.'
    Assert-True ($readinessFailure.Message -match 'watcherCreated=0; watcherErrors=0') 'Timeout omitted watcher counts.'
    Assert-True ($readinessFailure.Message -match 'clientProbe=skipped \(socket absent\)') 'Timeout did not explain the skipped client probe.'
    Assert-CleanedUp $readinessFailure.Data['OwnedTmuxFixture']

    $originalDiagnostic = (Get-Command Get-OwnedTmuxReadinessDiagnostic).ScriptBlock
    try {
        Set-Item Function:\Get-OwnedTmuxReadinessDiagnostic -Value { throw 'injected diagnostic failure' }
        $diagnosticFailure = $null
        try { New-OwnedTmuxFixture -TmuxPath $fakeTmux -SocketReadyTimeout ([TimeSpan]::FromMilliseconds(50)) | Out-Null }
        catch { $diagnosticFailure = $_.Exception }
        Assert-True ($diagnosticFailure -is [TimeoutException] -and
            $diagnosticFailure.InnerException -is [TimeoutException]) 'A failed diagnostic replaced the readiness timeout.'
        Assert-True ($diagnosticFailure.Data['OwnedTmuxDiagnosticFailure'].Message -eq
            'injected diagnostic failure') 'The diagnostic failure was lost.'
        Assert-CleanedUp $diagnosticFailure.Data['OwnedTmuxFixture']
    } finally {
        Set-Item Function:\Get-OwnedTmuxReadinessDiagnostic -Value $originalDiagnostic
    }
} finally {
    Remove-Item -LiteralPath $fakeDirectory -Recurse -Force
}

$cancellation = [System.Threading.CancellationTokenSource]::new()
$cancelState = @{ Fixture = $null }
$cancelled = $false
try {
    Invoke-WithOwnedTmux -CancellationToken $cancellation.Token {
        param($owned)
        $cancelState.Fixture = $owned
        Invoke-OwnedTmux $owned -Arguments @('wait-for', 'never-signalled') -OnStarted {
            param($client)
            Assert-True (-not $client.HasExited) 'Cancellation did not reach a running client.'
            $cancellation.Cancel()
        } | Out-Null
    }
} catch {
    $cancelled = $_.Exception -is [System.OperationCanceledException]
} finally {
    $cancellation.Dispose()
}
Assert-True $cancelled 'Scoped fixture did not propagate cancellation.'
Assert-CleanedUp $cancelState.Fixture

'PASS: owned tmux setup, success, failure, cancellation, isolation, and teardown'
