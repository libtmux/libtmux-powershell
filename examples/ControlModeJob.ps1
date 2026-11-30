[CmdletBinding()]
param(
    [ValidateNotNullOrEmpty()]
    [string] $Command = 'uname -sm',
    [ValidateRange(0.0000001, 86400)]
    [double] $Timeout = 10,
    [ValidateNotNullOrEmpty()]
    [string] $TmuxBinaryPath = 'tmux'
)

$ErrorActionPreference = 'Stop'
if (!(Get-Module LibTmux)) { Import-Module LibTmux }

function Invoke-JobControlCommand([string] $Name, [string[]] $Arguments) {
    $request = New-TmuxCommand -Name $Name -Arguments $Arguments
    $control | Invoke-TmuxControlCommand -Command $request
}

$directory = [IO.Directory]::CreateTempSubdirectory('libtmux-powershell-job-')
$socket = Join-Path $directory.FullName 'socket'
try {
    $options = @{ SocketPath = $socket; ConfigurationFile = '/dev/null' }
    $server = New-TmuxServer @options -TmuxBinaryPath $TmuxBinaryPath
    $session = $server | New-TmuxSession -Name jobs -Command 'exec /bin/cat'
    $control = $server | Connect-TmuxControl -Target $session.Id.ToString()
    try {
        # Create an empty pane so its exit hook is in place before the job runs.
        $pane = Invoke-JobControlCommand split-window @(
            '-dEP', '-F', '#{pane_id}'
        )
        Invoke-JobControlCommand set-option @(
            '-p', '-t', $pane, 'remain-on-exit', 'on'
        )
        Invoke-JobControlCommand set-option @(
            '-p', '-t', $pane, 'remain-on-exit-format', ''
        )
        Invoke-JobControlCommand set-hook @(
            '-p', '-t', $pane, 'pane-died', 'wait-for -S job-finished'
        )

        # tmux expands -c as a format. A session option holds the literal path.
        Invoke-JobControlCommand set-option @(
            '-t', $session.Id.ToString(), '@job-directory', $PWD.ProviderPath
        )
        Invoke-JobControlCommand respawn-pane @(
            '-t', $pane, '-c', '#{@job-directory}',
            '/bin/sh', '-c', $Command
        )
        $null = $server |
            Wait-TmuxChannel -Channel job-finished -Timeout $Timeout

        $statusFormat = '#{?pane_dead_signal,signal,exit} ' +
            '#{pane_dead_signal}#{pane_dead_status}'
        $status = Invoke-JobControlCommand display-message @(
            '-p', '-t', $pane, $statusFormat
        )
        $lines = Invoke-JobControlCommand capture-pane @(
            '-p', '-J', '-S', '-', '-t', $pane
        )
        [pscustomobject]@{
            PaneId = $pane
            Status = $status
            Output = ($lines -join "`n").TrimEnd("`n")
        }
    } finally {
        $control | Disconnect-TmuxControl -Confirm:$false
    }
} finally {
    if (Test-Path -LiteralPath $socket) {
        $server | Stop-TmuxServer -Confirm:$false
    }
    $directory.Delete($true)
}
