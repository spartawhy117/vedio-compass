# Video Compass

[中文](./README.md) | [English](./README.en.md)

A Windows tool for scanning and batch-compressing video libraries. Extract the zip and run `start.cmd`.

## Highlights

- Single entry: one `start.cmd` covers everything
- Task-based: scan results live in `tasks/`, interrupted jobs can resume
- Multiple encoders: `qsv` / `nvenc` / `amf` / `cpu`, hardware first
- Lightweight TUI: overall progress, completed count, remaining time, live speed and saved space on top, one row per parallel slot
- Press `q` to interrupt: stops, cleans up and returns to the menu

## Requirements

Windows + PowerShell 5.1 or 7+, with `ffmpeg.exe` / `ffprobe.exe` on `PATH`.

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File .\app\commands\check-video-compass-env.ps1
```

## Quick Start

Run `start.cmd` (or `pwsh -File .\video-compass.ps1`) to open the menu:

1. Start a new task - asks for source folder, scan threshold bitrate, target bitrate
2. Manage existing tasks - view summary, resume compression, clean and recover, delete task
3. Clean and recover
4. Environment check

Scanning creates `tasks/<folder>__scan-4500__target-3500/` containing `task.json`, `summary.txt` and `history.log`.

During compression the top bar shows overall progress, completed count, processed duration, remaining time, speed and saved space; each parallel slot gets one row (file name + percentage + speed). Log lines always read "name + bitrate change + duration" on start and "name + size change + elapsed" on finish.

## Encoders and Preset Choices

| Encoder | Hardware | Preset | Why this preset |
| --- | --- | --- | --- |
| `qsv` | Intel iGPU | `veryfast` + iGPU decode | 188 fps, 1.43x faster than `medium`; decoding on the iGPU adds another 8.8% |
| `nvenc` | NVIDIA | `p5` | Measured sweet spot on real footage: 4.8% smaller than p3; p7 doubles the time for nothing; p1 overshoots the target bitrate by 12% |
| `amf` | AMD | `quality speed` | AMF's fastest tier |
| `cpu` | CPU | x265 `fast` | 109 fps, 1.24x faster than `medium`; fallback when no hardware encoder exists |

Measured on this machine (1080p30 to 3500 kbps, i7-12700 + UHD 770 + RTX 2060): `qsv` about 6.9x realtime at 0.8 cores, `nvenc` about 10x realtime, `cpu` about 3.6x realtime at 11.6 cores.

**Parallel jobs**: 2 jobs are only about 1.4x faster than one (a single hardware encoder engine is shared), but the CPU stays mostly free, so 2 is still recommended.

**Shared conventions**: target bitrate comes from the task (3500 kbps by default); audio `aac 320k` / 48000 Hz; `-fps_mode cfr`; `-sn` drops subtitles; no `-maxrate` / `-bufsize`, so complex scenes slightly exceed the target.

iGPU decoding is enabled only for `h264` / `hevc` / `vp9` / `av1` / `mpeg2video`; other codecs fall back to software automatically, and a failed hardware decode retries once in software. Add `-NoHardwareDecode` to force software decoding.

> Presets come from measurements: speed is ffmpeg's own timer (median of 2 runs), quality is SSIM against the source. Synthetic material is insensitive to tiers (NVENC p1-p7 stay within 0.0005 SSIM), so tiers were picked from real movie footage.

## Interrupt Handling

Compression runs in a separate process with a watchdog. Pressing `q` is the recommended way to stop (it cleans up and returns to the menu); closing the window falls back to the watchdog and the recovery scan on next launch.

The recovery scan handles `processing -> pending`, leftover `.codex-temp-*` / `.parallel-progress-*` / `.parallel-result-*` / `.watchdog-*`, plus leftover `ffmpeg` and worker processes.

## Layout

```text
video-compass/
  start.cmd          entry point
  video-compass.ps1  main menu
  VERSION            single source of the version
  tasks/             task data
  app/core/          shared logic
  app/commands/      commands
  app/runtime/       execution session and watchdog
```

## Build and Release

The version comes from `VERSION`. To build a release:

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File .\build\package.ps1
```

Artifacts go to `release/video-compass-<version>/` plus a zip of the same name. The script verifies the manifest, rejects non-`.ps1` files under `app/`, parses every script, and checks SHA256 for both the staging folder and archive entries - it aborts on the first failure. Options: `-Version` / `-OutputDirectory` / `-Force` / `-SkipArchive`. Archive timestamps are fixed, so rebuilding the same source yields a byte-identical zip.

## Notes

- Windows only
- `e2e/` is for development only and is not shipped
