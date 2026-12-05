# macOS CI

What a test needs so it passes on macOS as well as Linux.

## Waiting

- **Wait for the event.** Subscribe, act, then wait for the
  notification, `wait-for` channel, hook, or pane output the action causes.
  Keep the timeout as a hang guard on a wait that returns on its event.
- **Observe the change before reading.** tmux renames windows,
  starts pane processes and draws output after the command returns. Name
  windows yourself unless the name is what the test checks.
- **Wait for the shell before typing.** Keys typed before the shell is ready
  are echoed back, and a text wait can match a command that never ran.
- **Read control-mode output all the time.** tmux stops reading panes when its
  only attached client is a control client nobody reads.

## Paths and sockets

- **Compare physical paths.** tmux reports `/private/tmp/...` for `/tmp/...`.
  Resolve the expected path before comparing.
- **Keep socket paths short.** A socket path must fit in 104 bytes, and the
  macOS temporary directory is long. Put sockets under a short directory.
- **Watch for a socket with kqueue.** .NET's FSEvents-based watcher misses
  socket creation. A kqueue `NOTE_WRITE` watch on the directory signals it.

## Shells and processes

- **`/bin/sh` can appear as `bash`.** Pin the pane's shell and use portable
  shell syntax.
- **No `/proc`, no `/bin/false`.** Use `ps` or tmux formats, and `false` from
  `PATH`.
- **Reap before signalling a process group.** `killpg` fails with EPERM when
  every member has exited but has not been reaped.
- **Stay well under 511 terminals.** Past that, tmux reports
  `fork failed: Device not configured`. Kill every server a test starts.
- **Keep typed input under 1 KB.** Longer input is dropped. Send long text
  through a file or a paste buffer.
- **Read a pane until its process exits.** On macOS a process cannot finish
  exiting while its terminal output is unread.
- **Don't wait on a reverse lookup.** Resolving `127.0.0.1` to a name can
  outlast a test's wait on the hosted runner. Python's `HTTPServer`, and so
  `python3 -m http.server`, does it on bind; use `socketserver.TCPServer`.

## Building tmux

The trial and stress workflows build pinned tmux commits with
[libtmux/setup-tmux](https://github.com/libtmux/setup-tmux). The macOS jobs
verify binary architecture. The trial records the tmux source commit and
package digests.

## Reproducing on Linux

- Slow runner: pin the test to one CPU beside busy loops, or put a `tmux`
  wrapper that sleeps first on `PATH`.
- Physical paths: point the test's temporary directory at a symlink.
- `/bin/sh` as bash: `set -g default-shell /bin/sh` and
  `set -g default-command "/bin/bash -i"`.
- Long socket paths: set `TMPDIR` to a deep directory.

## In this repository

- `tests/support/OwnedTmux.ps1` holds the owned tmux fixture,
  `Resolve-PhysicalDirectory` and `Wait-OwnedTmuxSocketReady`.
- Set `LIBTMUX_POWERSHELL_TEST_ROOT` to a short symlink to reproduce the
  physical-path failures with the fixture.
- The [macOS trial](workflows/macos-trial.yml) reports suite failures as
  advisory results. The [stress workflow](workflows/macos-stress.yml) repeats
  suites on manual dispatch and reports each test's failures.
