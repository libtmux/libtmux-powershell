# Contributing

This repository contains the native cmdlet and package foundation for
libtmux for PowerShell. The full automation suite is under development.

Read [AGENTS.md](../AGENTS.md) for change discipline,
[REVIEW.md](../REVIEW.md) for architecture and review rules, and
[WRITING.md](WRITING.md) for prose and commit conventions.

## Modules

The module exposes C# cmdlets built on the LibTmux NuGet package from
[libtmux for .NET](https://github.com/libtmux/libtmux-dotnet). Use these names
for the implementation:

| Surface | Name |
| --- | --- |
| Prose and documentation titles | libtmux for PowerShell |
| Gallery module and published folder | `LibTmux` |
| Manifest | `LibTmux.psd1` |
| Cmdlet project, assembly, and namespace | `LibTmux.PowerShell` |
| Cmdlet nouns | Singular `Tmux` nouns, such as `Get-TmuxSession` |
| Output types | LibTmux's own types, such as `LibTmux.Session` |
| Default views | `LibTmux.Format.ps1xml` |

Build and package on PowerShell 7.4.20. Both projects target .NET 8 and
compile against `System.Management.Automation` 7.4.0, the minimum caller
version in both manifests. PowerShell supplies that assembly at runtime.
Linux CI exercises the legacy 7.4 and maintained 7.6 LTS lanes. The
[macOS trial](workflows/macos-trial.yml) is advisory and does not establish
support. Keep module, folder, and manifest casing consistent. Export cmdlets
explicitly and do not export aliases that could shadow the `tmux` executable.
Pin the bundled LibTmux dependency to an exact version when a project is added.

Gallery releases are numbered `0.1.N`: `0.1.0`, then `0.1.1`, `0.1.2` and so
on, incrementing N for each release. A release carries no `-alpha` or other
prerelease label unless the maintainer asks for one. This is independent of
the LibTmux NuGet version. Set `ModuleVersion` to the release in both
manifests and leave `PrivateData.PSData.Prerelease` unset. Workspace's package
dependency requires the exact core version, and its runtime manifest uses the
same numeric `RequiredVersion`. Record the bundled .NET dependency version in
release notes. The earlier `0.1.0-alpha1` to `0.1.0-alpha3` releases stay on
the Gallery as prereleases.
Local package artifacts do not establish publication or platform support.

## Setup

[.tool-versions](../.tool-versions) pins PowerShell and the .NET SDK.
[global.json](../global.json) enforces the effective SDK, including when
mise uses a shared dotnet launcher. Development pins do not establish tested
platform or tmux compatibility.

Install the pinned tools with mise from the repository root:

```console
$ mise install
```

To install local tmux matrix versions (`3.0a` onward, `preview`, or git refs)
on Linux or macOS with mise, add
[libtmux/mise-tmux](https://github.com/libtmux/mise-tmux) (`v0.1.0`):

```console
$ mise plugins install tmux 'https://github.com/libtmux/mise-tmux#v0.1.0'
```

```console
$ mise install tmux@3.3a tmux@3.8
```

Both modules consume published .NET 0.1.2 packages, pinned in
[Directory.Packages.props](../Directory.Packages.props). Restore uses NuGet.org,
the optional `build/nuget` feed, and an isolated `build/packages` cache.
Restore checks the committed lockfiles and stages both modules:

```console
$ pwsh -NoLogo -NoProfile -File eng/Build.ps1 \
    -Restore
```

When changing a dependency, update its exact reference and run with
`-Restore -UpdateLock`. Shared .NET development can use the optional
[review-package workflow](#review-package-builds).

## Review package builds

Use this workflow to test shared .NET source changes before publication.
In addition to the normal setup, it needs Git, Python 3.9 or newer and .NET
SDK 10.0.404. Install both SDKs where the same `dotnet` can find them.
From a clean committed checkout, choose a new sibling output directory:

```console
$ pwsh -NoLogo -NoProfile -File eng/BootstrapReview.ps1 \
    -OutputDirectory "$PWD/../libtmux-powershell-review"
```

The bootstrap builds the .NET 0.1.2 source revision pinned in
[BootstrapReview.ps1](../eng/BootstrapReview.ps1) under a unique prerelease
package version.
It writes inspected .NET archives to `feed/`, PowerShell archives to
`module-packages/`; `bootstrap.json` records package hashes and the status and
paths of the `Package` and `Install` check receipts. Use its printed paths for
further tests. It leaves this checkout's pins and lockfiles unchanged and
publishes nothing. If a run fails, keep its partial output for inspection and
retry with a new output directory after resolving the error.

To reuse those review archives, work in the bootstrap's disposable `port/`
checkout. Its pins and locks identify the exact inspected bytes. Set
`CORE_PACKAGES` to the corresponding `feed/` directory:

```console
$ pwsh -NoLogo -NoProfile -File eng/Build.ps1 \
    -Restore \
    -CorePackageDirectory "$CORE_PACKAGES" \
    -PackageCache build/review-package-cache
```

Choose a fresh cache directory for the first consumer proof.
`-CorePackageDirectory` requires `-Restore`: it checks the inspected
core/query/workspace hashes before restore and does not repack the archives.
Keep lock checking enabled when consuming the existing archives.

To build shared .NET source manually, use a new, unused prerelease identifier.
The archives contain ZIP entry timestamps, so rebuilding the source is not a
promise to reproduce the locked package bytes. Do not overwrite or recreate a
review version to satisfy existing locks.

Set `CORE_SOURCE` to a clean checkout of the shared source, `CORE_REVISION` to
its full Git revision, `REVIEW_VERSION` to the new identifier, and
`CORE_PACKAGES` to a new output directory. Use absolute directory paths.
The checkout uses its own SDK pin; avoid running this recipe while another
task builds in that checkout. Its
[review package recipe](https://github.com/libtmux/libtmux-dotnet/blob/v0.1.2/scripts/package-review/package_review.py)
packs the shared packages, runs their native inspector and writes archive
hashes to `provenance.json`:

```console
$ python "$CORE_SOURCE/scripts/package-review/package_review.py" \
    --version "$REVIEW_VERSION" \
    --revision "$CORE_REVISION" \
    --output "$CORE_PACKAGES"
```

Deliberately update the three exact LibTmux dependency pins in `Directory.Packages.props`
to `REVIEW_VERSION`, then regenerate the locks against these new archives:

```console
$ pwsh -NoLogo -NoProfile -File eng/Build.ps1 \
    -Restore \
    -UpdateLock \
    -CorePackageDirectory "$CORE_PACKAGES" \
    -PackageCache build/new-review-package-cache
```

Review the changed versions and content hashes in both lockfiles, then run
the installed package checks below. Subsequent restores omit `-UpdateLock`.
These commands create local review artifacts; they do not publish archives.

## Build and check modules

After restore, rebuild and stage without network access:

```console
$ pwsh -NoLogo -NoProfile -File eng/Build.ps1
```

Create local `.nupkg` module artifacts using PSResourceGet 1.1.1, included
with the baseline PowerShell installation. This does not publish them:

```console
$ PSModulePath="$PWD/build/Modules" \
    pwsh -NoLogo -NoProfile -File eng/Package.ps1 \
    -DestinationPath artifacts/local-build
```

Execute fresh-process consumer checks from extracted packages:

```console
$ pwsh -NoLogo -NoProfile -File eng/Test.ps1 \
    -Suite Package \
    -PackageRoot artifacts/local-build
```

Verify native package-manager dependency resolution using a temporary local
repository. The test unregisters only its own repository and checks that
pre-existing repository settings remain unchanged:

```console
$ pwsh -NoLogo -NoProfile -File eng/Test.ps1 \
    -Suite Install \
    -PackageRoot artifacts/local-build
```

The `Install` and `All` suites select PSResourceGet 1.1.1 on the baseline
runtime and 1.2.1 on PowerShell 7.6 or later. Both are exact pins; the runner
does not download a missing version. Use `-PSResourceGetVersion` to select
either pin explicitly when verifying a different installed tool combination.

Use `-Suite InstallByName` with the same package directory to run
`Install-PSResource` and `Import-Module` for each module in a fresh user
profile. Installing Workspace alone must also install its exact core
dependency. Linux CI runs this check with the package manager bundled in
PowerShell 7.4.0 as well as on the full product lanes.

Execute the owned real-tmux fixture's lifecycle checks:

```console
$ pwsh -NoLogo -NoProfile -File eng/Test.ps1 -Suite Fixture
```

Execute the read cmdlets against installed artifacts and an owned tmux server:

```console
$ pwsh -NoLogo -NoProfile -File eng/Test.ps1 \
    -Suite Read \
    -PackageRoot artifacts/local-build
```

The `Sandbox`, `Socket`, `Snapshot`, `Capture`, `Create`, `Remove`, `Rename`,
`Input`, `Wait`, `Options`, `Hooks`, `Environment`, `Layout`, `Placement`,
`Clients`, `Formatting`, `Runtime`, `Help` and `Examples` suites use the same
artifact argument. Run `Product` and `Documentation` separately for the complete
implemented checks within the outer-loop budget. `All` combines those
selections; none establishes the full architecture or compatibility matrix.
The runner enters the [test sandbox](#test-sandbox), so every test child
process starts without `TMUX`, `TMUX_PANE` or `LIBTMUX_SOCKET*`. It sets
`LIBTMUX_CONTROL_TRANSPORT=0` only for the scripts that wrap tmux to trace or
inject invocations and so need to see each command (`$processTransportScripts`
in `eng/Test.ps1`); every other script runs on the library's default
transport. `Create` verifies native creation plus
first-daemon cleanup on success and injected consumer failure in separate
disposable processes.

Task-guide fences are checked against `examples/Guides.ps1`. Check source IDs,
registration and snippet drift without importing the product or starting tmux:

```console
$ pwsh -NoLogo -NoProfile -File tests/GuideExamples.Tests.ps1
```

Execute the guide operations from installed packages with native outcomes and
owned cleanup. The `Guides` suite is also included in `All`:

```console
$ pwsh -NoLogo -NoProfile -File eng/Test.ps1 \
    -Suite Guides \
    -PackageRoot artifacts/local-build
```

For a full installed check, run the product and documentation selections in
separate processes:

```console
$ pwsh -NoLogo -NoProfile -File eng/Test.ps1 \
    -Suite Product \
    -PackageRoot artifacts/local-build
```

```console
$ pwsh -NoLogo -NoProfile -File eng/Test.ps1 \
    -Suite Documentation \
    -PackageRoot artifacts/local-build
```

For bug fixes and behavioral changes, confirm test bite after the fix passes by
temporarily reverting `src/` and `module/` to `origin/master` (or
`<pre_fix_head>` when fixing a defect introduced earlier in the same pull
request) while keeping `tests/` at `HEAD`, rebuilding and repackaging the
modules, verifying the targeted suite fails, and restoring `HEAD`:

```console
$ git diff --name-only --diff-filter=A origin/master..HEAD \
    -- src module | \
    while IFS= read -r path; do rm -f -- "$path"; done && \
  git restore --source=origin/master --worktree -- src module && \
  pwsh -NoLogo -NoProfile -File eng/Build.ps1 && \
  PSModulePath="$PWD/build/Modules" \
    pwsh -NoLogo -NoProfile -File eng/Package.ps1 \
    -DestinationPath artifacts/local-build && \
  ! pwsh -NoLogo -NoProfile -File eng/Test.ps1 \
    -Suite Product \
    -PackageRoot artifacts/local-build && \
  git restore --source=HEAD --worktree -- src module
```

Install the pinned analyzer and help generator during setup:

```console
$ pwsh -NoLogo -NoProfile -File eng/Setup.ps1
```

Run PowerShell analysis after setup, without downloading tools:

```console
$ pwsh -NoLogo -NoProfile -File eng/Lint.ps1
```

Check that code blocks in every Markdown page and the example programs stay
within 80 columns. CI runs the shared
[check-example-width](https://github.com/libtmux/.github/blob/bd3bae79572512da032287202d74c8da03b5967b/actions/check-example-width/README.md)
action of libtmux/.github, pinned in `ci.yml`. Run its helper with uv, at the
same commit, from the repository root:

```console
$ uv run \
    https://raw.githubusercontent.com/libtmux/.github/bd3bae79572512da032287202d74c8da03b5967b/actions/check-example-width/check_example_width.py
```

Check that the README pages link each package directory, link the first
mention of every public cmdlet and native type to its libtmux.org page, and
name only relative paths and headings that exist. The check plants each fault
it guards against and needs no installed module or tmux:

```console
$ pwsh -NoLogo -NoProfile -File tests/ReadmeLinks.Tests.ps1
```

Add `-Online` to request every absolute URL on those pages. It follows up to
five redirects, lists them, and fails unless each URL ends in status 200. It
reaches the network, so keep it out of the inner and mid loops:

```console
$ pwsh -NoLogo -NoProfile -File tests/ReadmeLinks.Tests.ps1 \
    -Online
```

Native help is authored under `docs/reference/` and generated with the pinned
PlatyPS version. Check that the packaged MAML matches its source:

```console
$ pwsh -NoLogo -NoProfile -File eng/Help.ps1 -Check
```

Omit `-Check` to regenerate help before building and packaging. Run the
generator in a fresh process: its authoring dependencies must not share the
product module's assembly load context.

Check C# formatting without rebuilding:

```console
$ dotnet format src/LibTmux.PowerShell/LibTmux.PowerShell.csproj \
    --verify-no-changes \
    --no-restore
```

```console
$ dotnet format \
    src/LibTmux.Workspace.PowerShell/LibTmux.Workspace.PowerShell.csproj \
    --verify-no-changes \
    --no-restore
```

Build and packaging are outer-loop work. Package consumer checks cover
both import orders, module-qualified calls, native types, reimport, no-tmux
imports and assembly conflicts. Fixture checks are integration tests.
The complete platform, example and API suites are not established yet.

## Documentation API export

Run `eng/Setup.ps1` to install the pinned PlatyPS tool before exporting.
The exporter reads authored prose, links, defaults, and examples with PlatyPS
in a separate process, then combines them with packaged help and native
command metadata. Website exports retain inline code, Markdown links, and
keyboard-key markup. Packaged MAML uses plain prose for `Get-Help` and keeps
its related links; it does not change the displayed executable examples.

Export the public command surface from a committed source checkout:

```console
$ pwsh -NoLogo -NoProfile -File eng/Export-Docs.ps1 \
    -Restore
```

The exporter rebuilds both modules and writes `build/docs/api.json`. It
compares the manifest exports with native command discovery and packaged
MAML help. Each command retains its parameter sets, pipeline binding,
validation, confirmation behavior, input/output types, examples and source
locations. Roslyn reads declarations and initializers without executing
them. The artifact records the source revision, input hashes and tool
versions; changed API or help sources fail extraction.

Omit `-Restore` after the locked dependencies have been restored. Use
`-SourceRoot` to extract another committed checkout with this exporter,
and `-OutputPath` to select another artifact destination. The exporter hash
identifies the tooling independently of the selected API source.
Run the contract check:

```console
$ pwsh -NoLogo -NoProfile -File tests/DocsExport.Tests.ps1
```

This checks extraction fidelity, including a missing-parameter-set negative
control. It does not execute the documented examples or establish that the
website has rendered or published the artifact.

The Linux build job runs the exporter and contract check after native help
validation. It saves `powershell-docs-api` as a separate CI artifact before
packing the modules. Website previews and publication use the shared
documentation workflow and retain their own source and tooling provenance.

## Website publication

The [docs workflow](workflows/docs.yml) builds the selected source with the
shared libtmux.org workflow. Keep its build and publisher references pinned
to the same full commit in `libtmux/docs`. The native exporter comes from the
calling workflow's tested commit; its provenance stays separate from the
selected source revision.

A `master` push publishes `/en/powershell/latest/`. A `v*` release tag
publishes its version, which is the default, plus `next` for a prerelease.
Same-repository pull requests publish `/en/powershell/pr-N/` from the tested
merge commit. Before publishing, the workflow checks that the PR is still
open in this repository and its current head and merge match the tested
revision. Fork pull requests build without publishing. Closing a pull
request deletes only its preview prefix, after confirming it is still
closed. Cleanup shares the build and publication queue; rerunning an old
closed event cannot delete a reopened PR's preview.

To rebuild an existing revision, dispatch `docs.yml` from `master`. Set
`source-ref`, `version`, `version-kind`, `is-default`, `resolves-to`, and
`publish`. Use `resolves-to` only for an alias. Leave `publish` false for a
build-only check. An immutable version must still identify its original
source and package version. Inspect the build provenance and hosted page
after publishing; a successful native export alone is not publication proof.

## Support scripts

CI and release helpers are PowerShell scripts under `scripts/<name>/`, run with
`pwsh -File`. Each has a README that says what it does and who runs it, and a
`tests/` directory. The tests are plain scripts that throw on a failure, like
the others here, and plant each fault they guard against. `eng/Lint.ps1`
analyses the scripts, and the `port` job in `ci.yml` runs their tests.
[SCRIPTS.md](SCRIPTS.md) is the policy.

| Script | What it does |
| --- | --- |
| [plan-matrix](../scripts/plan-matrix/README.md) | Plans the Linux jobs from the tmux table, and checks the gate |
| [release-artifacts](../scripts/release-artifacts/README.md) | Binds a release to the packages CI tested |
| [review-dependencies](../scripts/review-dependencies/README.md) | Pins the shared packages to a disposable review build |
| [check-workflows](../scripts/check-workflows/README.md) | Checks the workflows against the plan, the release gate and the shared actions |

Run one script's tests, for example the planner's:

```console
$ pwsh -NoLogo -NoProfile -File scripts/plan-matrix/tests/PlanMatrix.Tests.ps1
```

CI runs the shared actions of
[libtmux/.github](https://github.com/libtmux/.github) for `apt-get` and the
example-width check, plus [libtmux/setup-tmux](https://github.com/libtmux/setup-tmux)
(`v0.1.0`) for tmux installations, each pinned to a full commit SHA. A change
to one of them lands there, and a workflow here moves its pin to take it.

## Running CI against any tmux

A push and a pull request run the oldest and the newest tmux release in
[`matrix.json`](../scripts/plan-matrix/matrix.json), each on both PowerShell
versions, inline inside the `build and pack PowerShell modules` job. Endpoints
on both PowerShell hosts, intermediate supported minors (`3.4`, `3.5`, `3.6`,
`3.7c`), tmux master, and consolidated refusal lanes run only when a dispatch
asks for `scope=full` (`13` jobs total; `3.7a` and `3.7b` share the `3.7a+`
capability rules and remain selectable via `scope=custom`).
[`PlanMatrix.ps1`](../scripts/plan-matrix/README.md) selects the matrix legs
from the manifest and the event. The `build and pack PowerShell modules` job
also checks that both packages import on the minimum PowerShell version (`7.4.0`).

A dispatch runs any branch against a tmux outside the table. The workflow file
has to be on the default branch before `gh workflow run` finds it. This builds
tmux 3.6b and tmux master from source and runs both on PowerShell 7.6.10:

```console
$ gh workflow run ci.yml \
    --ref my-branch \
    -f scope=custom \
    -f tmux-ref=3.6b,master \
    -f pwsh=7.6.10
```

`tmux-ref` takes versions, tags, branches and full 40-character commits from
[github.com/tmux/tmux](https://github.com/tmux/tmux), separated by commas, and
needs `scope=custom`. A name in the manifest keeps its pinned commit and build
path. Any other ref is resolved to a commit, cached by that commit, and built
from source by [libtmux/setup-tmux](https://github.com/libtmux/setup-tmux)
(`v0.1.0`). Its README documents all inputs and caching details.
`pwsh` takes versions listed in the manifest, because each needs an archive
hash, and an empty value runs both. The Linux jobs have no macOS option; the
[macOS trial](workflows/macos-trial.yml) is a separate advisory workflow.

To look at the runner, add `tmate`. The session opens for the person who
started the run, who needs an SSH key on their GitHub profile, and it needs
exactly one leg, so give `tmux-ref` one ref and `pwsh` one version.
`before-tests` opens it before the tests and `on-failure` opens it only after
a failure. The connection command is in the step log, and the step ends after
30 minutes.

```console
$ gh workflow run ci.yml \
    --ref my-branch \
    -f scope=custom \
    -f tmux-ref=3.7c \
    -f pwsh=7.4.20 \
    -f tmate=on-failure
```

The plan refuses a run that cannot happen, such as `tmux-ref` without
`scope=custom` or a session that would land on several legs, before any
runner builds anything.

## Gallery releases

The [release workflow](workflows/release.yml) publishes the two archives that
Linux CI tested. By default it calls the [CI workflow](workflows/ci.yml) at
`scope=full` on the selected `master` commit. This covers endpoints across both
PowerShell versions, non-retired intermediate minors and tmux master on `7.6.10`,
both consolidated refusal jobs, and the aggregate gate (`13` jobs). A successful
validation retains the archives, their hashes and the CI receipt for 30 days.

Each module archive carries its own `CHANGELOG.md`, and the publisher refuses
an archive without it, or one whose release notes do not link it. Before a
release, date the unreleased section of the root changelog and of each
module's changelog and open the next one;
[WRITING.md](WRITING.md#pull-requests-changelogs-and-releases) says which file
an entry goes in. `tests/Changelog.Tests.ps1` fails when a module loses its
changelog, its unreleased section, or the links to it.

Validate a release without uploading:

```console
$ gh workflow run release.yml \
    --repo libtmux/libtmux-powershell \
    --ref master \
    --field publish=false
```

To bind the release to its tag, set `RELEASE_TAG` to the existing annotated
`v0.1.N` tag. The tag must point at the commit being released, which is the
`master` commit the workflow runs from:

```console
$ gh workflow run release.yml \
    --repo libtmux/libtmux-powershell \
    --ref master \
    --field release_tag="$RELEASE_TAG" \
    --field publish=false
```

Open the completed validation on GitHub and copy the numeric artifact ID
from the `gallery-release-<run-id>` download link. Set
`VALIDATION_ARTIFACT_ID` to that ID. Supply it with the annotated tag to
publish the same archive bytes, even if `master` has advanced:

```console
$ gh workflow run release.yml \
    --repo libtmux/libtmux-powershell \
    --ref master \
    --field validation_artifact_id="$VALIDATION_ARTIFACT_ID" \
    --field release_tag="$RELEASE_TAG" \
    --field publish=true
```

Use `publish=false` with the same inputs to check the retained archives. The
artifact must come from a successful full release validation with upload
skipped. The tag must match its source and package version. An expired or
replaced artifact fails validation. Omitting the artifact ID starts a fresh
full validation at the dispatch commit.

The workflow uploads `LibTmux`, checks its public payload, then uploads
`LibTmux.Workspace`. Only this step receives the repository Actions secret
`PSGALLERY_API_KEY`. If publication stops partway, check the receipt and
dispatch the workflow again with the same artifact ID and tag. It checks the
payload of any existing package and uploads the missing package.

The publisher's local entrypoint is `eng/Publish.ps1`; omitting `-Publish`
validates an artifact directory without network access or credentials.
After publication, `tests/ResourceInstall.Tests.ps1 -Gallery` verifies
Workspace-only installation from PSGallery and executes installed examples.

## Checks

For repository changes, review the complete diff, check relative Markdown
links and symlink targets, and confirm that ignore rules leave source and
shared configuration visible to Git.

Check unstaged changes for whitespace errors:

```console
$ git diff --check
```

Check staged changes before committing:

```console
$ git diff --cached --check
```

As executable checks are added, measure the whole command, including startup
and setup. Libraries should aim for the stretch budgets.

| Loop | Budget | Stretch | Scope |
| --- | --- | --- | --- |
| Inner | Under 5 seconds | Under 2 seconds | Tests for the changed code |
| Mid | Under 30 seconds | Under 10 seconds | Unit suites, lint, generated-file checks |
| Outer | Under 5 minutes | Under 60 seconds | Type checks, builds, integration suites, full matrices |

Run the inner loop after each edit, the mid loop after each change and before
handoff, and the outer loop before a code commit or pull request.

The complete installed `Product` suite has a 70-second outer budget.
`Documentation` keeps its 60-second budget. Individual test processes keep
their existing deadlines.

Keep network access, installs, production builds, browsers, sleeps, and broad
corpus scans out of the inner and mid loops. Treat a timeout or wait over one
second as a structural bug: investigate the cause and use events or
subscriptions instead of sleeps. Tag slow tests with a one-line reason and
put them in the outer loop. Fix an over-budget loop before adding tests; do
not raise its budget.

Benchmarks are separate: keep a run below ten minutes and a full sweep below
one hour. Reduce the workload when necessary.

## Testing tmux behavior

Verify tmux behavior against a real server. Use
focused unit tests for code that does not need tmux. Add regression tests for
verified defects, not tests that merely repeat implementation details.

Each test or probe must own an isolated socket and temporary directory with a
`libtmux-powershell-` prefix. Address that socket explicitly with `-S` or `-L`,
clear inherited `TMUX` and `TMUX_PANE` for child commands, and clean up only
the server and files created by that run, including on failure. Never use the
default tmux server or sweep another port's temporary files. The suites run in
the [test sandbox](#test-sandbox), which takes the same variables, and
`LIBTMUX_SOCKET*`, out of every test process.

Record the actual tmux version when behavior depends on it. A passing subset
does not establish support for an entire version range.

See [macOS CI](MACOS_CI.md) for host differences that affect tests.

The supported matrix starts at tmux 3.3a. The version check suite also runs on
releases below it, where it asserts refusal with no effects. Run it against
the tmux first on `PATH`:

```console
$ pwsh -NoLogo -NoProfile -File eng/Test.ps1 \
    -Suite VersionCheck \
    -PackageRoot "$PACKAGE_ROOT"
```

## Test sandbox

A tmux command that names no socket goes to the server an inherited `TMUX`
names, and otherwise to the default socket under `TMUX_TMPDIR`. A suite started
from a tmux pane, or from a shell that exports `LIBTMUX_SOCKET` or
`LIBTMUX_SOCKET_PATH`, would hand those to any test that builds a handle
without a socket. [tests/support/Sandbox.ps1](../tests/support/Sandbox.ps1)
closes that route:

- `Enter-TestSandbox` removes `TMUX`, `TMUX_PANE` and every `LIBTMUX_SOCKET*`
  variable, then points `TMUX_TMPDIR` at a new owner-only `lt-ps-` directory
  under `TMPDIR`, or under `/tmp` when `TMPDIR` is too long for a socket path.
  A process that joins a sandbox refuses it unless the directory is a plain
  one that its user owns and nobody else can enter. A setgid bit inherited
  from `TMPDIR` is allowed; a group or other permission bit is not.
- `eng/Test.ps1` enters first and its children join that sandbox. A script run
  directly enters when it loads `tests/support/OwnedTmux.ps1`; a script that
  builds a handle without loading the fixture calls `Enter-TestSandbox` itself.
- `New-OwnedTmuxFixture` refuses to start in a process that still holds a
  variable the sandbox removes.
- At the end of a run, the process that made the directory scans the whole
  tree for a `tmux-<uid>/default` and for a server that answers on any socket,
  such as a `-S` path a test chose inside it. It stops each server with
  `tmux -S <path> kill-server`, checks for up to three seconds that nothing
  answers any more, and fails the run, naming what it found, even when every
  test passed. The stop uses the `tmux` that was first on `PATH` when the
  directory was made. `eng/Test.ps1` scans again for up to three seconds before
  it fails on a server that is on its way out, and fails the run on a server
  that appears after the scan. The directory is removed only when no server
  answers; otherwise it is kept and the message says so. A `tmux-<uid>` or
  `default` that is a link is reported, no link is ever followed, and a socket
  file that nothing answers on is left to the removal.

Messages name variables and never their values, because a `TMUX` value names
a server; the one message that names a kept directory gives its last component,
`lt-ps-` and eight hex digits, and not its path. The directory is capped at 40
bytes, so that `tmux-<uid>/<name>` fits the 104 bytes a unix socket address
holds on macOS; a `TMPDIR` too long for that sends the sandbox to `/tmp`.

The stop at the end cannot run in a process that is killed. A run ended by
SIGTERM or SIGKILL leaves its `lt-ps-` directory, and any server in it, under
`TMPDIR` or `/tmp`. Stop such a server with `tmux -S <path> kill-server` and
remove the directory. Ctrl-C runs the stop.

A handle that names no socket passes tmux none, so a REPL session or a script
of your own, started by hand outside the sandbox, reaches the server `TMUX`
names, otherwise your default one. Start it with a socket of your own, for
example `LIBTMUX_SOCKET=libtmux-dev pwsh`. The `Socket` suite runs
`tests/Socket.Tests.ps1` against the recording tmux to show which flag a handle
passes for each variable, parameter and `TMUX`.

The `Sandbox` suite runs `tests/Sandbox.Tests.ps1` against a recording tmux,
[tests/support/RecordingTmux](../tests/support/RecordingTmux/Program.cs), a small
.NET program the suites build once, which keeps argument lists and variable
names and nothing else. It plants a dirty environment and a default socket, and
runs a copy of `eng/Test.ps1` against a stub suite, to show that each check can
fail:

```console
$ pwsh -NoLogo -NoProfile -File eng/Test.ps1 \
    -Suite Sandbox \
    -PackageRoot artifacts/local-build
```

## Pull requests

Keep one subject per pull request and one logical change per commit. Review
the complete diff, preserve unrelated work, and stage explicit paths.

Describe the concrete problem and resulting behavior. Report the commands
run, their elapsed times, and what passed, failed, or was skipped. Include
measured evidence for performance claims and migration guidance for
incompatible behavior. Follow [WRITING.md](WRITING.md) for commit messages.

Do not claim a package, supported platform, or public API until it exists and
has been verified. Publishing packages, releases, or tags requires a release
request; scaffold work does not establish a release process.

## Repository metadata

[repository.json](repository.json) records the description, visibility,
default branch, topics, and labels for both repositories.

- `origin` is the public organization repository,
  [libtmux/libtmux-powershell](https://github.com/libtmux/libtmux-powershell).
- `tony` is the private, independent personal repository,
  [tony/libtmux-powershell](https://github.com/tony/libtmux-powershell).

Both repositories use `master` as their default branch. The top-level `labels`
list applies to both. `labels_by_remote.origin` lists the additional issue
triage labels for the public repository.

Apply settings manually through the GitHub CLI or API and verify them on the
intended remote.
