# Repeat the installed suites

The [macOS stress workflow](../../.github/workflows/macos-stress.yml) runs
on manual dispatch. The macOS arm64 job and the Ubuntu control repeat the
same suites on tmux 3.7c and PowerShell 7.4.20. Each job uploads the suite
receipts and a CSV and appends the failure counts to its summary.

Run the same script in a checkout with built module packages. Use a fresh
receipt directory and keep other runs of `eng/Test.ps1` out of the checkout
while it collects their receipts. Omit `-Suites` to run every individual suite.

```console
$ pwsh -NoLogo -NoProfile -File scripts/macos-stress/MacosStress.ps1 repeat \
    -PackageRoot artifacts/local-build \
    -Repeat 2 \
    -Suites 'Fixture Attachment' \
    -Receipts build/stress-receipts
```

Report the saved receipts:

```console
$ pwsh -NoLogo -NoProfile -File scripts/macos-stress/MacosStress.ps1 report \
    -Receipts build/stress-receipts \
    -Csv build/stress.csv \
    -Label 'Local run'
```

Tests that fail are counted and repetition continues. A missing receipt fails
the collection step. The report records runs, failures, timeouts, and median
and maximum elapsed seconds for each test and its argument variant.

```console
$ pwsh -NoLogo -NoProfile -File scripts/macos-stress/tests/MacosStress.Tests.ps1
```
