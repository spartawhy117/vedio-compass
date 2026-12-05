# Video Compass

[中文](./README.md) | [English](./README.en.md)

一个面向 Windows 的视频库扫描与批量压缩工具。

解压后直接运行 `start.cmd`，就可以在当前目录里：

- 新建扫描任务
- 继续已有压缩任务
- 清理中断残留
- 做环境检查

## 特点

- 单入口：不需要分别点多个 `.ps1`
- 任务化：扫描结果会写入 `tasks/`
- 可恢复：中断后可以继续处理
- 多编码器：支持 `qsv` / `nvenc` / `amf` / `cpu`
- 轻量 TUI：压缩时顶部显示批量状态栏，每个并行任务一行实时进度（按 5% 步进）
- 按 `q` 中断：压缩中按 `q` 立即停止并清理，直接返回主菜单

## 环境要求

- Windows
- PowerShell 5.1 或 PowerShell 7+
- `ffmpeg.exe`
- `ffprobe.exe`

工具会优先从 `PATH` 查找 `ffmpeg.exe` 和 `ffprobe.exe`。

如果想先检查环境：

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File .\app\commands\check-video-compass-env.ps1
```

## 快速开始

### 1. 启动

直接双击：

```text
start.cmd
```

或手动执行：

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File .\video-compass.ps1
```

### 2. 选择操作

启动后会进入统一菜单：

1. 开始新任务
2. 管理已有任务
3. 清理与恢复
4. 环境检查
5. 退出

### 3. 新建任务

扫描时会询问：

- 扫描目录
- 扫描阈值码率
- 目标压缩码率

扫描完成后会生成任务目录，例如：

```text
tasks/<目录名>__scan-4500__target-3500/
  task.json
  summary.txt
  history.log
```

### 4. 继续压缩

从任务列表中选择一个已有任务后，可以：

- 查看摘要
- 继续压缩待处理项
- 重置中断状态
- 清理临时文件和并行状态文件
- 删除任务目录

压缩时会进入一个轻量 TUI 视图：顶部是批量状态栏（剩余时间、完成数量、预计节省空间），
下面每个并行任务一行固定进度（文件名 + 百分比，每 5% 更新一次）。

压缩过程中按 `q` 可以主动中断：停止 ffmpeg、删除半成品输出和并行状态文件、
把未完成项重置回待处理，然后直接返回主菜单。

## 中断与恢复

压缩任务运行在独立执行进程中，并带有 watchdog。

如果压缩过程中脚本被关闭，工具会尽量：

- 停止对应 `ffmpeg`
- 删除遗留临时输出
- 把任务恢复为可继续状态

推荐在压缩中按 `q` 主动中断（会完成清理并返回主菜单）；如果直接关闭窗口，
仍由 watchdog 和下次启动时的恢复扫描兜底。

下次启动时还会再次做恢复扫描，处理：

- `processing -> pending`
- 遗留 `.codex-temp-*`
- 遗留 `.parallel-progress-*` / `.parallel-result-*`
- 遗留 `.watchdog-*` 目录（正在使用的 watchdog 上下文会被跳过）
- 遗留 `ffmpeg` / worker 进程

## 目录结构

用户最关心的目录通常只有这些：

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

说明：

- `VERSION`：版本号的唯一来源，菜单标题和打包产物名都读它
- `tasks/`：任务数据目录
- `app/`：内部脚本目录
- `app/core/`：公共逻辑
- `app/commands/`：功能命令
- `app/runtime/`：执行会话与 watchdog

## 任务文件

每个任务目录包含：

- `task.json`：任务状态
- `summary.txt`：任务摘要
- `history.log`：处理历史

## 构建与发版

版本号只有一个来源：仓库根目录的 `VERSION` 文件。菜单标题直接读它，打包脚本也用它命名产物。

发版时在仓库根目录执行：

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File .\build\package.ps1
```

产物写入 `release/`：

```text
release/
  video-compass-<版本号>/
  video-compass-<版本号>.zip
```

脚本会逐步校验，任何一步失败都会中止打包：

- 清单中的文件必须齐全（根目录固定文件 + `app/` 下全部 `.ps1`）
- `app/` 下出现非 `.ps1` 文件时直接报错，避免误发包
- 所有待发布的 `.ps1` 先做语法解析
- 暂存目录的文件集合与 SHA256 必须和源文件一致
- 压缩包内每个条目的 SHA256 必须和源文件一致

可选参数：

| 参数 | 作用 |
| --- | --- |
| `-Version 6.2` | 本次临时指定版本号（不改 `VERSION`，与文件不一致时告警） |
| `-OutputDirectory build\out` | 指定输出目录，默认 `release` |
| `-Force` | 允许覆盖已存在的同名目录与压缩包 |
| `-SkipArchive` | 只生成目录，不生成 zip |
| `-SkipSyntaxCheck` | 跳过语法预检 |

几点说明：

- 压缩包条目时间戳固定，同样的源码重复打包会得到逐字节相同的 zip，可用 `Get-FileHash` 对账
- 脚本不会自动打 tag，只在结束时打印建议的 `git tag` / `git push` 命令
- `release/` 已在 `.gitignore` 中，发布产物不入库，版本以 tag 和 `VERSION` 为准

## 说明

- 当前只支持 Windows
- 当前不提供跨平台支持承诺
- `e2e/` 仅用于开发验证，不属于最终 release 发包内容
