# macos-trial

Records and reports one leg of the advisory
[macOS trial](../../.github/workflows/macos-trial.yml). `MacosTrial.ps1` has two
actions.

`provenance` runs after the leg installs PowerShell and builds tmux with
[`libtmux/setup-tmux`](https://github.com/libtmux/setup-tmux), and exits 1 unless:

- the first `tmux` on `PATH` is the binary reported by the action, and its
  reported version and source commit match the trial pins
- the core checkout is at the pinned revision and `core-dependencies.json`
  names the expected core package version
- `package-evidence.json` lists exactly `LibTmux.<version>.nupkg` and
  `LibTmux.Workspace.<version>.nupkg` for its own version, and each file has
  the SHA-256 the evidence records, checked with
  [verify-package](../verify-package/README.md).

The workflow checks both binaries with `lipo -archs`. The command writes their
digests, the tmux version and commit, the action's install mode and cache key,
and the package evidence to `-Output`.

`report` runs after the suites, which the trial does not let fail the job. It
writes a one-line JSON record of the leg's suite outcomes to `-Output`, appends
a table to the job summary file, and prints a `::warning::` annotation when a
suite did not succeed.

```console
$ pwsh -NoLogo -NoProfile -File \
    scripts/macos-trial/MacosTrial.ps1 \
    report \
    -Runner macos-15 \
    -Powershell 7.4.20 \
    -Tmux 3.3a \
    -Output build/macos-cell.json \
    -VersionCheck success \
    -Features success \
    -Product failure \
    -Documentation success
```

## Tests

```console
$ pwsh -NoLogo -NoProfile -File \
    scripts/macos-trial/tests/MacosTrial.Tests.ps1
```

The test runs both commands. It checks the package digests and file list, the
core revision and dependency version, the tmux binary, version and commit, and
the suite report and warning.
