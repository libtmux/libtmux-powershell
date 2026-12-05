# Agent instructions

Follow the existing project conventions and keep changes scoped to the
requested work.

## Change discipline

- Check the current branch, working tree, and relevant source before editing.
  Preserve unrelated changes and stage explicit paths.
- Make the smallest coherent change that solves the verified problem. Keep
  unrelated cleanup out of it.
- Reuse an existing file, helper, API, or test before adding a new one.
- Keep new types and members internal until an external caller needs them.
- Add files for distinct responsibilities or independent reuse, not one-line
  re-exports or single-use wrappers.
- Follow language-native conventions. Sibling ports are references for
  behavior; their tooling and package layouts do not automatically apply here.
- Add tests for critical behavior. Show that a regression test fails for the
  intended reason before relying on its passing result.
- Verify claims against the checked-out source and the commands actually run.
  Report what passed, failed, or was skipped; a skipped check is not a pass.
- Prefer `rg`, `ag`, and `fd` for discovery. Use `jq` for JSON.

## Which policy applies

- Design, planning, and pull request review decisions: [REVIEW.md](REVIEW.md)
- Setup, testing, tmux isolation, and pull requests:
  [CONTRIBUTING.md](.github/CONTRIBUTING.md).
- Documentation, user-facing text, comments, commit messages, changelogs (the
  root file and the one in each module), and any code
  example (example scripts, help examples, Markdown code blocks):
  [WRITING.md](.github/WRITING.md), and its
  [Examples](.github/WRITING.md#examples) section for code a reader sees.
- Support scripts: what may stay, their language, layout and checks:
  [SCRIPTS.md](.github/SCRIPTS.md). Each lives in `scripts/<name>/` with a
  README and tests, runs with `pwsh -File`, and is analysed by `eng/Lint.ps1`.

Each guide is the single home for its subject. `CLAUDE.md` is a relative
symlink to this file; keep the instructions here.
