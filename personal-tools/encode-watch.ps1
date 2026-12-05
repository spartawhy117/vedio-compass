<#
.SYNOPSIS
    Intel 核显硬解 + hevc_qsv 硬编，双路并行把影片重新编码到目标码率。

.DESCRIPTION
    编码参数对齐 ShanaEncoder 的 QSV H265 预设：
        hevc_qsv / 3500k / veryfast / profile main / look_ahead 0 / async_depth 30
        音频 320k / aresample 48000 soxr / 丢弃字幕 / mp4 容器
    与 ShanaEncoder 的差异：
      1. 额外启用硬解 -hwaccel qsv -hwaccel_output_format qsv
      2. ShanaEncoder 用 libfdk_aac，本机系统 ffmpeg 未编译该编码器，改用内置 aac

    运行时上方是批量状态栏（总进度、完成数、已处理时长、剩余时间、速度、已省空间），
    下面每个并行槽位一行实时进度（文件名 + 百分比 + 速度），再往下是日志区。
    按 q 可中断，会先停掉子进程再退出。

.EXAMPLE
    pwsh -NoProfile -ExecutionPolicy Bypass -File .\encode-watch.ps1 -DryRun

.EXAMPLE
    pwsh -NoProfile -ExecutionPolicy Bypass -File .\encode-watch.ps1

.NOTES
    默认影片目录写死为 D:\hx\movie\watched，可用 -SourceDirectory 覆盖。
    可重复执行：已有输出会被跳过，中断后重跑只补没做完的。
    日志与进度文件放在输出目录的 _logs 子目录。

    收尾行为：
      - 压缩成功且输出校验通过的原片会被删除（加 -KeepOriginals 可保留）
      - 输出校验未通过或删除失败的原片一律保留，不会误删
      - 低于码率阈值、不需要压缩的文件会被移入输出目录
#>

