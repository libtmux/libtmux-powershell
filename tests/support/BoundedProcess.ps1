# Runs a program and returns what it printed, or kills its process tree and throws when it runs
# past the limit or exits nonzero.
function Invoke-BoundedProcess([string] $FileName, [string[]] $Arguments, [int] $TimeoutSeconds) {
    $start = [Diagnostics.ProcessStartInfo]::new($FileName)
    foreach ($argument in $Arguments) { $start.ArgumentList.Add($argument) }
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $process = [Diagnostics.Process]::Start($start)
    try {
        $out = $process.StandardOutput.ReadToEndAsync()
        $err = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit([TimeSpan]::FromSeconds($TimeoutSeconds))) {
            $process.Kill($true)
            throw "$FileName ran past $TimeoutSeconds seconds."
        }
        $log = "$($out.GetAwaiter().GetResult()) $($err.GetAwaiter().GetResult())".Trim()
        if ($process.ExitCode) { throw "$FileName exited $($process.ExitCode): $log" }
        $log
    } finally {
        $process.Dispose()
    }
}
