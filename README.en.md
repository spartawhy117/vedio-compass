# Video Compass

[中文](./README.md) | [English](./README.en.md)

A Windows-first tool for scanning and batch-compressing video libraries.

After extracting the zip, run `start.cmd` and manage everything from the current folder:

- create scan tasks
- resume existing compression tasks
- clean interrupted leftovers
- run environment checks

## Highlights

- Single entry: no need to launch multiple `.ps1` files manually
- Task-based: scan results are stored under `tasks/`
- Recoverable: interrupted jobs can be resumed
- Multiple encoders: `qsv` / `nvenc` / `amf` / `cpu`
- Lightweight TUI: a batch status bar on top with one live progress row per parallel worker (5% steps)
- Press `q` to interrupt: stops compression, cleans up, and returns straight to the main menu

## Requirements

- Windows
- PowerShell 5.1 or PowerShell 7+
- `ffmpeg.exe`
- `ffprobe.exe`

The tool looks for `ffmpeg.exe` and `ffprobe.exe` in `PATH` first.

To verify your environment:

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File .\app\commands\check-video-compass-env.ps1
```

## Quick Start

### 1. Launch

Double-click:

```text
start.cmd
```

Or run manually:

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File .\video-compass.ps1
```

### 2. Choose an action

The main menu includes:

1. Start a new task
2. Manage existing tasks
3. Clean and recover
4. Environment check
5. Exit

### 3. Create a task

The scan flow asks for:

- source folder
- scan bitrate threshold
- target bitrate

After scanning, a task folder will be created, for example:

```text
tasks/<folder>__scan-4500__target-3500/
  task.json
  summary.txt
  history.log
```

### 4. Resume compression

From the task list, you can:

- view the summary
- resume pending items
- reset interrupted states
- clean temp files and parallel state files
- delete a task folder

Compression runs in a lightweight TUI: a batch status bar on top (remaining time,
completed count, estimated savings), and one fixed progress row per parallel worker
(file name + percentage, updated every 5%).

Press `q` during compression to interrupt cleanly: it stops ffmpeg, removes partial
outputs and parallel state files, resets unfinished items back to pending, and returns
straight to the main menu.

## Interrupt Handling

Compression runs in a dedicated execution process with a watchdog.

If the script is closed during compression, the tool will try to:

- stop the related `ffmpeg`
- remove leftover temp output
- move the task back into a resumable state

Pressing `q` during compression is the recommended way to stop: it cleans up and returns
to the main menu. If you close the window directly, the watchdog and the recovery scan on
the next launch still act as a fallback.

On the next launch, it will also run recovery again for:

- `processing -> pending`
- leftover `.codex-temp-*`
- leftover `.parallel-progress-*` / `.parallel-result-*`
- leftover `.watchdog-*` directories (the in-use watchdog context is skipped)
- leftover `ffmpeg` / worker processes

## Directory Layout

The main user-facing structure is:

```text
video-compass/
  start.cmd
  video-compass.ps1
  VERSION
  tasks/
  app/
  README.md
  README.en.md
```

Notes:

- `VERSION`: the single source of truth for the version number, read by both the menu title and the packaging script
- `tasks/`: task data
- `app/`: internal scripts
- `app/core/`: shared logic
- `app/commands/`: feature commands
- `app/runtime/`: execution session and watchdog

## Task Files

Each task folder contains:

- `task.json`: task state
- `summary.txt`: task summary
- `history.log`: processing history

## Build and Release

The version number has a single source of truth: the `VERSION` file in the repository root.
The menu title reads it directly, and the packaging script uses it to name artifacts.

To build a release, run from the repository root:

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File .\build\package.ps1
```

Artifacts are written to `release/`:

```text
release/
  video-compass-<version>/
  video-compass-<version>.zip
```

The script verifies the package and aborts at the first failure:

- every manifest entry exists (fixed root files + all `.ps1` under `app/`)
- any non-`.ps1` file under `app/` is a hard error, so stray files never ship
- every `.ps1` to be shipped is parsed for syntax errors first
- staged files match the source by both file set and SHA256
- every archive entry matches the matching source file by SHA256

Options:

| Option | Purpose |
| --- | --- |
| `-Version 6.2` | Override the version for this run (does not modify `VERSION`; warns on mismatch) |
| `-OutputDirectory build\out` | Write elsewhere; defaults to `release` |
| `-Force` | Allow overwriting an existing package with the same name |
| `-SkipArchive` | Produce the folder only, no zip |
| `-SkipSyntaxCheck` | Skip the syntax pre-flight |

Notes:

- Archive entry timestamps are fixed, so rebuilding the same source yields a byte-identical zip that can be checked with `Get-FileHash`
- The script never creates tags; it only prints the suggested `git tag` / `git push` commands
- `release/` is gitignored, so artifacts stay out of the repository; tags and `VERSION` define a release

## Notes

- Windows only
- No cross-platform support promise for now
- `e2e/` is for development validation only and is not included in the final release package
