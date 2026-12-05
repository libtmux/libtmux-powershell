# Code and architecture review

Posture: `experimental` (pre-1.0 PowerShell 7.4+ binary cmdlet modules for
`tmux`; align observable semantics, capability claims, error categories, and
target resolution with the libtmux ports documented at
[libtmux.org](https://libtmux.org) and `libtmux-dotnet` while expressing
cmdlets in native PowerShell parameter sets, pipeline contracts, and strongly
typed output objects).

[Posture](https://github.com/libtmux/.github/blob/HEAD/CONTRIBUTING.md#posture)
defines `experimental`, `stable` and `private`.

Review the complete change against `<base>`, including untracked files. Report
all findings in one pass without editing files. Keep total Markdown links in
this file at `64` or fewer and do not add symbolic links. See
[WRITING.md](.github/WRITING.md) and
[AI_POLICY.md](https://github.com/libtmux/.github/blob/HEAD/AI_POLICY.md).

## 1. Layer ownership

| Layer | Paths | Owns | Must not own |
| --- | --- | --- | --- |
| Core cmdlet assembly and module (`LibTmux`) | `src/LibTmux.PowerShell/*.cs`, `src/LibTmux.PowerShell/LibTmux.PowerShell.csproj`, `module/LibTmux/{LibTmux.psd1,LibTmux.psm1,LibTmux.Format.ps1xml,AssemblyGuard.ps1}`, `module/LibTmux/en-US/LibTmux.PowerShell.dll-Help.xml` | C# `PSCmdlet` adapters (`*-TmuxServer`, `*-TmuxSession`, `*-TmuxWindow`, `*-TmuxPane`, `*-TmuxControl`, `*-TmuxQuery`, `Watch-TmuxEvent`, `Wait-Tmux*`), parameter sets, pipeline binding, `StopProcessing()` cancellation, formatting views, and MAML help | Re-implementing wire framing, control-mode parsers, or query planners owned by `libtmux-dotnet`, or parsing `tmuxp` workspace documents |
| Workspace cmdlet assembly and module (`LibTmux.Workspace`) | `src/LibTmux.Workspace.PowerShell/*.cs`, `src/LibTmux.Workspace.PowerShell/LibTmux.Workspace.PowerShell.csproj`, `module/LibTmux.Workspace/{LibTmux.Workspace.psd1,LibTmux.Workspace.psm1,LibTmux.Workspace.Format.ps1xml}`, `module/LibTmux.Workspace/en-US/LibTmux.Workspace.PowerShell.dll-Help.xml` | Workspace discovery, YAML/JSON conversion, validation, planning, and application cmdlets (`*-TmuxWorkspace*`) layered over `LibTmux` and `libtmux-dotnet` workspace packages | Spawning raw `tmux` subprocesses or duplicating core session/window/pane cmdlet logic |
| Shared .NET package pins | `Directory.Packages.props`, `src/LibTmux.PowerShell/packages.lock.json`, `src/LibTmux.Workspace.PowerShell/packages.lock.json` | Exact `LibTmux` NuGet dependency versions and locked restore hashes | Unreviewed floating ranges or drifted lockfiles |
| Build, packaging, tests, and scripts | `eng/`, `tests/`, `tests/support/`, `examples/`, `benchmarks/`, `scripts/` | Offline builds, `PSResourceGet` packaging, `lt-ps-` sandboxed `tmux` suites, guide/README verifiers, and `PSScriptAnalyzer`-clean PowerShell tooling | Touching the default `tmux` server, starting Python inside GitHub workflows, or keeping comparison oracles |

### Changing the map

Do not `BLOCK` against `<base>:REVIEW.md`'s prior owner row when a pull request
migrates an invariant cleanly to a single owner, updates cmdlets, MAML help,
tests, and `REVIEW.md` in the same diff, and states the old and new owner in
the pull request description. When a defect belongs in the shared .NET runtime
(`libtmux-dotnet`) rather than a cmdlet adapter, fix or cite the upstream owner
instead of duplicating wire logic in `src/`. Before blocking on placement,
state the strongest case that the change is a valid cmdlet boundary adapter or
ownership transfer and explain why that case fails.

### Rejected here

- **Untyped `PSObject` bags, text-scraped output, or stale Python rules**:
  Declare `[Cmdlet]` / `[CmdletBinding()]` parameter sets, `[OutputType(...)]`
  attributes, singular `Tmux` nouns, and strongly typed `LibTmux.*` pipeline
  outputs formatted via `*.Format.ps1xml`. Never export aliases that shadow
  `tmux`, and keep `## Python typing` instructions out of repository guides.
- **Swallowed exceptions, wrong error stream, or analyzer suppressions**:
  Distinguish per-item `WriteError` (`ErrorRecord` with category and target)
  from pipeline-halting `ThrowTerminatingError`, wire `StopProcessing()` into
  `CancellationToken` cancellation on blocking cmdlets, and fix C# compiler or
  `PSScriptAnalyzer` findings at their cause rather than suppressing them.
- **Fixed `Start-Sleep` polling or unsandboxed `tmux` access**: Require
  `Enter-TestSandbox` (`tests/support/Sandbox.ps1`, `lt-ps-` directories capped
  at 40 bytes with `TMUX`, `TMUX_PANE`, and `LIBTMUX_SOCKET*` cleared) and
  `New-OwnedTmuxFixture` (`-f /dev/null`), wait on control events, channels, or
  pane readiness instead of sleeping, and verify daemon reaping on exit.
- **Unverified capability claims**: Root `README.md`, `src/*/README.md`,
  `docs/reference/` cmdlet pages, and [capabilities.json](capabilities.json)
  must claim only cmdlets and `tmux` capabilities implemented and tested in
  this repository.
- **Lower-layer format leaks**: `src/LibTmux.PowerShell/` must not parse
  workspace YAML/JSON, branch on test-runner environment variables, or expose
  test-only parameters on public cmdlets.

## 2. Interoperability and runtime checks

1. **Rule, owner, and siblings**: Derive the invariant from `<base>` before
   trusting the diff's framing. Trace to the owning cmdlet or `libtmux-dotnet`
   call and check sibling cmdlets and parameter sets (by-object pipeline input
   vs `-Server` / `-Session` / `-Target` parameters, single invocations vs
   `Invoke-TmuxChain`, and `LibTmux` vs `LibTmux.Workspace`).
2. **Control-mode and subprocess lifecycle**: Check `Connect-TmuxControl` /
   `Disconnect-TmuxControl` lifetime, `Watch-TmuxEvent` and `Wait-Tmux*`
   cancellation via `StopProcessing()`, daemon cleanup on pipeline stop or
   consumer failure, and partial multi-step failure reporting.
3. **Clean-room specification discipline**: Derive cmdlet contracts and
   workspace fixtures from `tmux(1)` documentation, black-box `tmux -C` runs,
   and permissive (`MIT`, `ISC`, `BSD`, `Apache-2.0`) workspace specifications.

## 3. Regression baseline and decision

- **Baseline selection (for bug fixes and behavioral changes)**: Reproduce the
  failure on `<base>` before the fix. When a follow-up commit fixes a defect
  introduced earlier in the same open pull request that did not exist on
  `<base>`, cite `<pre_fix_head>` and prove the regression test fails there.
- **Test bite and real owners**: Exercise packaged modules through `eng/Test.ps1`
  against a real sandboxed `tmux` server (or `RecordingTmux` where command
  framing is the explicit subject). Confirm that reverting `src/` and `module/`
  while keeping `tests/` at `HEAD`, rebuilding, and repackaging makes the
  regression test fail for the expected reason.
- **Decision**: Emit `BLOCK` or `NO FINDINGS` (plus optional non-blocking
  `NOTE` items). Every `BLOCK` must cite the file and invariant or failing
  input, and state a concrete test, command, or code observation that would
  prove the finding wrong.

## 4. Verdict

These rules decide which findings block.

- **Base run**: A finding that code misbehaves shows its check run on `<base>`
  and on the change, with one line of output from each.
- **Existing and separate**: Behavior `<base>` already has does not block.
  Report it as a `NOTE`, unless the change adds a promise the behavior breaks;
  then the broken promise is the finding.
- **Unverified**: A gate nobody ran is unverified. Name the command that would
  run it. It holds the merge until someone runs it, and it does not make the
  verdict `BLOCK`.
- **Behavior defects**: A behavior defect blocks when a caller can reach it in
  a supported environment, or when it breaks a promise in the pull request
  description, a docstring, help text or the changelog. Otherwise it is a
  `NOTE`.
- **Checks and claims**: A weakened check, a rule written in a second place and
  a behavior claimed as tested with no test that bites block whether or not a
  caller reaches them.
