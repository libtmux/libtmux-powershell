param(
    [Parameter(Mandatory)] [string] $ModuleRoot,
    [Parameter(Mandatory)] [string] $Binary,
    [Parameter(Mandatory)] [string] $Socket,
    [Parameter(Mandatory)] [string] $SessionId,
    [Parameter(Mandatory)] [ValidateSet('Detach', 'ReadOnly', 'Cancel', 'Nested', 'WhatIf', 'Redirected')] [string] $Mode,
    [string] $CancelChannel,
    # The owner's tmux, socket and channel: the child signals the channel once it has prepared.
    [string] $ReadyBinary,
    [string] $ReadySocket,
    [string] $ReadyChannel,
    [Parameter(Mandatory)] [string] $ResultPath
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$moduleVersion = (& "$PSScriptRoot/../../eng/ReleaseVersion.ps1").ModuleVersion
# The owner's tmux pane hands this process its own TMUX; the attachment is to the borrowed daemon.
foreach ($name in @('TMUX', 'TMUX_PANE')) { [Environment]::SetEnvironmentVariable($name, $null) }
$module = Join-Path $ModuleRoot "LibTmux/$moduleVersion/LibTmux.psd1"
Import-Module $module
$server = LibTmux\New-TmuxServer -SocketPath $Socket -TmuxBinaryPath $Binary
$session = $server.GetSessionAsync([LibTmux.SessionId]::Parse($SessionId)).GetAwaiter().GetResult()
$report = @{ mode = $Mode; outcome = 'NotStarted'; powershell = $PSVersionTable.PSVersion.ToString() }
$runspace = $null
$pipeline = $null
function Send-AttachmentPrepared {
    if (!$ReadyChannel) { return }
    & $ReadyBinary -S $ReadySocket -f /dev/null wait-for -S $ReadyChannel
    if ($LASTEXITCODE) { throw 'The owner did not accept the readiness signal.' }
}
# The terminal settings stty reports, so the owner can see that attaching restored them.
function Get-TerminalState {
    if ([Console]::IsInputRedirected) { return $null }
    $state = & stty -g
    if ($LASTEXITCODE) { throw 'Cannot read the terminal settings.' }
    "$state"
}
$report.terminalBefore = Get-TerminalState
try {
    if ($Mode -ceq 'Detach') {
        Import-Module (Join-Path $ModuleRoot "LibTmux.Workspace/$moduleVersion/LibTmux.Workspace.psd1")
        $workspace = LibTmux.Workspace\Import-TmuxWorkspace -Yaml @'
session_name: fixture
windows:
  - window_name: workspace-attachment
    focus: true
    options:
      automatic-rename: 'off'
      '@workspace-attachment': installed
    panes:
      - shell_command: stty -echo; printf 'LIBTMUX_ATTACHMENT_%s\n' READY; exec /bin/cat
'@
        $plan = $workspace | LibTmux.Workspace\Get-TmuxWorkspacePlan -Server $server `
            -ExistingSession Append -ServerStartup RequireExisting -ErrorAction Stop
        $applied = $plan | LibTmux.Workspace\Invoke-TmuxWorkspace -Confirm:$false -ErrorAction Stop
        if ($applied -isnot [LibTmux.Workspace.WorkspaceResult] -or
            $applied.Session.Id.ToString() -cne $SessionId -or $applied.Windows.Count -ne 1 -or
            $applied.Windows[0].Panes.Count -ne 1) {
            throw 'Workspace application did not return the appended native session, window and pane.'
        }
        $session = $applied.Session
        $report.workspaceApplied = $true
        $report.appliedSessionId = $session.Id.ToString()
        $report.workspaceWindowId = $applied.Windows[0].Id.ToString()
        $report.workspacePaneId = $applied.Windows[0].Panes[0].Id.ToString()
    }
    if ($Mode -ceq 'Cancel') {
        # This test host can stop the second pipeline after the observed attach event.
        $initial = [Management.Automation.Runspaces.InitialSessionState]::CreateDefault2()
        $initial.ImportPSModule(@($module))
        $runspace = [RunspaceFactory]::CreateRunspace($Host, $initial)
        $runspace.Open()
        $pipeline = [PowerShell]::Create()
        $pipeline.Runspace = $runspace
        $null = $pipeline.AddCommand('LibTmux\Enter-TmuxSession').AddParameter('Session', $session)
        Send-AttachmentPrepared
        $invocation = $pipeline.BeginInvoke()
        $wait = $server.OpenWaitChannel($CancelChannel)
        try {
            if (!$wait.WaitAsync([TimeSpan]::FromSeconds(5)).GetAwaiter().GetResult()) {
                throw 'Parent did not signal cancellation after attachment.'
            }
        } finally {
            $wait.DisposeAsync().AsTask().GetAwaiter().GetResult()
        }
        $stop = $pipeline.BeginStop($null, $null)
        if (!$stop.AsyncWaitHandle.WaitOne(1000)) { throw 'Pipeline stop exceeded one second.' }
        $pipeline.EndStop($stop)
        try {
            $null = $pipeline.EndInvoke($invocation)
            throw 'Stopped attachment returned successfully.'
        } catch {
            if ($_.Exception.InnerException -isnot [Management.Automation.PipelineStoppedException]) { throw }
        }
        if ($pipeline.Streams.Error.Count -ne 0) { throw 'Pipeline stop became a cmdlet error.' }
        $report.outcome = 'Stopped'
    } elseif ($Mode -in @('Nested', 'Redirected')) {
        if ($Mode -ceq 'Nested') {
            if ([Console]::IsInputRedirected) { throw 'Nested rejection requires real terminal stdin.' }
            $env:TMUX = 'owned-test-marker'
            $message = '*inside another tmux*'
        } else {
            if (![Console]::IsInputRedirected) { throw 'Redirected rejection requires redirected stdin.' }
            $message = '*requires terminal stdin*'
        }
        $errors = @()
        $result = @($session | LibTmux\Enter-TmuxSession -ErrorAction Continue -ErrorVariable errors 2>$null)
        if ($result.Count -ne 0 -or $errors.Count -ne 1 -or
            $errors[0].Exception -isnot [InvalidOperationException] -or
            $errors[0].FullyQualifiedErrorId -notlike 'Tmux.SessionAttachFailed,*' -or
            ![object]::ReferenceEquals($errors[0].TargetObject, $session) -or
            $errors[0].Exception.Message -notlike $message) { throw "$Mode attachment was not rejected with its native error and target." }
        $report.outcome = $Mode + 'Rejected'
    } elseif ($Mode -ceq 'WhatIf') {
        if (@($session | LibTmux\Enter-TmuxSession -WhatIf).Count -ne 0) { throw 'WhatIf emitted a result.' }
        $report.outcome = 'Previewed'
    } else {
        if ($Mode -ceq 'ReadOnly') {
            . "$PSScriptRoot/HelpExampleAssertions.ps1"
            $id = 'LibTmux\Enter-TmuxSession#2'
            $help = Get-Help 'LibTmux\Enter-TmuxSession' -Full
            if ($help.PSTypeNames -notcontains 'MamlCommandHelpInfo') { throw 'Attachment example has no installed native help.' }
            $code = Get-HelpExampleCode @($help.examples.example)[1] 'Enter-TmuxSession'
            $assertion = (Get-HelpExampleAssertion)[$id]
            $script = [scriptblock]::Create($code)
            Send-AttachmentPrepared
            $result = @(& $script)
            & $assertion.Assert $result @{ Session = $session }
            $report.example = $id
            $report.codeSha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($code)))
        } else {
            Send-AttachmentPrepared
            $result = @($session | LibTmux\Enter-TmuxSession)
        }
        if ($result.Count -ne 1 -or $result[0] -isnot [LibTmux.Session] -or
            $result[0].Id -ne $session.Id -or [object]::ReferenceEquals($session, $result[0])) {
            throw 'Successful detach did not return one refreshed native Session.'
        }
        $report.outcome = 'Returned'
        $report.returnedId = $result[0].Id.ToString()
    }
} catch {
    $report.outcome = 'Failed'
    $report.error = $_.ToString()
    throw
} finally {
    try {
        $report.terminalAfter = Get-TerminalState
        if ($pipeline) { $pipeline.Dispose() }
    } finally {
        try { if ($runspace) { $runspace.Dispose() } } finally {
            $report | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $ResultPath -Encoding utf8NoBOM
        }
    }
}
