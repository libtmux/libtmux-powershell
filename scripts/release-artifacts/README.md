# release-artifacts

Binds a Gallery release to the packages that CI tested. The release workflow
calls [`ci.yml`](../../.github/workflows/ci.yml) at scope `full`, then runs
`ReleaseArtifacts.ps1` to read that run from the GitHub API and write a receipt.
Only [`release.yml`](../../.github/workflows/release.yml) runs it, with
`GH_TOKEN`.

It refuses unless all of these hold:

- The run is this repository's `release.yml` run on `master`, started by a
  dispatch, still in progress, at the commit being released.
- Every job of the full-scope CI, named `ci / <job>`, completed successfully in
  this attempt at that commit, and the one `gallery` job is still running. The
  required names come from [`matrix.json`](../plan-matrix/matrix.json) through
  the planner, so a run that covered only the edges cannot pass.
- Exactly one unexpired `port-package` artifact exists, with a SHA-256 digest,
  and it was uploaded by this run at that commit.

On success it writes the receipt, which names the artifact and the jobs, and
appends `artifact_id` to the `GITHUB_OUTPUT` file for the download step.

## Reuse a completed validation

Use `-ValidationArtifactId` to identify the approved `gallery-release-<run-id>`
archive and `-SourceCommit` for the commit resolved from the release tag. The
verifier looks up the artifact's run, reads the matrix at the tested commit,
and checks the full CI and upload steps of the latest attempt. A rerun requires
approval of its own archive ID, even if the earlier archive remains available.

Pass `-GithubOutput` to record `artifact_id` and `run_id` for a digest-checked
download. Call again with the same artifact ID and `-PackageRoot` set to the
download folder. This compares the included provenance receipt with the
completed jobs. The retained receipt identifies the original `port-package`
after it expires. `eng/Publish.ps1` verifies the package hashes and metadata
before publication.

## Tests

```console
$ pwsh -NoLogo -NoProfile -File \
    scripts/release-artifacts/tests/ReleaseArtifacts.Tests.ps1
```

The test accepts trusted current and retained validations, then changes the
run, jobs, artifacts, or archived provenance and expects each change refused.