param(
    [string]$SourceDirectory = 'D:\hx\movie\watched',
    [string]$OutputDirectoryName = 'encode',
    [int]$MinSourceKbps = 4500,
    [int]$TargetKbps = 3500,
    [int]$AudioKbps = 320,
    [int]$Parallel = 2,
    [int]$RefreshMilliseconds = 1000,
    [double]$DurationToleranceSec = 2.0,
    [switch]$Force,
    [switch]$DryRun,
    [switch]$KeepOriginals
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$global:TuiState = $null

# ================================================================ TUI

function Test-WideChar {
    param([char]$Char)
    $code = [int]$Char
    return (
        ($code -ge 0x1100 -and $code -le 0x115F) -or
        ($code -ge 0x2E80 -and $code -le 0xA4CF) -or
        ($code -ge 0xAC00 -and $code -le 0xD7A3) -or
        ($code -ge 0xF900 -and $code -le 0xFAFF) -or
        ($code -ge 0xFE30 -and $code -le 0xFE4F) -or
        ($code -ge 0xFF00 -and $code -le 0xFF60) -or
        ($code -ge 0xFFE0 -and $code -le 0xFFE6)
    )
}

function Get-PaddedStatusLine {
    param(
        [string]$Text = "",
        [int]$TargetWidth = 100
    )

    $width = 0
    $builder = New-Object System.Text.StringBuilder
    foreach ($ch in $Text.ToCharArray()) {
        $charWidth = 1
        if (Test-WideChar -Char $ch) { $charWidth = 2 }
        if (($width + $charWidth) -gt $TargetWidth) { break }
        [void]$builder.Append($ch)
        $width += $charWidth
    }

    if ($width -ge $TargetWidth) {
        return $builder.ToString()
    }

    return ($builder.ToString() + (' ' * ($TargetWidth - $width)))
}

function Get-StatusLineWidth {
    $width = 0
    try {
        $width = [Console]::WindowWidth
    } catch {
        $width = 0
    }
    if ($width -lt 40) { $width = 80 }
    return ([Math]::Max($width - 2, 20))
}

function Write-TuiRow {
    param(
        [Parameter(Mandatory = $true)][int]$Row,
        [string]$Text = ""
    )

    if (-not $global:TuiState -or -not $global:TuiState.Active) { return }

    $width = Get-StatusLineWidth
    $padded = Get-PaddedStatusLine -Text $Text -TargetWidth $width
    try {
        [Console]::Error.Write(("$([char]27)[{0};1H{1}" -f ($Row + 1), $padded))
    } catch {
    }
}

function Write-LogLine {
    param(
        [string]$Text = "",
        [ConsoleColor]$ForegroundColor = [ConsoleColor]::Gray
    )

    if (-not $global:TuiState -or -not $global:TuiState.Active) {
        Write-Host $Text -ForegroundColor $ForegroundColor
        return
    }

    $state = $global:TuiState
    $lastRow = [Math]::Max($state.Height - 1, 0)
    $logRow = [int]$state.LogRow

    if ($logRow -gt $lastRow) {
        for ($row = [int]$state.LogStartRow; $row -le $lastRow; $row++) {
            Write-TuiRow -Row $row -Text ""
        }
        $logRow = [int]$state.LogStartRow
    }

    $width = Get-StatusLineWidth
    $padded = Get-PaddedStatusLine -Text $Text -TargetWidth $width
    try {
        $oldColor = [Console]::ForegroundColor
        [Console]::ForegroundColor = $ForegroundColor
        [Console]::Error.Write(("$([char]27)[{0};1H{1}" -f ($logRow + 1), $padded))
        [Console]::ForegroundColor = $oldColor
    } catch {
    }

    $state.LogRow = $logRow + 1
}

function Initialize-Tui {
    param([int]$WorkerCount = 2)

    if ([Console]::IsErrorRedirected) { return }

    $height = 25
    try {
        $height = [Console]::WindowHeight
    } catch {
    }
    if ($height -lt 12) { $height = 25 }

    $global:TuiState = @{
        Active = $true
        WorkerCount = $WorkerCount
        Height = $height
        LogStartRow = $WorkerCount + 2
        LogRow = $WorkerCount + 2
    }

    try { [Console]::Clear() } catch { }
    Write-TuiRow -Row 0 -Text "正在准备编码任务..."
    for ($slot = 1; $slot -le $WorkerCount; $slot++) {
        Write-TuiRow -Row $slot -Text ("槽位 {0}: 等待中..." -f $slot)
    }
    Write-TuiRow -Row ($WorkerCount + 1) -Text ('-' * (Get-StatusLineWidth))
    $global:TuiState.LogRow = $WorkerCount + 2
}

function Reset-Tui {
    if (-not $global:TuiState -or -not $global:TuiState.Active) { return }
    try {
        $logStartRow = [int]$global:TuiState.LogStartRow
        [Console]::Error.Write(("$([char]27)[{0};1H" -f ($logStartRow + 1)))
        [Console]::Error.Write("$([char]27)[0J")
    } catch {
    }
    $global:TuiState.Active = $false
}

function Test-AbortKeyPressed {
    if ([Console]::IsInputRedirected) { return $false }
    try {
        if ([Console]::KeyAvailable) {
            $key = [Console]::ReadKey($true)
            return ($key.Key -eq [ConsoleKey]::Q)
        }
    } catch {
    }
    return $false
}

# ================================================================ 格式化

function Format-Duration {
    param([double]$Seconds)
    if ($Seconds -lt 0 -or [double]::IsNaN($Seconds) -or [double]::IsInfinity($Seconds)) { $Seconds = 0 }
    $span = [TimeSpan]::FromSeconds([Math]::Round($Seconds, 0))
    if ($span.TotalHours -ge 1) {
        $totalHours = [int][Math]::Floor($span.TotalHours)
        return ("{0:00}:{1:00}:{2:00}" -f $totalHours, $span.Minutes, $span.Seconds)
    }
    return ("{0:00}:{1:00}" -f $span.Minutes, $span.Seconds)
}

function Format-Bytes {
    param([double]$Bytes)
    if ($Bytes -ge 1GB) { return ("{0:N2} GB" -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ("{0:N1} MB" -f ($Bytes / 1MB)) }
    return ("{0:N0} KB" -f ($Bytes / 1KB))
}

function Get-ShortName {
    param(
        [string]$Name,
        [int]$MaxWidth = 24
    )

    $width = 0
    $builder = New-Object System.Text.StringBuilder
    foreach ($ch in $Name.ToCharArray()) {
        $charWidth = 1
        if (Test-WideChar -Char $ch) { $charWidth = 2 }
        if (($width + $charWidth) -gt $MaxWidth) { break }
        [void]$builder.Append($ch)
        $width += $charWidth
    }

    $result = $builder.ToString()
    if ($result.Length -lt $Name.Length) { $result += ".." }
    return $result
}

function Get-PaddedName {
    param(
        [string]$Name,
        [int]$Width = 24
    )

    $shortName = Get-ShortName -Name $Name -MaxWidth $Width
    return (Get-PaddedStatusLine -Text $shortName -TargetWidth $Width)
}

function Get-PropertyValue {
    param([object]$Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    return $property.Value
}

# ================================================================ 探测

function Get-MediaInfo {
    param(
        [string]$FfprobePath,
        [string]$Path
    )

    $raw = @(& $FfprobePath -v error -print_format json -show_format -show_streams $Path 2>$null)
    if ($raw.Count -eq 0) { return $null }

    try {
        $json = (($raw | Out-String)) | ConvertFrom-Json
    } catch {
        return $null
    }

    $videoStream = $null
    foreach ($stream in @(Get-PropertyValue -Object $json -Name "streams")) {
        if ((Get-PropertyValue -Object $stream -Name "codec_type") -eq "video") {
            $videoStream = $stream
            break
        }
    }

    $format = Get-PropertyValue -Object $json -Name "format"
    $info = [pscustomobject]@{
        DurationSec = 0.0
        TotalKbps = 0.0
        SizeBytes = [long]0
        VideoCodec = ""
        Width = 0
        Height = 0
    }

    $durationText = [string](Get-PropertyValue -Object $format -Name "duration")
    if ($durationText) { $info.DurationSec = [double]$durationText }

    $sizeText = [string](Get-PropertyValue -Object $format -Name "size")
    if ($sizeText) { $info.SizeBytes = [long]$sizeText }

    $bitrateText = [string](Get-PropertyValue -Object $format -Name "bit_rate")
    if ($bitrateText) { $info.TotalKbps = [Math]::Round(([double]$bitrateText / 1000.0), 0) }

    if ($videoStream) {
        $info.VideoCodec = [string](Get-PropertyValue -Object $videoStream -Name "codec_name")
        $info.Width = [int](Get-PropertyValue -Object $videoStream -Name "width")
        $info.Height = [int](Get-PropertyValue -Object $videoStream -Name "height")
        if ($info.TotalKbps -le 0) {
            $vb = [string](Get-PropertyValue -Object $videoStream -Name "bit_rate")
            if ($vb) { $info.TotalKbps = [Math]::Round(([double]$vb / 1000.0), 0) }
        }
    }

    return $info
}

# ================================================================ 进度

function Get-ProgressValues {
    param([string]$Path)
    $values = @{}
    if (-not (Test-Path -LiteralPath $Path)) { return $values }
    foreach ($line in @(Get-Content -LiteralPath $Path -ErrorAction SilentlyContinue)) {
        $index = $line.IndexOf("=")
        if ($index -le 0) { continue }
        $values[$line.Substring(0, $index)] = $line.Substring($index + 1)
    }
    return $values
}

function Get-JobState {
    param([object]$Job)

    $values = Get-ProgressValues -Path $Job.ProgressPath

    $outSeconds = 0.0
    if ($values.ContainsKey("out_time_us")) {
        $outUs = 0.0
        if ([double]::TryParse([string]$values["out_time_us"], [ref]$outUs)) {
            $outSeconds = $outUs / 1000000.0
        }
    }

    $speed = 0.0
    if ($values.ContainsKey("speed")) {
        $text = [string]$values["speed"]
        if ($text.EndsWith("x")) { $text = $text.Substring(0, $text.Length - 1) }
        [void][double]::TryParse($text, [ref]$speed)
    }

    $percent = 0.0
    if ($Job.DurationSec -gt 0) {
        $percent = ($outSeconds / $Job.DurationSec) * 100.0
        if ($percent -gt 100.0) { $percent = 100.0 }
        if ($percent -lt 0.0) { $percent = 0.0 }
    }

    return [pscustomobject]@{
        OutSeconds = $outSeconds
        Percent = $percent
        Speed = $speed
    }
}

# ================================================================ 进程

function New-EncodeArguments {
    param(
        [object]$Job,
        [bool]$UseHwDecode
    )

    $arguments = New-Object System.Collections.Generic.List[string]
    foreach ($item in @("-hide_banner", "-loglevel", "error", "-nostats", "-nostdin", "-y")) {
        $arguments.Add($item)
    }
    $arguments.Add("-progress"); $arguments.Add($Job.ProgressPath)

    if ($UseHwDecode) {
        $arguments.Add("-hwaccel"); $arguments.Add("qsv")
        $arguments.Add("-hwaccel_output_format"); $arguments.Add("qsv")
    }

    $arguments.Add("-i"); $arguments.Add($Job.SourcePath)
    $arguments.Add("-map"); $arguments.Add("0:v:0")
    $arguments.Add("-map"); $arguments.Add("0:a:0?")

    $arguments.Add("-c:v"); $arguments.Add("hevc_qsv")
    $arguments.Add("-b:v"); $arguments.Add(("{0}k" -f $TargetKbps))
    $arguments.Add("-fps_mode"); $arguments.Add("passthrough")
    $arguments.Add("-profile:v"); $arguments.Add("main")
    $arguments.Add("-preset:v"); $arguments.Add("veryfast")
    $arguments.Add("-look_ahead"); $arguments.Add("0")
    $arguments.Add("-async_depth"); $arguments.Add("30")

    $arguments.Add("-af"); $arguments.Add("aresample=48000:resampler=soxr")
    $arguments.Add("-c:a"); $arguments.Add("aac")
    $arguments.Add("-b:a"); $arguments.Add(("{0}k" -f $AudioKbps))

    $arguments.Add("-sn")
    $arguments.Add("-f"); $arguments.Add("mp4")
    $arguments.Add($Job.OutputPath)

    return $arguments.ToArray()
}

function Join-ProcessArguments {
    param([string[]]$Arguments)
    $parts = New-Object System.Collections.Generic.List[string]
    foreach ($argument in $Arguments) {
        if ($null -eq $argument) { continue }
        $text = [string]$argument
        if ($text.Length -eq 0) { continue }
        if ($text -match '\s') {
            $parts.Add('"' + $text + '"')
        } else {
            $parts.Add($text)
        }
    }
    return ($parts -join ' ')
}

function Start-EncodeProcess {
    param(
        [string]$FfmpegPath,
        [object]$Job,
        [bool]$UseHwDecode
    )

    if (Test-Path -LiteralPath $Job.ProgressPath) { Remove-Item -LiteralPath $Job.ProgressPath -Force -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $Job.OutputPath) { Remove-Item -LiteralPath $Job.OutputPath -Force -ErrorAction SilentlyContinue }

    $arguments = New-EncodeArguments -Job $Job -UseHwDecode $UseHwDecode
    $commandLine = Join-ProcessArguments -Arguments $arguments

    return Start-Process -FilePath $FfmpegPath -ArgumentList $commandLine -NoNewWindow -PassThru -RedirectStandardError $Job.ErrorLogPath -RedirectStandardOutput $Job.StdOutPath
}

function Test-OutputValid {
    param(
        [string]$FfprobePath,
        [object]$Job
    )

    if (-not (Test-Path -LiteralPath $Job.OutputPath)) {
        return [pscustomobject]@{ Valid = $false; Reason = "输出文件不存在" }
    }

    if ((Get-Item -LiteralPath $Job.OutputPath).Length -le 0) {
        return [pscustomobject]@{ Valid = $false; Reason = "输出文件为空" }
    }

    $outInfo = Get-MediaInfo -FfprobePath $FfprobePath -Path $Job.OutputPath
    if (-not $outInfo) {
        return [pscustomobject]@{ Valid = $false; Reason = "输出文件无法被 ffprobe 解析" }
    }

    if ($Job.DurationSec -gt 0) {
        $delta = [Math]::Abs($outInfo.DurationSec - $Job.DurationSec)
        if ($delta -gt $DurationToleranceSec) {
            return [pscustomobject]@{ Valid = $false; Reason = ("输出时长与源相差 {0:N1} 秒，超过容差 {1:N1} 秒" -f $delta, $DurationToleranceSec) }
        }
    }

    return [pscustomobject]@{ Valid = $true; Reason = "" }
}

function Get-FreeSlot {
    for ($slot = 1; $slot -le $Parallel; $slot++) {
        $used = $false
        foreach ($entry in $running) {
            if ([int]$entry.Slot -eq $slot) { $used = $true; break }
        }
        if (-not $used) { return $slot }
    }
    return 1
}

# ================================================================ 环境检查

$ffmpegCommand = Get-Command ffmpeg -ErrorAction SilentlyContinue
$ffprobeCommand = Get-Command ffprobe -ErrorAction SilentlyContinue
if (-not $ffmpegCommand) { throw "找不到 ffmpeg，请确认它在 PATH 中" }
if (-not $ffprobeCommand) { throw "找不到 ffprobe，请确认它在 PATH 中" }
$ffmpegPath = $ffmpegCommand.Source
$ffprobePath = $ffprobeCommand.Source

if (-not (Test-Path -LiteralPath $SourceDirectory -PathType Container)) {
    throw ("影片目录不存在: " + $SourceDirectory)
}

$sourceDirectoryFull = (Resolve-Path -LiteralPath $SourceDirectory).Path
$outputDirectory = Join-Path -Path $sourceDirectoryFull -ChildPath $OutputDirectoryName
$logDirectory = Join-Path -Path $outputDirectory -ChildPath "_logs"

foreach ($directory in @($outputDirectory, $logDirectory)) {
    if (-not (Test-Path -LiteralPath $directory)) {
        [void](New-Item -ItemType Directory -Path $directory -Force)
    }
}

$useHwDecode = $true

Write-Host ""
Write-Host "== 运行参数" -ForegroundColor Cyan
Write-Host ("   影片目录  : " + $sourceDirectoryFull)
Write-Host ("   输出目录  : " + $outputDirectory)
Write-Host ("   目标码率  : {0} kbps 视频 / {1} kbps 音频" -f $TargetKbps, $AudioKbps)
Write-Host "   解码方式  : Intel 核显硬解 (QSV)"
Write-Host ("   并行路数  : " + $Parallel)
Write-Host ("   码率阈值  : 源总码率 > {0} kbps" -f $MinSourceKbps)
$existingText = "跳过"
if ($Force) { $existingText = "覆盖重编" }
Write-Host ("   已有输出  : " + $existingText)
$cleanupText = "压缩成功后删除原片"
if ($KeepOriginals) { $cleanupText = "保留原片（-KeepOriginals）" }
Write-Host ("   原片处理  : " + $cleanupText)
Write-Host "   低码率跳过: 移入输出目录"

if ($useHwDecode) {
    $probeOut = Join-Path $logDirectory "qsv-selftest.mp4"
    $probeErr = Join-Path $logDirectory "qsv-selftest.log"
    $probeArgs = @(
        "-hide_banner", "-loglevel", "error", "-nostdin", "-y",
        "-hwaccel", "qsv", "-hwaccel_output_format", "qsv",
        "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30:duration=1",
        "-c:v", "hevc_qsv", "-f", "mp4", $probeOut
    )
    $probe = Start-Process -FilePath $ffmpegPath -ArgumentList (Join-ProcessArguments -Arguments $probeArgs) -NoNewWindow -Wait -PassThru -RedirectStandardError $probeErr -RedirectStandardOutput ($probeErr + ".out")
    if ($probe.ExitCode -ne 0) {
        Write-Host ("[警告] QSV 自检失败（退出码 {0}），将改用软解继续" -f $probe.ExitCode) -ForegroundColor Yellow
        $useHwDecode = $false
    } else {
        Write-Host "   QSV 硬解自检通过" -ForegroundColor Green
    }
    if (Test-Path -LiteralPath $probeOut) { Remove-Item -LiteralPath $probeOut -Force -ErrorAction SilentlyContinue }
}

# ================================================================ 任务清单

Write-Host ""
Write-Host "== 扫描源文件" -ForegroundColor Cyan

$supportedExtensions = @('.mp4', '.mkv')
$sourceFiles = @(
    Get-ChildItem -LiteralPath $sourceDirectoryFull -File |
        Where-Object { $supportedExtensions -contains $_.Extension.ToLowerInvariant() } |
        Sort-Object Name
)
Write-Host ("   顶层影片: {0} 个（支持 mp4 / mkv）" -f $sourceFiles.Count)

$plan = New-Object System.Collections.Generic.List[object]
$skippedLowKbps = New-Object System.Collections.Generic.List[object]
$skippedExisting = New-Object System.Collections.Generic.List[object]
$probeFailures = New-Object System.Collections.Generic.List[object]
$claimedOutputs = @{}

foreach ($file in $sourceFiles) {
    $info = Get-MediaInfo -FfprobePath $ffprobePath -Path $file.FullName
    if (-not $info) {
        $probeFailures.Add($file.Name)
        continue
    }

    $baseName = [System.IO.Path]::GetFileNameWithoutExtension($file.Name)

    # mp4 与 mkv 会映射到同一个 .mp4 输出名，同目录出现同名不同格式时只处理第一个
    $outputKey = ($baseName + '.mp4').ToLowerInvariant()
    if ($claimedOutputs.ContainsKey($outputKey)) {
        Write-Host ("   跳过同名冲突: {0}（与 {1} 输出同名）" -f $file.Name, $claimedOutputs[$outputKey]) -ForegroundColor Yellow
        continue
    }
    $claimedOutputs[$outputKey] = $file.Name

    $job = [pscustomobject]@{
        Name = $file.Name
        BaseName = $baseName
        SourcePath = $file.FullName
        OutputPath = (Join-Path -Path $outputDirectory -ChildPath ($baseName + '.mp4'))
        SourceMB = [Math]::Round($file.Length / 1MB, 1)
        SourceKbps = $info.TotalKbps
        DurationSec = $info.DurationSec
        Width = $info.Width
        Height = $info.Height
        ProgressPath = (Join-Path -Path $logDirectory -ChildPath ($baseName + ".progress"))
        ErrorLogPath = (Join-Path -Path $logDirectory -ChildPath ($baseName + ".ffmpeg.log"))
        StdOutPath = (Join-Path -Path $logDirectory -ChildPath ($baseName + ".stdout.log"))
        UsedSoftwareDecode = $false
    }

    if ($info.TotalKbps -le $MinSourceKbps) {
        $skippedLowKbps.Add($job)
        continue
    }

    if ((Test-Path -LiteralPath $job.OutputPath) -and (-not $Force)) {
        $existingCheck = Test-OutputValid -FfprobePath $ffprobePath -Job $job
        if ($existingCheck.Valid) {
            $skippedExisting.Add($job)
            continue
        }
        Write-Host ("   发现不完整输出，将重新编码: {0}（{1}）" -f $job.Name, $existingCheck.Reason) -ForegroundColor Yellow
        Remove-Item -LiteralPath $job.OutputPath -Force -ErrorAction SilentlyContinue
    }

    $plan.Add($job)
}

Write-Host ("   待处理: {0} 个   码率不达标跳过: {1} 个   已有输出跳过: {2} 个" -f $plan.Count, $skippedLowKbps.Count, $skippedExisting.Count)
if ($probeFailures.Count -gt 0) {
    Write-Host ("   探测失败: {0} 个" -f $probeFailures.Count) -ForegroundColor Red
}

if ($skippedLowKbps.Count -gt 0) {
    Write-Host "   码率低于阈值：" -ForegroundColor DarkGray
    foreach ($job in $skippedLowKbps) {
        Write-Host ("     {0,-24} {1,6} kbps" -f $job.Name, $job.SourceKbps) -ForegroundColor DarkGray
    }
}

if ($skippedExisting.Count -gt 0) {
    Write-Host "   输出已存在：" -ForegroundColor DarkGray
    foreach ($job in $skippedExisting) {
        Write-Host ("     " + $job.Name) -ForegroundColor DarkGray
    }
}

$movedSkippedCount = 0
if ($skippedLowKbps.Count -gt 0) {
    Write-Host ""
    Write-Host "== 低码率文件移入输出目录" -ForegroundColor Cyan
    foreach ($job in $skippedLowKbps) {
        if (-not (Test-Path -LiteralPath $job.SourcePath)) { continue }
        $targetPath = Join-Path -Path $outputDirectory -ChildPath $job.Name
        if (Test-Path -LiteralPath $targetPath) {
            Write-Host ("   [跳过] {0}  目标已存在" -f (Get-PaddedName -Name $job.Name)) -ForegroundColor Yellow
            continue
        }
        try {
            Move-Item -LiteralPath $job.SourcePath -Destination $targetPath -ErrorAction Stop
            $movedSkippedCount++
            Write-Host ("   [移动] {0}" -f (Get-PaddedName -Name $job.Name)) -ForegroundColor DarkGray
        } catch {
            Write-Host ("   [跳过] {0}  移动失败：{1}" -f (Get-PaddedName -Name $job.Name), $_.Exception.Message) -ForegroundColor Yellow
        }
    }
}

if ($plan.Count -eq 0) {
    Write-Host ""
    Write-Host "没有需要处理的文件。" -ForegroundColor Green
    exit 0
}

$totalDurationSec = 0.0
$totalSourceMB = 0.0
foreach ($job in $plan) {
    $totalDurationSec += $job.DurationSec
    $totalSourceMB += $job.SourceMB
}

$estimatedOutputMB = ($totalDurationSec * (($TargetKbps + $AudioKbps) / 8.0) / 1000.0)

Write-Host ""
Write-Host "== 任务概览" -ForegroundColor Cyan
Write-Host ("   待处理时长: " + (Format-Duration $totalDurationSec))
Write-Host ("   源文件总量: {0:N1} GB" -f ($totalSourceMB / 1024))
Write-Host ("   预计输出  : 约 {0:N1} GB" -f ($estimatedOutputMB / 1024))
$estimatedHours = ($totalDurationSec / 8.5) / 3600.0
Write-Host ("   预计耗时  : 约 {0:N1} 小时（按双路 8.5 倍速估算）" -f $estimatedHours)

if ($DryRun) {
    Write-Host ""
    Write-Host "   -DryRun 模式，清单如下（不会执行）：" -ForegroundColor Yellow
    foreach ($job in $plan) {
        Write-Host ("     {0,-24} {1,6} kbps  {2}x{3}  {4}" -f $job.Name, $job.SourceKbps, $job.Width, $job.Height, (Format-Duration $job.DurationSec))
    }
    Write-Host ""
    Write-Host "去掉 -DryRun 即可开始执行。" -ForegroundColor Yellow
    exit 0
}

# ================================================================ 执行

$running = New-Object System.Collections.Generic.List[object]
$completed = New-Object System.Collections.Generic.List[object]
$failed = New-Object System.Collections.Generic.List[object]
$nextIndex = 0
$aborted = $false
$startedAt = Get-Date
$lastPlainStatusAt = Get-Date

Initialize-Tui -WorkerCount $Parallel
Write-LogLine -Text ("开始编码，共 {0} 个任务，并行 {1} 路。按 q 可中断。" -f $plan.Count, $Parallel) -ForegroundColor Cyan

try {
    while (($nextIndex -lt $plan.Count) -or ($running.Count -gt 0)) {

        if (Test-AbortKeyPressed) {
            $aborted = $true
            break
        }

        while (($nextIndex -lt $plan.Count) -and ($running.Count -lt $Parallel)) {
            $slot = Get-FreeSlot
            $job = $plan[$nextIndex]
            $nextIndex++

            try {
                $process = Start-EncodeProcess -FfmpegPath $ffmpegPath -Job $job -UseHwDecode $useHwDecode
            } catch {
                Write-LogLine -Text ("[失败] {0} 启动失败: {1}" -f (Get-PaddedName -Name $job.Name), $_.Exception.Message) -ForegroundColor Red
                $failed.Add([pscustomobject]@{ Name = $job.Name; Reason = $_.Exception.Message })
                continue
            }

            $running.Add([pscustomobject]@{
                Job = $job
                Process = $process
                StartedAt = Get-Date
                UsedHwDecode = $useHwDecode
                Retried = $false
                Slot = $slot
            })

            Write-LogLine -Text ("[开始] {0}  {1,5:F0} kbps -> {2}k  {3}" -f (Get-PaddedName -Name $job.Name), $job.SourceKbps, $TargetKbps, (Format-Duration $job.DurationSec)) -ForegroundColor Green
        }

        Start-Sleep -Milliseconds $RefreshMilliseconds

        foreach ($entry in $running.ToArray()) {
            if (-not $entry.Process.HasExited) { continue }

            $entry.Process.WaitForExit()
            $job = $entry.Job
            $elapsed = ((Get-Date) - $entry.StartedAt).TotalSeconds
            [void]$running.Remove($entry)

            $exitCode = $entry.Process.ExitCode
            $validCheck = Test-OutputValid -FfprobePath $ffprobePath -Job $job

            if (($exitCode -eq 0) -and $validCheck.Valid) {
                $outMB = 0.0
                if (Test-Path -LiteralPath $job.OutputPath) {
                    $outMB = [Math]::Round((Get-Item -LiteralPath $job.OutputPath).Length / 1MB, 1)
                }
                $completed.Add([pscustomobject]@{
                    Name = $job.Name
                    SourceMB = $job.SourceMB
                    OutputMB = $outMB
                    DurationSec = $job.DurationSec
                    Seconds = [Math]::Round($elapsed, 1)
                })
                Write-LogLine -Text ("[完成] {0}  {1} -> {2}  耗时 {3}" -f (Get-PaddedName -Name $job.Name), (Format-Bytes ($job.SourceMB * 1MB)), (Format-Bytes ($outMB * 1MB)), (Format-Duration $elapsed)) -ForegroundColor Green
                continue
            }

            $reason = "ffmpeg 退出码 " + $exitCode
            if ($exitCode -eq 0) { $reason = $validCheck.Reason }

            if ($entry.UsedHwDecode -and (-not $entry.Retried)) {
                Write-LogLine -Text ("[重试] {0} 硬解失败（{1}），改用软解重试" -f (Get-PaddedName -Name $job.Name), $reason) -ForegroundColor Yellow
                try {
                    $retryProcess = Start-EncodeProcess -FfmpegPath $ffmpegPath -Job $job -UseHwDecode $false
                    $job.UsedSoftwareDecode = $true
                    $running.Add([pscustomobject]@{
                        Job = $job
                        Process = $retryProcess
                        StartedAt = Get-Date
                        UsedHwDecode = $false
                        Retried = $true
                        Slot = $entry.Slot
                    })
                    continue
                } catch {
                    $reason = "软解重试启动失败: " + $_.Exception.Message
                }
            }

            if (Test-Path -LiteralPath $job.OutputPath) {
                Remove-Item -LiteralPath $job.OutputPath -Force -ErrorAction SilentlyContinue
            }
            $failed.Add([pscustomobject]@{ Name = $job.Name; Reason = $reason })
            Write-LogLine -Text ("[失败] {0}  {1}" -f (Get-PaddedName -Name $job.Name), $reason) -ForegroundColor Red
        }

        # ---- 状态计算
        $now = Get-Date
        $wallSeconds = ($now - $startedAt).TotalSeconds

        $processedMediaSec = 0.0
        foreach ($item in $completed) { $processedMediaSec += [double]$item.DurationSec }
        foreach ($entry in $running) {
            $stateForSum = Get-JobState -Job $entry.Job
            $processedMediaSec += $stateForSum.OutSeconds
        }

        $overallPercent = 0.0
        if ($totalDurationSec -gt 0) {
            $overallPercent = ($processedMediaSec / $totalDurationSec) * 100.0
            if ($overallPercent -gt 100.0) { $overallPercent = 100.0 }
        }

        $throughput = 0.0
        if ($wallSeconds -gt 0) { $throughput = $processedMediaSec / $wallSeconds }

        $etaText = "--:--:--"
        if ($overallPercent -ge 99.9) {
            $etaText = "00:00"
        } elseif (($overallPercent -ge 5.0) -and ($wallSeconds -ge 30.0) -and ($throughput -gt 0)) {
            $remainingMediaSec = [Math]::Max($totalDurationSec - $processedMediaSec, 0)
            $etaText = Format-Duration ($remainingMediaSec / $throughput)
        }

        $savedMB = 0.0
        foreach ($item in $completed) { $savedMB += ($item.SourceMB - $item.OutputMB) }

        $statusParts = New-Object System.Collections.Generic.List[string]
        $statusParts.Add(("总进度 {0,5:N1}%" -f $overallPercent))
        $statusParts.Add(("完成 {0}/{1}" -f $completed.Count, $plan.Count))
        $statusParts.Add(("已处理 " + (Format-Duration $processedMediaSec) + " / " + (Format-Duration $totalDurationSec)))
        $statusParts.Add(("剩余 " + $etaText))
        $statusParts.Add(("速度 {0:N2}x" -f $throughput))
        $statusParts.Add(("已省 " + (Format-Bytes ($savedMB * 1MB))))
        $statusText = ($statusParts -join "  |  ")

        if ($global:TuiState -and $global:TuiState.Active) {
            Write-TuiRow -Row 0 -Text $statusText
            for ($slot = 1; $slot -le $Parallel; $slot++) {
                $slotText = ("槽位 {0}: 等待中..." -f $slot)
                foreach ($entry in $running) {
                    if ([int]$entry.Slot -ne $slot) { continue }
                    $stateForSlot = Get-JobState -Job $entry.Job
                    $slotText = ("槽位 {0}: {1,-24} {2,5:N1}%  {3,5:N2}x" -f $slot, (Get-ShortName -Name $entry.Job.Name), $stateForSlot.Percent, $stateForSlot.Speed)
                    break
                }
                Write-TuiRow -Row $slot -Text $slotText
            }
        } else {
            if ((($now - $lastPlainStatusAt).TotalSeconds -ge 60.0) -and ($running.Count -gt 0)) {
                $lastPlainStatusAt = $now
                Write-Host ("[状态] " + $statusText) -ForegroundColor DarkGray
                foreach ($entry in $running) {
                    $stateForSlot = Get-JobState -Job $entry.Job
                    Write-Host ("       槽位 {0}: {1}  {2:N1}%  {3:N2}x" -f $entry.Slot, $entry.Job.Name, $stateForSlot.Percent, $stateForSlot.Speed) -ForegroundColor DarkGray
                }
            }
        }
    }
} finally {
    foreach ($entry in $running) {
        try {
            if (-not $entry.Process.HasExited) {
                Stop-Process -Id $entry.Process.Id -Force -ErrorAction SilentlyContinue
            }
        } catch {
        }
    }
    Reset-Tui
}

# ================================================================ 清理原片

$deletedOriginalCount = 0
$deletedOriginalBytes = 0.0
$keptOriginalCount = 0

$completedNames = @{}
foreach ($item in $completed) { $completedNames[$item.Name] = $true }

if ((-not $KeepOriginals) -and ($completed.Count -gt 0)) {
    Write-Host ""
    Write-Host "== 清理原片" -ForegroundColor Cyan

    foreach ($job in $plan) {
        if (-not $completedNames.ContainsKey($job.Name)) { continue }
        if (-not (Test-Path -LiteralPath $job.SourcePath)) { continue }

        # 删前再校验一次输出，不合格就保留原片
        $validCheck = Test-OutputValid -FfprobePath $ffprobePath -Job $job
        if (-not $validCheck.Valid) {
            Write-Host ("   [保留] {0}  输出校验未通过：{1}" -f (Get-PaddedName -Name $job.Name), $validCheck.Reason) -ForegroundColor Yellow
            $keptOriginalCount++
            continue
        }

        try {
            $sourceBytes = (Get-Item -LiteralPath $job.SourcePath).Length
            Remove-Item -LiteralPath $job.SourcePath -Force -ErrorAction Stop
            $deletedOriginalCount++
            $deletedOriginalBytes += $sourceBytes
            Write-Host ("   [删除] {0}  {1}" -f (Get-PaddedName -Name $job.Name), (Format-Bytes $sourceBytes)) -ForegroundColor DarkGray
        } catch {
            Write-Host ("   [保留] {0}  删除失败：{1}" -f (Get-PaddedName -Name $job.Name), $_.Exception.Message) -ForegroundColor Yellow
            $keptOriginalCount++
        }
    }
}

# ================================================================ 汇总

$totalSource = 0.0
$totalOutput = 0.0
foreach ($item in $completed) {
    $totalSource += $item.SourceMB
    $totalOutput += $item.OutputMB
}

$totalWallSeconds = ((Get-Date) - $startedAt).TotalSeconds
$finishedMediaSec = 0.0
foreach ($item in $completed) { $finishedMediaSec += [double]$item.DurationSec }
$totalSourceBytes = $totalSource * 1MB
$totalOutputBytes = $totalOutput * 1MB
$savedBytes = $totalSourceBytes - $totalOutputBytes
$savedPercent = 0.0
if ($totalSourceBytes -gt 0) { $savedPercent = ($savedBytes / $totalSourceBytes) * 100.0 }
$averageSpeed = 0.0
if ($totalWallSeconds -gt 0) { $averageSpeed = $finishedMediaSec / $totalWallSeconds }

Write-Host ""
Write-Host "== 完成" -ForegroundColor Cyan
if ($aborted) {
    Write-Host "   已按 q 中断，子进程已停止。" -ForegroundColor Yellow
}
Write-Host ("   成功 {0} / 失败 {1} / 未开始 {2}" -f $completed.Count, $failed.Count, ($plan.Count - $completed.Count - $failed.Count))
Write-Host ("   源合计 {0}  ->  输出合计 {1}  ->  节省 {2}（{3:N1}%）" -f (Format-Bytes $totalSourceBytes), (Format-Bytes $totalOutputBytes), (Format-Bytes $savedBytes), $savedPercent)
Write-Host ("   总耗时 {0}（平均 {1:N2} 倍速）" -f (Format-Duration $totalWallSeconds), $averageSpeed)
if ($deletedOriginalCount -gt 0) {
    Write-Host ("   已删除原片 {0} 个，释放 {1}" -f $deletedOriginalCount, (Format-Bytes $deletedOriginalBytes))
}
if ($keptOriginalCount -gt 0) {
    Write-Host ("   保留原片 {0} 个（输出校验未通过或删除失败）" -f $keptOriginalCount) -ForegroundColor Yellow
}
if ($movedSkippedCount -gt 0) {
    Write-Host ("   低码率文件已移入输出目录 {0} 个" -f $movedSkippedCount)
}
Write-Host ("   结束时间 " + (Get-Date -Format "yyyy-MM-dd HH:mm:ss"))
Write-Host ("   日志目录 " + $logDirectory)

if ($failed.Count -gt 0) {
    Write-Host ""
    Write-Host "   失败清单：" -ForegroundColor Red
    foreach ($item in $failed) {
        Write-Host ("    {0,-24} {1}" -f $item.Name, $item.Reason) -ForegroundColor Red
    }
    exit 1
}

if ($aborted) { exit 130 }
exit 0
