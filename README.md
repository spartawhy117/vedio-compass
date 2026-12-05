# Video Compass

[中文](./README.md) | [English](./README.en.md)

Windows 上的视频库扫描与批量压缩工具。解压后双击 `start.cmd` 即可用。

## 特点

- 单入口：一个 `start.cmd` 覆盖全部操作
- 任务化：扫描结果写入 `tasks/`，中断后可续跑
- 多编码器：`qsv` / `nvenc` / `amf` / `cpu`，优先走硬件编码
- 轻量 TUI：顶部显示总进度、完成数、剩余时间、实时速度、已省空间，每路一行进度
- 按 `q` 中断：停止并清理后直接回主菜单

## 环境要求

Windows + PowerShell 5.1 或 7+，需要 `ffmpeg.exe` / `ffprobe.exe` 在 `PATH` 中。

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File .\app\commands\check-video-compass-env.ps1
```

## 快速开始

双击 `start.cmd`（或 `pwsh -File .\video-compass.ps1`）进入菜单：

1. 开始新任务 —— 问扫描目录、阈值码率、目标码率
2. 管理已有任务 —— 查看摘要、继续压缩、清理恢复、删除任务
3. 清理与恢复
4. 环境检查

扫描后生成 `tasks/<目录名>__scan-4500__target-3500/`，内含 `task.json`、`summary.txt`、`history.log`。

压缩时顶部状态栏显示总进度、完成数、已处理时长、剩余时间、速度、已省空间；每个并行槽位一行（文件名 + 百分比 + 速度）。日志行统一为「名字 + 码率变化 + 时长」和「名字 + 体积变化 + 耗时」。

## 编码器与档位选择

| 编码器 | 硬件 | 档位 | 选择原因 |
| --- | --- | --- | --- |
| `qsv` | Intel 核显 | `veryfast` + 核显解码 | 188 fps，比 `medium` 快 1.43 倍；解码也交给核显再快 8.8% |
| `nvenc` | NVIDIA | `p5` | 真实片源实测拐点：比 p3 体积小 4.8%；p7 慢一倍零收益；p1 会把码率冲到 112% |
| `amf` | AMD | `quality speed` | AMF 最快档 |
| `cpu` | CPU | x265 `fast` | 109 fps，比 `medium` 快 1.24 倍；无硬件可用时兜底 |

本机实测（1080p30 → 3500 kbps，i7-12700 + UHD 770 + RTX 2060）：`qsv` 约 6.9 倍速 / 0.8 核，`nvenc` 约 10 倍速，`cpu` 约 3.6 倍速 / 11.6 核。

**并行建议**：并行数选 2 只比单路快约 1.4 倍（硬件编码器只有一套，两路共享），但 CPU 依然几乎不占，建议开 2 路。

**共同约定**：目标码率由任务决定（默认 3500 kbps）；音频 `aac 320k` / 48000 Hz；`-fps_mode cfr`；`-sn` 丢字幕；未设 `-maxrate` / `-bufsize`，复杂场景码率会略高于目标。

核显解码仅对 `h264` / `hevc` / `vp9` / `av1` / `mpeg2video` 启用，其余自动退回软解；硬解失败也会重试一次软解。需要强制软解时加 `-NoHardwareDecode`。

> 档位依据实测：速度为 ffmpeg 内部计时（每档 2 次取中位数），画质用 SSIM 与源对比。合成素材对档位不敏感（NVENC p1–p7 的 SSIM 差 < 0.0005），所以定档用真实影片片段。

## 中断与恢复

压缩运行在独立进程并带 watchdog。按 `q` 是最推荐的停止方式（会清理并回菜单）；直接关窗口则由 watchdog 和下次启动的恢复扫描兜底。

恢复扫描会处理 `processing → pending`、遗留 `.codex-temp-*` / `.parallel-progress-*` / `.parallel-result-*` / `.watchdog-*`，以及遗留 `ffmpeg` 与 worker 进程。

## 目录结构

```text
video-compass/
  start.cmd          入口
  video-compass.ps1  主菜单
  VERSION            版本号唯一来源
  tasks/             任务数据
  app/core/          公共逻辑
  app/commands/      功能命令
  app/runtime/       执行会话与 watchdog
```

## 构建与发版

版本号只读 `VERSION`。发版执行：

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File .\build\package.ps1
```

产物写入 `release/video-compass-<版本号>/` 与同名 zip。脚本会校验清单齐全、`app/` 下无非 `.ps1` 文件、所有脚本语法、暂存与归档的 SHA256，任一步失败即中止。常用参数：`-Version` / `-OutputDirectory` / `-Force` / `-SkipArchive`。压缩包条目时间戳固定，同样源码重复打包逐字节一致。

## 说明

- 仅支持 Windows
- `e2e/` 仅用于开发验证，不进入发布包
