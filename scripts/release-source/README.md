# release-source

Resolves the commit a Gallery release publishes and checks the release tag
against it before the release downloads any package. The
[release workflow](../../.github/workflows/release.yml) runs it on `master`.

`ReleaseSource.ps1 -Commit` takes the commit of the run and an optional tag.
For a retained validation, `-FromTag` takes an annotated tag and returns its
commit. The artifact verifier checks that the original run tested this commit.
The script
appends `commit=<sha>` to the `GITHUB_OUTPUT` file, and exits 1 with the reason
when:

- the tag is not named `v0.1.N` or `v0.1.0-alphaN`;
- the tag is missing or lightweight, because a release tag is annotated;
- with `-Commit`, the tag points at a different commit;
- the commit is not a full lowercase SHA.

```console
$ pwsh -NoLogo -NoProfile -File \
    scripts/release-source/ReleaseSource.ps1 \
    -Tag v0.1.2 \
    -Commit "$(git rev-parse HEAD)" \
    -GithubOutput "$(mktemp)"
```

## Tests

```console
$ pwsh -NoLogo -NoProfile -File \
    scripts/release-source/tests/ReleaseSource.Tests.ps1
```

The test builds a repository with an annotated tag, a lightweight tag and a
tag at an older commit. It accepts the annotated tag and refuses each other tag,
a malformed name and a short commit with the reason named, then runs the command
line and reads `commit=` from the output file.
