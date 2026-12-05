# A developer can pack successive releases into the same directory.
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
$release = & "$root/eng/ReleaseVersion.ps1"
$destination = [IO.Directory]::CreateTempSubdirectory('libtmux-pack-').FullName
$priorModules = $env:PSModulePath
try {
    $env:PSModulePath = "$root/build/Modules$([IO.Path]::PathSeparator)$priorModules"
    $older = Join-Path $destination 'LibTmux.0.0.1.nupkg'
    [IO.Compression.ZipFile]::Open($older, [IO.Compression.ZipArchiveMode]::Create).Dispose()
    $priorHash = (Get-FileHash -LiteralPath $older).Hash
    & "$root/eng/Package.ps1" -DestinationPath $destination

    $evidence = Get-Content -LiteralPath "$destination/package-evidence.json" -Raw | ConvertFrom-Json
    $expected = @("LibTmux.$($release.PackageVersion).nupkg", "LibTmux.Workspace.$($release.PackageVersion).nupkg")
    if (Compare-Object $expected @($evidence.packages.file) -CaseSensitive) {
        throw 'Package evidence must name only the two archives from this build.'
    }
    if ((Get-FileHash -LiteralPath $older).Hash -cne $priorHash) { throw 'Packaging changed an older archive.' }
    'PASS package evidence in a reused destination'

    & {
        # The checkout advanced after staging. The DLLs still carry their original Git revision.
        function git { '0000000000000000000000000000000000000000' }
        $other = Join-Path $destination 'another-commit'
        try { & "$root/eng/Package.ps1" -DestinationPath $other }
        catch {
            if ($_.Exception.Message -notlike '*was built from a different commit*') { throw }
            if (Test-Path -LiteralPath $other) { throw 'Packing stale assemblies created release output.' }
            return
        }
        throw 'Package evidence accepted a different source commit from the staged assembly.'
    }
    'PASS stale assembly source refused'
} finally {
    $env:PSModulePath = $priorModules
    Remove-Item -LiteralPath $destination -Recurse -Force
}
