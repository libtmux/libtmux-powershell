[CmdletBinding()]
param(
    [Parameter(Mandatory, Position = 0)] [ValidateSet('suites', 'repeat', 'report')] [string] $Action,
    [string] $PackageRoot,
    [ValidateRange(1, [int]::MaxValue)] [int] $Repeat = 10,
    [string] $Suites,
    [string] $Receipts,
    [string] $Csv,
    [string] $Label,
    [string] $Summary
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
Set-StrictMode -Version Latest
$root = Split-Path (Split-Path $PSScriptRoot)
$runner = Join-Path $root 'eng/Test.ps1'

function Get-RepeatableSuite {
    $parameter = (Get-Command $runner).Parameters['Suite']
    $set = $parameter.Attributes | Where-Object { $_ -is [Management.Automation.ValidateSetAttribute] }
    $set.ValidValues | Where-Object { $_ -cnotin 'All', 'Product', 'Documentation', 'Mcp' }
}

function Get-StressTestName($Record) {
    $name = [IO.Path]::GetFileName($Record.script) -creplace '\.Tests\.ps1$'
    $arguments = $Record['arguments'] ?? @()
    $kept = for ($index = 0; $index -lt $arguments.Count; $index++) {
        if ($arguments[$index] -cin '-ModuleRoot', '-PackageRoot', '-PSResourceGetVersion') { $index++ }
        else { $arguments[$index] }
    }
    (@($name) + @($kept)) -join ' '
}

if ($Action -eq 'suites') {
    Get-RepeatableSuite
    return
}

if ($Action -eq 'repeat') {
    if (!$PackageRoot -or !$Receipts) { throw 'Supply -PackageRoot and -Receipts to repeat the suites.' }
    if (Test-Path -LiteralPath $Receipts) { throw 'Choose a new -Receipts directory for this run.' }
    $available = @(Get-RepeatableSuite)
    $selected = if ($Suites) { @($Suites -split '\s+' | Where-Object { $_ }) } else { $available }
    if (!$selected -or @($selected | Where-Object { $_ -cnotin $available }).Count) {
        throw "Choose suites from: $($available -join ', ')."
    }
    $failedReceipts = [Collections.Generic.List[string]]::new()
    for ($iteration = 1; $iteration -le $Repeat; $iteration++) {
        $destination = [IO.Directory]::CreateDirectory((Join-Path $Receipts $iteration))
        foreach ($suite in $selected) {
            $receipt = Join-Path $root "build/test-$suite.json"
            if ([IO.File]::Exists($receipt)) { [IO.File]::Delete($receipt) }
            & ([Environment]::ProcessPath) -NoLogo -NoProfile -File $runner -Suite $suite -PackageRoot $PackageRoot
            if ([IO.File]::Exists($receipt)) {
                Copy-Item -LiteralPath $receipt -Destination $destination.FullName
            } else {
                $failedReceipts.Add("$suite iteration $iteration (exit $LASTEXITCODE)")
            }
        }
    }
    if ($failedReceipts.Count) { throw "Missing suite receipts for $($failedReceipts -join ', ')." }
    return
}

if (!$Receipts -or !$Csv -or !$Label) { throw 'Supply -Receipts, -Csv and -Label to report the run.' }
$iterations = @(Get-ChildItem -LiteralPath $Receipts -Directory | Where-Object Name -Match '^[1-9]\d*$')
$tests = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
foreach ($iteration in $iterations) {
    foreach ($receipt in (Get-ChildItem -LiteralPath $iteration.FullName -File -Filter 'test-*.json')) {
        $run = Get-Content -LiteralPath $receipt.FullName -Raw | ConvertFrom-Json -AsHashtable
        foreach ($record in $run.commands) {
            $name = Get-StressTestName $record
            if (!$tests.ContainsKey($name)) {
                $tests[$name] = @{ failures = 0; timeouts = 0; seconds = [Collections.Generic.List[double]]::new() }
            }
            $test = $tests[$name]
            $test.failures += [int] ($record.exit -ne 0)
            $test.timeouts += [int] $record.timedOut
            $test.seconds.Add($record.seconds)
        }
    }
}
if (!$tests.Count) { throw 'No test observations were found in the receipts.' }

$culture = [Globalization.CultureInfo]::InvariantCulture
$rows = foreach ($entry in $tests.GetEnumerator()) {
    $test = $entry.Value
    $test.seconds.Sort()
    $count = $test.seconds.Count
    $left = [int] [Math]::Floor(($count - 1) / 2)
    $right = [int] [Math]::Floor($count / 2)
    $median = ($test.seconds[$left] + $test.seconds[$right]) / 2
    [pscustomobject]@{
        test           = $entry.Key
        iterations     = $iterations.Count
        runs           = $count
        failures       = $test.failures
        timeouts       = $test.timeouts
        median_seconds = $median.ToString('F1', $culture)
        max_seconds    = $test.seconds[-1].ToString('F1', $culture)
    }
}
$rows = $rows | Sort-Object @{ Expression = 'failures'; Descending = $true }, 'test'
$rows | Export-Csv -LiteralPath $Csv -NoTypeInformation
$lines = @("### $Label", '',
    '| Test | Iterations | Runs | Failures | Timeouts | Median seconds | Max seconds |',
    '| --- | --- | --- | --- | --- | --- | --- |')
$lines += foreach ($row in $rows) { '| ' + ($row.PSObject.Properties.Value -join ' | ') + ' |' }
$failures = ($rows | Measure-Object -Property failures -Sum).Sum
$markdown = ($lines + @('', "Failures across all tests: $failures", '') -join "`n")
if ($Summary) { [IO.File]::AppendAllText($Summary, "$markdown`n") }
$markdown
