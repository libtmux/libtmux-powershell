$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Assert-That([bool] $Condition, [string] $Message) {
    if (!$Condition) { throw $Message }
}

$stress = Join-Path (Split-Path $PSScriptRoot) 'MacosStress.ps1'
$temporary = [IO.Directory]::CreateTempSubdirectory('libtmux-stress-')
try {
    $suites = @(& $stress suites)
    Assert-That ('Attachment' -cin $suites -and 'Fixture' -cin $suites) 'The stress suite list omitted a real test.'
    Assert-That (!@($suites | Where-Object { $_ -cin 'All', 'Product', 'Documentation', 'Mcp' }).Count) `
        'The stress suite list includes an aggregate or a separately installed tool.'

    foreach ($iteration in 1..3) {
        $period = [IO.Directory]::CreateDirectory((Join-Path $temporary.FullName $iteration))
        $code = if ($iteration -eq 2) { 1 } else { 0 }
        $records = @(
            @{ script = 'tests/Remove.Tests.ps1'; arguments = @('-ModuleRoot', "/tmp/$iteration"); exit = $code; timedOut = $false; seconds = $iteration }
            @{ script = 'tests/Read.Tests.ps1'; exit = 0; timedOut = $false; seconds = 1.0 }
        )
        @{ suite = 'Remove'; status = 'PASS'; seconds = 1.0; commands = $records } |
            ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $period.FullName 'test-Remove.json')
    }
    $modes = @(
        @{ script = 'tests/Help.Tests.ps1'; arguments = @('-ModuleRoot', '/tmp/a', '-Mode', 'Terminal'); exit = $null; timedOut = $true; seconds = 30.0 }
        @{ script = 'tests/Help.Tests.ps1'; arguments = @('-ModuleRoot', '/tmp/b', '-Mode', 'Workspace'); exit = 0; timedOut = $false; seconds = 1.0 }
    )
    @{ suite = 'Help'; status = 'FAIL'; seconds = 31.0; commands = $modes } |
        ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $temporary.FullName '1/test-Help.json')

    $csv = Join-Path $temporary.FullName 'stress.csv'
    $summary = Join-Path $temporary.FullName 'summary.md'
    $null = & $stress report -Receipts $temporary.FullName -Csv $csv -Summary $summary -Label 'Linux control'
    $rows = Import-Csv -LiteralPath $csv
    $remove = $rows | Where-Object test -CEQ 'Remove'
    Assert-That ($remove.iterations -ceq '3' -and $remove.runs -ceq '3' -and $remove.failures -ceq '1' -and
        $remove.median_seconds -ceq '2.0' -and $remove.max_seconds -ceq '3.0') `
        'The report did not group the same test across disposable module paths and count its failure.'
    Assert-That (($rows | Where-Object test -CEQ 'Read').failures -ceq '0') 'The passing test had failures.'
    Assert-That (($rows | Where-Object test -CEQ 'Help -Mode Terminal').timeouts -ceq '1' -and
        ($rows | Where-Object test -CEQ 'Help -Mode Workspace').failures -ceq '0') `
        'The report merged variants or lost the timeout.'
    $markdown = Get-Content -LiteralPath $summary -Raw
    Assert-That ($markdown.Contains('### Linux control') -and $markdown.Contains('Failures across all tests: 2')) `
        'The job summary omitted the runner or total failures.'
} finally {
    $temporary.Delete($true)
}
'PASS macOS stress suite selection, receipt counts, timeouts, variants and summary'
