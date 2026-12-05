param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$InputPath,

    [Parameter(Position = 1)]
    [string]$OutputPath,

    [int]$VideoBitrateKbps = 3500,
    [int]$AudioBitrateKbps = 320,
    [int]$AudioSampleRate = 48000,
    [ValidateSet("aac", "libfdk_aac")]
    [string]$AudioCodec = "aac",
    [switch]$ReplaceOriginal,
    [switch]$KeepBackup,
    [double]$DurationToleranceSec = 2.0,
    [switch]$NoHardwareDecode
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

. (Join-Path -Path $PSScriptRoot -ChildPath "..\core\video-compass-common.ps1")

$ffmpegPath = Resolve-ToolPath -CommandName "ffmpeg.exe" -LocalFileName "ffmpeg.exe"
$ffprobePath = Resolve-ToolPath -CommandName "ffprobe.exe" -LocalFileName "ffprobe.exe"

$videoArguments = @(
    "-c:v", "hevc_qsv"
    "-b:v", ("{0}k" -f $VideoBitrateKbps)
    "-profile:v", "main"
    "-preset:v", "veryfast"
    "-async_depth", "30"
    "-look_ahead", "0"
)

# 核显解码：把解码也交给 QSV，帧全程留在显存，比软解再快约 10%。
# 只对核显能解的编码启用，其余情况退回软件解码，避免把特殊片源直接判死。
$hardwareDecodableCodecs = @("h264", "hevc", "vp9", "av1", "mpeg2video")

$sourceCodec = ""
$sourceInfo = Get-VideoInfo -ProbePath $ffprobePath -FilePath $InputPath
if ($sourceInfo) {
    $sourceCodec = [string]$sourceInfo.VideoCodec
}

$useHardwareDecode = $false
if ($NoHardwareDecode) {
    Write-Host "已按参数要求使用软件解码。" -ForegroundColor DarkGray
} elseif ($hardwareDecodableCodecs -contains $sourceCodec) {
    $useHardwareDecode = $true
    Write-Host ("核显解码已启用（源编码 {0}）。" -f $sourceCodec) -ForegroundColor DarkGray
} else {
    $codecLabel = $sourceCodec
    if ([string]::IsNullOrWhiteSpace($codecLabel)) {
        $codecLabel = "未知"
    }
    Write-Host ("源编码 {0} 不在核显解码支持范围内，使用软件解码。" -f $codecLabel) -ForegroundColor DarkGray
}

$workflowArguments = @{
    FfmpegPath = $ffmpegPath
    ProbePath = $ffprobePath
    InputPath = $InputPath
    OutputPath = $OutputPath
    VideoArguments = $videoArguments
    DefaultSuffix = "ffmpeg_qsv"
    AudioBitrateKbps = $AudioBitrateKbps
    AudioSampleRate = $AudioSampleRate
    AudioCodec = $AudioCodec
    ReplaceOriginal = [bool]$ReplaceOriginal
    KeepBackup = [bool]$KeepBackup
    DurationToleranceSec = $DurationToleranceSec
}

$result = $null

if ($useHardwareDecode) {
    $workflowArguments["InputArguments"] = @("-hwaccel", "qsv", "-hwaccel_output_format", "qsv")
    try {
        $result = Invoke-EncodeWorkflow @workflowArguments
    } catch {
        $hardwareDecodeError = $_.Exception.Message
        Write-Host ("核显解码失败，改用软件解码重试：{0}" -f $hardwareDecodeError) -ForegroundColor Yellow
        $workflowArguments.Remove("InputArguments")
        $result = Invoke-EncodeWorkflow @workflowArguments
    }
} else {
    $result = Invoke-EncodeWorkflow @workflowArguments
}

Write-Host "输出文件: $($result.OutputPath)" -ForegroundColor Green
if ($result.BackupPath) {
    Write-Host "备份文件: $($result.BackupPath)" -ForegroundColor Yellow
}

$result
