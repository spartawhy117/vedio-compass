param(
    [string]$SourceDirectory = 'D:\hx\movie\watched\encode',
    [string]$DestinationDirectory = 'E:\entertament\hx\movie',
    [switch]$KeepOriginals,
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$supportedExtensions = @('.mp4', '.mkv')

function Format-Size {
    param([double]$Bytes)
    if ($Bytes -ge 1GB) { return ("{0:N2} GB" -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ("{0:N1} MB" -f ($Bytes / 1MB)) }
    return ("{0:N0} KB" -f ($Bytes / 1KB))
}

function Format-Eta {
    param([double]$Seconds)
    if ($Seconds -le 0 -or [double]::IsNaN($Seconds) -or [double]::IsInfinity($Seconds)) { return '--' }
    if ($Seconds -lt 60) { return ("约 {0:N0} 秒" -f $Seconds) }
    if ($Seconds -lt 3600) { return ("约 {0:N0} 分钟" -f [Math]::Round($Seconds / 60)) }
    return ("约 {0:N1} 小时" -f ($Seconds / 3600))
}

function Get-FileLengthShared {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return 0.0 }
    try {
        $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try { return [double]$stream.Length } finally { $stream.Dispose() }
    } catch {
        return 0.0
    }
}

if (-not (Test-Path -LiteralPath $SourceDirectory -PathType Container)) {
    throw ("源目录不存在: " + $SourceDirectory)
}
if (-not (Test-Path -LiteralPath $DestinationDirectory -PathType Container)) {
    throw ("目标目录不存在: " + $DestinationDirectory + "，请确认外置盘已接入。")
}

$sourceRoot = (Resolve-Path -LiteralPath $SourceDirectory).Path
$files = @(
    Get-ChildItem -LiteralPath $sourceRoot -File |
        Where-Object { $supportedExtensions -contains $_.Extension.ToLowerInvariant() } |
        Sort-Object Name
)

Write-Host ""
Write-Host ("源目录  : " + $sourceRoot)
Write-Host ("目标目录: " + $DestinationDirectory)
Write-Host ("文件数  : " + $files.Count + " 个（mp4 / mkv）")

if ($files.Count -eq 0) {
    Write-Host ""
    Write-Host "没有需要拷贝的影片。" -ForegroundColor Green
    exit 0
}

$totalBytes = 0.0
foreach ($file in $files) { $totalBytes += $file.Length }

$copyText = "复制后删除源文件"
if ($KeepOriginals) { $copyText = "保留源文件" }
Write-Host ("总量    : " + (Format-Size $totalBytes))
Write-Host ("策略    : " + $copyText)

if ($DryRun) {
    Write-Host ""
    Write-Host "  -DryRun 模式，清单如下（不会执行）：" -ForegroundColor Yellow
    foreach ($file in $files) {
        Write-Host ("    {0,-32} {1}" -f $file.Name, (Format-Size $file.Length))
    }
    Write-Host ""
    exit 0
}

Write-Host ""
Write-Host "开始拷贝，按 Ctrl+C 可中断" -ForegroundColor Cyan
Write-Host ""

$logPath = Join-Path $env:TEMP ('robocopy-' + [guid]::NewGuid().ToString('N') + '.log')
$lineWidth = 100
try { $lineWidth = [Math]::Max([Console]::WindowWidth - 2, 60) } catch { }

$stopwatch = [Diagnostics.Stopwatch]::StartNew()
$doneBytes = 0.0
$index = 0
$failed = @()

foreach ($file in $files) {
    $index++
    $destinationPath = Join-Path -Path $DestinationDirectory -ChildPath $file.Name

    $robocopyArgs = @(
        $sourceRoot
        $DestinationDirectory
        $file.Name
        '/R:2'
        '/W:5'
        '/FFT'
        '/XJ'
        '/NP'
        '/NFL'
        '/NDL'
        '/NJH'
        '/NJS'
    )
    if (-not $KeepOriginals) { $robocopyArgs += '/MOV' }

    $process = Start-Process -FilePath 'robocopy' -ArgumentList $robocopyArgs -NoNewWindow -PassThru -RedirectStandardOutput $logPath -RedirectStandardError ($logPath + '.err')

    while (-not $process.HasExited) {
        $currentBytes = Get-FileLengthShared -Path $destinationPath
        $transferred = $doneBytes + $currentBytes

        $elapsed = $stopwatch.Elapsed.TotalSeconds
        $etaText = '--'
        if ($elapsed -gt 1 -and $transferred -gt 0) {
            $rate = $transferred / $elapsed
            if ($rate -gt 0) {
                $etaText = Format-Eta -Seconds (($totalBytes - $transferred) / $rate)
            }
        }

        $line = "第 {0}/{1} 个  {2,-24} 已传 {3} / {4}  剩余 {5}" -f $index, $files.Count, $file.Name, (Format-Size $transferred), (Format-Size $totalBytes), $etaText
        if ($line.Length -lt $lineWidth) { $line = $line.PadRight($lineWidth) }
        try { [Console]::Write([string][char]13 + $line) } catch { }

        Start-Sleep -Milliseconds 400
    }

    $process.WaitForExit()
    $exitCode = $process.ExitCode

    if ($exitCode -ge 8) {
        $failed += [pscustomobject]@{ Name = $file.Name; Code = $exitCode }
        $doneBytes += 0.0
    } else {
        $doneBytes += $file.Length
    }

    $finalLine = "第 {0}/{1} 个  {2,-24} 已传 {3} / {4}" -f $index, $files.Count, $file.Name, (Format-Size $doneBytes), (Format-Size $totalBytes)
    if ($finalLine.Length -lt $lineWidth) { $finalLine = $finalLine.PadRight($lineWidth) }
    try { [Console]::Write([string][char]13 + $finalLine + [string][char]10) } catch { }
}

$stopwatch.Stop()

Write-Host ""
Write-Host "== 完成" -ForegroundColor Cyan
Write-Host ("   成功 {0} / 失败 {1}" -f ($files.Count - $failed.Count), $failed.Count)
Write-Host ("   已传 {0}，耗时 {1}" -f (Format-Size $doneBytes), (Format-Eta -Seconds $stopwatch.Elapsed.TotalSeconds).Replace('约 ', ''))

if ($failed.Count -gt 0) {
    Write-Host ""
    Write-Host "   失败清单：" -ForegroundColor Red
    foreach ($item in $failed) {
        Write-Host ("    {0,-32} robocopy 退出码 {1}" -f $item.Name, $item.Code) -ForegroundColor Red
    }
    Write-Host ""
    Write-Host ("   Robocopy 日志已保留: " + $logPath) -ForegroundColor Yellow
    Write-Host "   失败的文件仍留在源目录，可直接重跑。" -ForegroundColor Yellow
    exit 1
}

Remove-Item -LiteralPath $logPath -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath ($logPath + '.err') -Force -ErrorAction SilentlyContinue

exit 0
