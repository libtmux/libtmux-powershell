[CmdletBinding()]
param(
    [string] $OutputDirectory = (Join-Path ([IO.Path]::GetTempPath()) ('libtmux-powershell-review-' + [Guid]::NewGuid().ToString('N'))),
    [string] $CoreSource
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
# Keep review builds from reusing MSBuild workers across checkouts.
$env:MSBUILDDISABLENODEREUSE = '1'
$coreRevision = '43a15f53c12fcde92760f196a5c3c96829a60954'
$coreSdk = '10.0.404'
$portSdk = '8.0.425'
$coreRemote = 'https://github.com/libtmux/libtmux-dotnet.git'
$portRemote = 'https://github.com/libtmux/libtmux-powershell.git'
$root = (Resolve-Path -LiteralPath (Split-Path $PSScriptRoot)).Path
# The smoke below builds a handle with no socket; its child joins this sandbox.
. "$root/tests/support/Sandbox.ps1"
$null = Enter-TestSandbox
$output = [IO.Path]::GetFullPath($OutputDirectory, (Get-Location).Path)
$git = (Get-Command git -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
$dotnet = (Get-Command dotnet -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
$python = $null
foreach ($name in @('python3', 'python')) {
    $command = Get-Command $name -CommandType Application -ErrorAction Ignore | Select-Object -First 1
    if (!$command) { continue }
    try {
        $banner = & $command.Source --version
        if (!$LASTEXITCODE -and "$banner" -match '^Python ([0-9]+\.[0-9]+)' -and
            [version] $Matches[1] -ge [version] '3.9') {
            $python = $command.Source
            break
        }
    } catch { continue }
}
if (!$python) { throw 'Python 3.9 or later is required for the .NET package review recipe.' }
$pwsh = [Environment]::ProcessPath

function Invoke-Native([string] $Executable, [string[]] $Arguments, [string] $Operation) {
    & $Executable @Arguments
    if ($LASTEXITCODE) { throw "$Operation failed with exit $LASTEXITCODE." }
}

function Get-GitRevision([string] $Path) {
    $actualRoot = & $git -C $Path rev-parse --show-toplevel
    if ($LASTEXITCODE -or !$actualRoot -or $actualRoot.Trim() -cne $Path) {
        throw "Source must be a Git checkout root: $Path"
    }
    $changes = @(& $git -C $Path status --porcelain --untracked-files=normal)
    if ($LASTEXITCODE) { throw "Cannot inspect source changes: $Path" }
    if ($changes.Count) { throw "Source checkout has uncommitted changes: $Path" }
    $revision = & $git -C $Path rev-parse HEAD
    if ($LASTEXITCODE -or !$revision -or $revision.Trim() -notmatch '^[0-9a-f]{40}$') {
        throw "Cannot identify source revision: $Path"
    }
    $revision.Trim()
}

function Assert-OutsideSource([string] $Path, [string] $Source) {
    $prefix = $Source.TrimEnd([IO.Path]::DirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar
    if ($Path.Equals($Source, [StringComparison]::OrdinalIgnoreCase) -or
        $Path.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Output directory must be outside both source checkouts.'
    }
}

# Resolves every link in the path, so an output reached through a link into a source checkout is
# still seen as inside it.
function Get-CanonicalPath([string] $Path) {
    $full = [IO.Path]::GetFullPath($Path)
    $anchor = [IO.Path]::GetPathRoot($full)
    $resolved = $anchor
    foreach ($segment in $full.Substring($anchor.Length).Split(
        [IO.Path]::DirectorySeparatorChar, [StringSplitOptions]::RemoveEmptyEntries)) {
        $candidate = Join-Path $resolved $segment
        $target = [IO.DirectoryInfo]::new($candidate).ResolveLinkTarget($true)
        $resolved = if ($target) { Get-CanonicalPath $target.FullName } else { $candidate }
    }
    $resolved
}

if (Test-Path -LiteralPath $output) { throw "Output directory already exists: $output" }
$parent = Split-Path $output
if (!(Test-Path -LiteralPath $parent -PathType Container)) {
    throw "Output parent directory does not exist: $parent"
}
$canonicalOutput = Join-Path (Get-CanonicalPath $parent) (Split-Path $output -Leaf)
Assert-OutsideSource $canonicalOutput (Get-CanonicalPath $root)
$portRevision = Get-GitRevision $root
if ($CoreSource) {
    $CoreSource = (Resolve-Path -LiteralPath $CoreSource).Path
    Assert-OutsideSource $canonicalOutput (Get-CanonicalPath $CoreSource)
    if ((Get-GitRevision $CoreSource) -cne $coreRevision) {
        throw "Core source revision must be $coreRevision."
    }
}

$sdks = @(& $dotnet --list-sdks)
if ($LASTEXITCODE) { throw 'Cannot list installed .NET SDKs.' }
foreach ($version in @($portSdk, $coreSdk)) {
    if (!@($sdks | Where-Object { $_ -match ('^' + [regex]::Escape($version) + '\s+\[') }).Count) {
        throw "The .NET SDK $version is required. Install the pinned SDKs with mise before bootstrap."
    }
}

$null = New-Item -ItemType Directory -Path $output
# SDK library packs can have a different hash than the locked NuGet archive.
$env:NUGET_PACKAGES = Join-Path $output 'core-package-cache'
"ReviewOutput=$output"
try {
    $port = Join-Path $output 'port'
    $core = Join-Path $output 'core'
    $feed = Join-Path $output 'feed'
    $baseline = Join-Path $output 'lock-baseline'
    $cache = Join-Path $output 'package-cache'

    Invoke-Native $git @('clone', '--quiet', '--no-hardlinks', $root, $port) 'Clone PowerShell source'
    Invoke-Native $git @('-C', $port, 'remote', 'set-url', 'origin', $portRemote) 'Set PowerShell source URL'
    if ((Get-GitRevision $port) -cne $portRevision) { throw 'PowerShell source changed during bootstrap.' }
    if ($CoreSource) {
        Invoke-Native $git @('clone', '--quiet', '--no-hardlinks', $CoreSource, $core) 'Clone .NET core source'
    } else {
        Invoke-Native $git @('clone', '--quiet', '--no-checkout', $coreRemote, $core) 'Clone .NET core source'
        Invoke-Native $git @('-C', $core, 'checkout', '--quiet', '--detach', $coreRevision) 'Select .NET core revision'
    }
    Invoke-Native $git @('-C', $core, 'remote', 'set-url', 'origin', $coreRemote) 'Set .NET core source URL'
    if ((Get-GitRevision $core) -cne $coreRevision) { throw 'Cloned .NET core revision differs from the reviewed source.' }

    foreach ($selection in @(@($core, $coreSdk), @($port, $portSdk))) {
        Push-Location $selection[0]
        try {
            $selected = (& $dotnet --version).Trim()
            if ($LASTEXITCODE -or $selected -cne $selection[1]) {
                throw "Source requires .NET SDK $($selection[1]); selected $selected."
            }
        } finally { Pop-Location }
    }

    $review = Join-Path $port 'scripts/review-dependencies/ReviewDependencies.ps1'
    $runId = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $attempt = [Security.Cryptography.RandomNumberGenerator]::GetInt32(1, [int]::MaxValue)
    $version = & $pwsh -NoLogo -NoProfile -File $review version -RunId $runId -Attempt $attempt
    if ($LASTEXITCODE -or [string]::IsNullOrWhiteSpace($version)) {
        throw 'Cannot create a unique review package version from the committed dependency pin.'
    }
    $version = $version.Trim()

    Invoke-Native $python @((Join-Path $core 'scripts/package-review/package_review.py'), '--version', $version,
        '--revision', $coreRevision, '--output', $feed) 'Build and inspect .NET review packages'
    $provenance = Get-Content -LiteralPath (Join-Path $feed 'provenance.json') -Raw | ConvertFrom-Json
    if ($provenance.version -cne $version -or $provenance.revision -cne $coreRevision -or
        $provenance.inspection -cne 'passed') {
        throw 'Inspected .NET package provenance differs from the requested version or revision.'
    }

    Invoke-Native $pwsh @('-NoLogo', '-NoProfile', '-File', $review, 'prepare', '-Version', $version,
        '-Baseline', $baseline) 'Prepare disposable dependency pins'
    Invoke-Native $pwsh @('-NoLogo', '-NoProfile', '-File', (Join-Path $port 'eng/Build.ps1'),
        '-Restore', '-UpdateLock', '-CorePackageDirectory', $feed, '-PackageCache', $cache) 'Build PowerShell modules'
    Invoke-Native $pwsh @('-NoLogo', '-NoProfile', '-File', $review, 'verify', '-Version', $version,
        '-Baseline', $baseline) 'Verify disposable dependency locks'

    foreach ($name in @('LibTmux', 'LibTmux.Query.Json', 'LibTmux.Workspace')) {
        $file = "$name.$version.nupkg"
        $records = @($provenance.packages | Where-Object file -CEQ $file)
        if ($records.Count -ne 1 -or
            (Get-FileHash -LiteralPath (Join-Path $feed $file)).Hash.ToLowerInvariant() -cne $records[0].sha256) {
            throw "Review package differs from inspected provenance: $file"
        }
    }

    $release = & (Join-Path $port 'eng/ReleaseVersion.ps1')
    $modulePath = Join-Path $port 'build/Modules'
    foreach ($name in @('LibTmux', 'LibTmux.Workspace')) {
        if (!(Test-Path -LiteralPath (Join-Path $modulePath "$name/$($release.ModuleVersion)/$name.psd1") -PathType Leaf)) {
            throw "Staged PowerShell module is missing: $name"
        }
    }
    $smoke = @'
    $ErrorActionPreference = 'Stop'
    $version = (& (Join-Path $env:LIBTMUX_REVIEW_SOURCE 'eng/ReleaseVersion.ps1')).ModuleVersion
    $modules = Join-Path $env:LIBTMUX_REVIEW_SOURCE 'build/Modules'
    $coreRoot = Join-Path $modules "LibTmux/$version"
    $workspaceRoot = Join-Path $modules "LibTmux.Workspace/$version"
    $coreModule = Import-Module (Join-Path $coreRoot 'LibTmux.psd1') -PassThru -ErrorAction Stop
    $workspaceModule = Import-Module (Join-Path $workspaceRoot 'LibTmux.Workspace.psd1') -PassThru -ErrorAction Stop
    if ($coreModule.ModuleBase -cne $coreRoot -or $workspaceModule.ModuleBase -cne $workspaceRoot -or
        $coreModule.Version.ToString() -cne $version -or $workspaceModule.Version.ToString() -cne $version) {
        throw 'Loaded modules differ from the staged manifests.'
    }
    $server = LibTmux\New-TmuxServer
    if ($server.GetType().FullName -cne 'LibTmux.Server' -or
        $server.GetType().Assembly.Location -cne (Join-Path $coreRoot 'lib/LibTmux.dll')) {
        throw 'The staged native server type is unavailable.'
    }
    'PASS staged module imports'
'@
    $previousModulePath = $env:PSModulePath
    $previousReviewSource = $env:LIBTMUX_REVIEW_SOURCE
    try {
        $env:PSModulePath = $modulePath
        $env:LIBTMUX_REVIEW_SOURCE = $port
        Invoke-Native $pwsh @('-NoLogo', '-NoProfile', '-Command', $smoke) 'Import staged PowerShell modules'
    } finally {
        $env:PSModulePath = $previousModulePath
        $env:LIBTMUX_REVIEW_SOURCE = $previousReviewSource
    }

    $modulePackages = Join-Path $output 'module-packages'
    try {
        $env:PSModulePath = "$modulePath$([IO.Path]::PathSeparator)$previousModulePath"
        Invoke-Native $pwsh @('-NoLogo', '-NoProfile', '-File', (Join-Path $port 'eng/Package.ps1'),
            '-DestinationPath', $modulePackages) 'Package PowerShell modules'
    } finally {
        $env:PSModulePath = $previousModulePath
    }
    $moduleEvidence = Get-Content -LiteralPath (Join-Path $modulePackages 'package-evidence.json') -Raw |
        ConvertFrom-Json
    if (@($moduleEvidence.packages).Count -ne 2) {
        throw 'PowerShell package evidence must identify both modules.'
    }
    foreach ($name in @('LibTmux', 'LibTmux.Workspace')) {
        $file = "$name.$($release.PackageVersion).nupkg"
        $records = @($moduleEvidence.packages | Where-Object file -CEQ $file)
        if ($records.Count -ne 1 -or
            (Get-FileHash -LiteralPath (Join-Path $modulePackages $file)).Hash.ToLowerInvariant() -cne $records[0].sha256) {
            throw "PowerShell package differs from its recorded hash: $file"
        }
    }

    $checks = [Collections.Generic.List[object]]::new()
    foreach ($suite in @('Package', 'Install')) {
        Invoke-Native $pwsh @('-NoLogo', '-NoProfile', '-File', (Join-Path $port 'eng/Test.ps1'),
            '-Suite', $suite, '-PackageRoot', $modulePackages) "Verify installed $suite suite"
        $receipt = Get-Content -LiteralPath (Join-Path $port "build/test-$suite.json") -Raw |
            ConvertFrom-Json
        if ($receipt.suite -cne $suite -or $receipt.status -cne 'PASS') {
            throw "Installed $suite receipt did not pass."
        }
        $checks.Add(@{ suite = $suite; status = $receipt.status; seconds = $receipt.seconds;
            receipt = "port/build/test-$suite.json" })
    }

    @{ status = 'PASS'; version = $version; portRevision = $portRevision;
        coreRevision = $coreRevision; modulePath = $modulePath; packageFeed = $feed;
        modulePackageRoot = $modulePackages; modulePackages = @($moduleEvidence.packages);
        coreProvenance = 'feed/provenance.json';
        modulePackageEvidence = 'module-packages/package-evidence.json';
        checks = @($checks.ToArray()) } |
        ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $output 'bootstrap.json')
    "PSModulePath=$modulePath"
    "ModulePackages=$modulePackages"
} catch {
    throw "Bootstrap failed: $($_.Exception.Message)`nPartial output remains at $output. Inspect it, then choose a new -OutputDirectory or remove it after inspection."
}
