@{
    RootModule = 'LibTmux.psm1'
    ModuleVersion = '0.1.1'
    GUID = '769d8b5e-807e-43c7-9c89-d6c9c6e32fbf'
    Author = 'libtmux contributors'
    Description = 'Native PowerShell automation over the LibTmux .NET core.'
    PowerShellVersion = '7.4'
    CompatiblePSEditions = @('Core')
    FormatsToProcess = @('LibTmux.Format.ps1xml')
    FunctionsToExport = @()
    CmdletsToExport = @(
        'New-TmuxServer', 'Connect-TmuxServer', 'Get-TmuxServer', 'Get-TmuxSnapshot',
        'Get-TmuxSession', 'Get-TmuxWindow', 'Get-TmuxPane',
        'Enter-TmuxSession',
        'New-TmuxQuery', 'ConvertTo-TmuxQueryJson', 'Get-TmuxQueryField',
        'Get-TmuxQueryPlan', 'Invoke-TmuxQuery',
        'Select-TmuxSession', 'Select-TmuxWindow', 'Select-TmuxPane',
        'Get-TmuxPaneContent', 'Invoke-TmuxCommand', 'Update-TmuxPane',
        'New-TmuxSession', 'New-TmuxWindow', 'Split-TmuxPane',
        'Remove-TmuxSession', 'Remove-TmuxWindow', 'Remove-TmuxPane', 'Stop-TmuxServer',
        'Rename-TmuxSession', 'Rename-TmuxWindow',
        'New-TmuxWindowLink', 'Move-TmuxWindow', 'Remove-TmuxWindowLink',
        'Send-TmuxText', 'Send-TmuxKey', 'Invoke-TmuxPaneCommand', 'Wait-TmuxChannel', 'Wait-TmuxPaneText',
        'Get-TmuxOption', 'Set-TmuxOption', 'Remove-TmuxOption',
        'Get-TmuxHook', 'Set-TmuxHook', 'Invoke-TmuxHook', 'Remove-TmuxHook',
        'Get-TmuxEnvironment', 'Set-TmuxEnvironment', 'Remove-TmuxEnvironment',
        'Set-TmuxLayout', 'Set-TmuxWindowSize', 'Set-TmuxPaneSize',
        'Get-TmuxClient', 'Update-TmuxClient', 'Get-TmuxClientAttachment',
        'New-TmuxCommand', 'Invoke-TmuxChain', 'Connect-TmuxControl',
        'Invoke-TmuxControlCommand', 'Disconnect-TmuxControl', 'Watch-TmuxEvent'
    )
    VariablesToExport = @()
    AliasesToExport = @()
    PrivateData = @{
        PSData = @{
            Tags = @('tmux', 'automation', 'Linux', 'macOS')
            ProjectUri = 'https://github.com/libtmux/libtmux-powershell'
            LicenseUri = 'https://github.com/libtmux/libtmux-powershell/blob/master/LICENSE'
            ReleaseNotes = @'
Requires tmux 3.3a or newer. Optional features that a tmux release
mishandles are refused before the requested operation is sent.

Rename sessions and windows, or stop the server with Stop-TmuxServer.
On tmux 3.3a, use a different socket for an immediate restart.
To select a named socket, use LIBTMUX_SOCKET in place of LIBTMUX_SOCKET_NAME.
Without an override, tmux selects the server.

Built on libtmux for .NET 0.1.2.
The API is not settled: pin an exact version.
https://github.com/libtmux/libtmux-dotnet

Release details:
https://github.com/libtmux/libtmux-powershell/blob/master/module/LibTmux/CHANGELOG.md
Changes that span both modules:
https://github.com/libtmux/libtmux-powershell/blob/master/CHANGELOG.md
'@
        }
    }
}
