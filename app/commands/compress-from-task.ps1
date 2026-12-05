param(
    [string]$TaskFolder,
    [int]$Count,
    [ValidateRange(1, 2)]
    [int]$ParallelCount,
    [ValidateSet("qsv", "nvenc", "amf", "cpu")]
    [string]$Encoder,
    [ValidateSet("aac", "libfdk_aac")]
    [string]$AudioCodec,
    [ValidateSet("yes", "no")]
    [string]$ReplaceOriginalMode,
    [ValidateSet("yes", "no")]
    [string]$KeepBackupMode
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

. (Join-Path -Path $PSScriptRoot -ChildPath "..\core\video-compass-common.ps1")

$global:VideoCompassShutdownRequested = $false
$global:VideoCompassShutdownReason = ""
Clear-VideoCompassActiveTaskContext
Clear-VideoCompassActiveEncodeContext

function Clear-AllVideoCompassProgress {
    Reset-VideoCompassProgressRenderState
    foreach ($progressId in @(1, 2, 21, 22)) {
        try {
            Write-VideoCompassProgress -Id $progressId -Activity "" -Completed
        } catch {
        }
    }
}

Clear-AllVideoCompassProgress

function Save-TaskArtifacts {
    param(
        [Parameter(Mandatory = $true)]
        [string]$TaskFolderPath,

        [Parameter(Mandatory = $true)]
        [object]$TaskObject
    )

    $TaskObject.updatedAt = [DateTime]::UtcNow.ToString("o")
    Save-TaskFile -TaskFolder $TaskFolderPath -Task $TaskObject
    Write-TaskSummary -TaskFolder $TaskFolderPath -Task $TaskObject
}

function New-EncodeScriptArgs {
    param(
        [Parameter(Mandatory = $true)]
        [object]$TaskItem,

        [Parameter(Mandatory = $true)]
        [object]$TaskObject,

        [Parameter(Mandatory = $true)]
        [string]$SelectedAudioCodec,

        [Parameter(Mandatory = $true)]
        [bool]$ReplaceOriginalValue,

        [Parameter(Mandatory = $true)]
        [bool]$KeepBackupValue
    )

    $scriptArgs = @{
        InputPath = $TaskItem.path
        VideoBitrateKbps = [int]$TaskObject.targetKbps
        AudioBitrateKbps = [int]$TaskObject.audioBitrateKbps
        AudioSampleRate = [int]$TaskObject.audioSampleRate
        AudioCodec = $SelectedAudioCodec
        DurationToleranceSec = 2.0
    }

    if ($ReplaceOriginalValue) {
        $scriptArgs.ReplaceOriginal = $true
    }

    if ($KeepBackupValue) {
        $scriptArgs.KeepBackup = $true
    }

    return $scriptArgs
}

function Update-ParallelBatchProgress {
    param(
        [Parameter(Mandatory = $true)]
        [int]$BatchTotalCount,

        [Parameter(Mandatory = $true)]
        [int]$CompletedCount,

        [Parameter(Mandatory = $true)]
        [int]$RunningCount,

        [double]$BatchTotalSizeBytes = 0.0,

        [double]$BatchEstimatedSavedBytes = 0.0,

        [double]$BatchTotalMediaSec = 0.0,

        [double]$BatchCompletedMediaSec = 0.0,

        [AllowEmptyCollection()]
        [object[]]$ActiveWorkers = @(),

        [Parameter(Mandatory = $true)]
        [DateTime]$BatchStartedAtUtc
    )

    if ($BatchTotalCount -le 0) {
        return
    }

    $elapsedSec = [Math]::Max(([DateTime]::UtcNow - $BatchStartedAtUtc).TotalSeconds, 0.001)

    $partialCompletedCount = [double]$CompletedCount
    $partialCompletedMediaSec = [double]$BatchCompletedMediaSec
    foreach ($worker in $ActiveWorkers) {
        $payload = Read-ParallelWorkerPayload -FilePath $worker.ProgressFilePath
        if (-not $payload) {
            continue
        }

        $workerPercent = [Math]::Min([Math]::Max((ConvertTo-DoubleOrZero -Value $payload.percent), 0.0), 100.0)
        $fraction = $workerPercent / 100.0
        $partialCompletedCount += $fraction
        if ($worker.Item -and $worker.Item.PSObject.Properties.Match("durationSec").Count -gt 0) {
            $partialCompletedMediaSec += ([double]$worker.Item.durationSec * $fraction)
        }

    }

    $percent = 0.0
    $etaSec = 0.0
    $etaReady = $false
    if ($BatchTotalMediaSec -gt 0.1) {
        $percent = [Math]::Min(($partialCompletedMediaSec / $BatchTotalMediaSec) * 100.0, 100.0)
        if ($partialCompletedMediaSec -gt 0.1) {
            $mediaRate = $partialCompletedMediaSec / $elapsedSec
            if ($mediaRate -gt 0) {
                $etaSec = [Math]::Max(($BatchTotalMediaSec - $partialCompletedMediaSec) / $mediaRate, 0.0)
            }
        }
        $etaReady = Test-EtaDisplayReady -PercentComplete $percent -ElapsedSec $elapsedSec -ProcessedSec $partialCompletedMediaSec -MinimumPercent 2.0 -MinimumElapsedSec 15.0 -MinimumProcessedSec 15.0
    } else {
        $percent = [Math]::Min((($partialCompletedCount / $BatchTotalCount) * 100.0), 100.0)
        if ($partialCompletedCount -gt 0.1) {
            $avgSecPerItem = $elapsedSec / $partialCompletedCount
            $etaSec = [Math]::Max(($BatchTotalCount - $partialCompletedCount) * $avgSecPerItem, 0.0)
        }
        $etaReady = Test-EtaDisplayReady -PercentComplete $percent -ElapsedSec $elapsedSec -ProcessedSec $partialCompletedCount -MinimumPercent 2.0 -MinimumElapsedSec 15.0 -MinimumProcessedSec 0.2
    }

    $speed = 0.0
    if (($elapsedSec -gt 0) -and ($partialCompletedMediaSec -gt 0.1)) {
        $speed = $partialCompletedMediaSec / $elapsedSec
    }

    $barText = Get-BatchStatusBarText -Percent $percent -CompletedCount $CompletedCount -TotalCount $BatchTotalCount -ProcessedMediaSec $partialCompletedMediaSec -TotalMediaSec $BatchTotalMediaSec -EtaSec $etaSec -EtaReady $etaReady -Speed $speed -SavedBytes $BatchEstimatedSavedBytes
    Write-VideoCompassProgress -Id 2 -Activity "批量压缩任务" -Text $barText -PercentComplete $percent -MinimumPercentDelta 0.1 -HideProgressBar
}

function Write-BatchSelectionSummary {
    param(
        [Parameter(Mandatory = $true)]
        [int]$BatchTotalCount,

        [double]$BatchTotalSizeBytes = 0.0,

        [double]$BatchEstimatedSavedBytes = 0.0
    )

    $summaryText = Get-BatchProgressSummaryText -TotalSizeBytes $BatchTotalSizeBytes -EstimatedSavedBytes $BatchEstimatedSavedBytes
    $message = "本轮待压缩文件数: $BatchTotalCount"
    if (-not [string]::IsNullOrWhiteSpace($summaryText)) {
        $message = ("{0} | {1}" -f $message, $summaryText)
    }

    Write-VideoCompassTuiLog ""
    Write-VideoCompassTuiLog $message -ForegroundColor Cyan
}

function Resolve-WorkerPowerShellPath {
    $candidates = @(
        (Join-Path -Path $PSHOME -ChildPath "powershell.exe"),
        (Join-Path -Path $PSHOME -ChildPath "pwsh.exe")
    )

    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path -LiteralPath $candidate)) {
            return $candidate
        }
    }

    $command = Get-Command powershell.exe -ErrorAction SilentlyContinue
    if ($command) {
        return $command.Source
    }

    $command = Get-Command pwsh.exe -ErrorAction SilentlyContinue
    if ($command) {
        return $command.Source
    }

    throw "找不到可用的 PowerShell 可执行文件。"
}

function New-ParallelWorkerFilePath {
    param(
        [Parameter(Mandatory = $true)]
        [string]$TaskFolderPath,

        [Parameter(Mandatory = $true)]
        [string]$Prefix,

        [Parameter(Mandatory = $true)]
        [int]$SlotId
    )

    $token = [System.Guid]::NewGuid().ToString("N")
    return (Join-Path -Path $TaskFolderPath -ChildPath (".{0}-slot{1}-{2}.json" -f $Prefix, $SlotId, $token))
}

function Read-ParallelWorkerPayload {
    param(
        [Parameter(Mandatory = $true)]
        [string]$FilePath
    )

    if (-not (Test-Path -LiteralPath $FilePath)) {
        return $null
    }

    try {
        return ((Get-Content -LiteralPath $FilePath -Raw -Encoding UTF8) | ConvertFrom-Json)
    } catch {
        return $null
    }
}

function Wait-ForParallelWorkerPayload {
    param(
        [Parameter(Mandatory = $true)]
        [string]$FilePath,

        [int]$RetryCount = 20,

        [int]$DelayMilliseconds = 100
    )

    for ($attempt = 0; $attempt -lt $RetryCount; $attempt++) {
        $payload = Read-ParallelWorkerPayload -FilePath $FilePath
        if ($payload) {
            return $payload
        }

        Start-Sleep -Milliseconds $DelayMilliseconds
    }

    return $null
}

function Clear-ParallelWorkerArtifacts {
    param(
        [Parameter(Mandatory = $true)]
        [object]$Worker
    )

    foreach ($path in @($Worker.ProgressFilePath, $Worker.ResultFilePath)) {
        if (-not [string]::IsNullOrWhiteSpace($path) -and (Test-Path -LiteralPath $path)) {
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }
    }
}

function Update-ParallelWorkerProgressDisplays {
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[object]]$ActiveWorkers,

        [Parameter(Mandatory = $true)]
        [int]$ParallelTotal
    )

    $activeBySlot = @{}
    foreach ($worker in $ActiveWorkers) {
        $activeBySlot[[string]$worker.SlotId] = $worker
    }

    for ($slotId = 1; $slotId -le $ParallelTotal; $slotId++) {
        $progressId = 20 + $slotId
        $slotKey = [string]$slotId
        if (-not $activeBySlot.ContainsKey($slotKey)) {
            Write-VideoCompassProgress -Id $progressId -ParentId 2 -Activity ("槽位 {0}" -f $slotId) -Completed
            continue
        }

        $worker = $activeBySlot[$slotKey]
        $workerName = Get-VideoCompassShortFileName -Path $worker.Item.path -MaxDisplayWidth 24
        $payload = Read-ParallelWorkerPayload -FilePath $worker.ProgressFilePath
        if (-not $payload) {
            $slotText = Get-SlotStatusText -SlotId $slotId -FileName $workerName
            Write-VideoCompassProgress -Id $progressId -ParentId 2 -Activity ("槽位 {0}" -f $slotId) -Text $slotText -PercentComplete 0 -MinimumPercentDelta 0.1 -HideProgressBar
            continue
        }

        $workerPercent = [Math]::Min([Math]::Max((ConvertTo-DoubleOrZero -Value $payload.percent), 0.0), 100.0)
        $workerSpeed = 0.0
        if ($payload.PSObject.Properties.Match("speed").Count -gt 0) {
            $workerSpeed = ConvertTo-DoubleOrZero -Value ([string]$payload.speed)
        }
        $slotText = Get-SlotStatusText -SlotId $slotId -FileName $workerName -Percent $workerPercent -Speed $workerSpeed
        Write-VideoCompassProgress -Id $progressId -ParentId 2 -Activity ("槽位 {0}" -f $slotId) -Text $slotText -PercentComplete $workerPercent -MinimumPercentDelta 0.1 -HideProgressBar
    }
}

function Start-EncodeJobWorker {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ScriptPath,

        [Parameter(Mandatory = $true)]
        [hashtable]$ScriptArgs,

        [Parameter(Mandatory = $true)]
        [string]$WorkingDirectory,

        [Parameter(Mandatory = $true)]
        [string]$TaskFolderPath,

        [Parameter(Mandatory = $true)]
        [int]$SlotId,

        [Parameter(Mandatory = $true)]
        [IntPtr]$HostJobHandle
    )

    $workerPowerShellPath = Resolve-WorkerPowerShellPath
    $workerScriptPath = Get-VideoCompassCommandPath -FileName "invoke-encode-worker.ps1"
    $progressFilePath = New-ParallelWorkerFilePath -TaskFolderPath $TaskFolderPath -Prefix "parallel-progress" -SlotId $SlotId
    $resultFilePath = New-ParallelWorkerFilePath -TaskFolderPath $TaskFolderPath -Prefix "parallel-result" -SlotId $SlotId
    $progressLabel = [System.IO.Path]::GetFileName($ScriptArgs.InputPath)

    $argumentList = New-Object System.Collections.Generic.List[string]
    $argumentList.Add("-NoProfile")
    $argumentList.Add("-ExecutionPolicy")
    $argumentList.Add("Bypass")
    $argumentList.Add("-File")
    $argumentList.Add($workerScriptPath)
    $argumentList.Add("-EncoderScriptPath")
    $argumentList.Add($ScriptPath)
    $argumentList.Add("-InputPath")
    $argumentList.Add([string]$ScriptArgs.InputPath)
    $argumentList.Add("-VideoBitrateKbps")
    $argumentList.Add([string]$ScriptArgs.VideoBitrateKbps)
    $argumentList.Add("-AudioBitrateKbps")
    $argumentList.Add([string]$ScriptArgs.AudioBitrateKbps)
    $argumentList.Add("-AudioSampleRate")
    $argumentList.Add([string]$ScriptArgs.AudioSampleRate)
    $argumentList.Add("-AudioCodec")
    $argumentList.Add([string]$ScriptArgs.AudioCodec)
    $argumentList.Add("-DurationToleranceSec")
    $argumentList.Add(([double]$ScriptArgs.DurationToleranceSec).ToString([System.Globalization.CultureInfo]::InvariantCulture))
    $argumentList.Add("-ProgressFilePath")
    $argumentList.Add($progressFilePath)
    $argumentList.Add("-ResultFilePath")
    $argumentList.Add($resultFilePath)
    $argumentList.Add("-ProgressLabel")
    $argumentList.Add($progressLabel)
    $argumentList.Add("-SupervisorPid")
    $argumentList.Add([string]$PID)
    if ($ScriptArgs.ContainsKey("ReplaceOriginal") -and $ScriptArgs.ReplaceOriginal) {
        $argumentList.Add("-ReplaceOriginal")
    }
    if ($ScriptArgs.ContainsKey("KeepBackup") -and $ScriptArgs.KeepBackup) {
        $argumentList.Add("-KeepBackup")
    }

    $process = Start-Process -FilePath $workerPowerShellPath -ArgumentList (Get-VideoCompassQuotedArgumentString -ArgumentList $argumentList) -WorkingDirectory $WorkingDirectory -WindowStyle Hidden -PassThru
    Add-VideoCompassProcessToJob -JobHandle $HostJobHandle -Process $process

    return [pscustomobject]@{
        Process = $process
        ProgressFilePath = $progressFilePath
        ResultFilePath = $resultFilePath
        SlotId = $SlotId
    }
}

function Update-TaskItemWithEncodeResult {
    param(
        [Parameter(Mandatory = $true)]
        [object]$TaskItem,

        [AllowNull()]
        [object]$EncodeResult
    )

    if (-not $EncodeResult) {
        return
    }

    $shouldUpdatePath = $false
    if ($EncodeResult.PSObject.Properties.Match("ReplacedOriginal").Count -gt 0) {
        $shouldUpdatePath = [bool]$EncodeResult.ReplacedOriginal
    }

    if ($shouldUpdatePath -and $EncodeResult.PSObject.Properties.Match("OutputPath").Count -gt 0 -and -not [string]::IsNullOrWhiteSpace($EncodeResult.OutputPath)) {
        $TaskItem.path = [string]$EncodeResult.OutputPath
    }
}

function Complete-TaskItemSuccess {
    param(
        [Parameter(Mandatory = $true)]
        [object]$TaskItem,

        [Parameter(Mandatory = $true)]
        [object]$TaskObject,

        [Parameter(Mandatory = $true)]
        [string]$TaskFolderPath,

        [Parameter(Mandatory = $true)]
        [string]$SelectedEncoder,

        [Parameter(Mandatory = $true)]
        [bool]$ReplaceOriginalValue,

        [Parameter(Mandatory = $true)]
        [bool]$KeepBackupValue,

        [AllowNull()]
        [object]$EncodeResult
    )

    Update-TaskItemWithEncodeResult -TaskItem $TaskItem -EncodeResult $EncodeResult
    $TaskItem.status = "done"
    $TaskItem.lastAttemptAt = [DateTime]::UtcNow.ToString("o")
    $TaskItem.lastResult = "已使用 $SelectedEncoder 完成处理。"
    $TaskItem.replacedOriginal = $ReplaceOriginalValue
    Save-TaskArtifacts -TaskFolderPath $TaskFolderPath -TaskObject $TaskObject
    Append-HistoryLine -TaskFolder $TaskFolderPath -Line ("{0}`t{1}`t{2}`t{3}`t{4}`t{5}`t{6}`t{7}" -f [DateTime]::UtcNow.ToString("o"), $TaskItem.path, $SelectedEncoder, $TaskObject.targetKbps, "done", $ReplaceOriginalValue, $KeepBackupValue, "已完成")
}

function Complete-TaskItemFailure {
    param(
        [Parameter(Mandatory = $true)]
        [object]$TaskItem,

        [Parameter(Mandatory = $true)]
        [object]$TaskObject,

        [Parameter(Mandatory = $true)]
        [string]$TaskFolderPath,

        [Parameter(Mandatory = $true)]
        [string]$SelectedEncoder,

        [Parameter(Mandatory = $true)]
        [bool]$ReplaceOriginalValue,

        [Parameter(Mandatory = $true)]
        [bool]$KeepBackupValue,

        [Parameter(Mandatory = $true)]
        [string]$FailureMessage
    )

    $TaskItem.status = "failed"
    $TaskItem.lastAttemptAt = [DateTime]::UtcNow.ToString("o")
    $TaskItem.lastResult = $FailureMessage
    $TaskItem.replacedOriginal = $false
    Save-TaskArtifacts -TaskFolderPath $TaskFolderPath -TaskObject $TaskObject
    Append-HistoryLine -TaskFolder $TaskFolderPath -Line ("{0}`t{1}`t{2}`t{3}`t{4}`t{5}`t{6}`t{7}" -f [DateTime]::UtcNow.ToString("o"), $TaskItem.path, $SelectedEncoder, $TaskObject.targetKbps, "failed", $ReplaceOriginalValue, $KeepBackupValue, $FailureMessage)
}

function Reset-TaskItemToPending {
    param(
        [Parameter(Mandatory = $true)]
        [object]$TaskItem,

        [Parameter(Mandatory = $true)]
        [object]$TaskObject,

        [Parameter(Mandatory = $true)]
        [string]$TaskFolderPath,

        [Parameter(Mandatory = $true)]
        [string]$SelectedEncoder,

        [Parameter(Mandatory = $true)]
        [bool]$ReplaceOriginalValue,

        [Parameter(Mandatory = $true)]
        [bool]$KeepBackupValue,

        [Parameter(Mandatory = $true)]
        [string]$Reason
    )

    $TaskItem.status = "pending"
    $TaskItem.lastAttemptAt = [DateTime]::UtcNow.ToString("o")
    $TaskItem.lastResult = $Reason
    $TaskItem.replacedOriginal = $false
    Save-TaskArtifacts -TaskFolderPath $TaskFolderPath -TaskObject $TaskObject
    Append-HistoryLine -TaskFolder $TaskFolderPath -Line ("{0}`t{1}`t{2}`t{3}`t{4}`t{5}`t{6}`t{7}" -f [DateTime]::UtcNow.ToString("o"), $TaskItem.path, $SelectedEncoder, $TaskObject.targetKbps, "interrupted", $ReplaceOriginalValue, $KeepBackupValue, $Reason)
}

function Stop-OrphanedEncodeProcessesForTask {
    param(
        [Parameter(Mandatory = $true)]
        [string]$TaskFolderPath,

        [Parameter(Mandatory = $true)]
        [object]$TaskObject
    )

    $matchedProcessIds = New-Object System.Collections.Generic.HashSet[int]
    $taskFolderLower = $TaskFolderPath.ToLowerInvariant()
    $inputPathsLower = @(
        $TaskObject.items |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_.path) } |
            ForEach-Object { ([string]$_.path).ToLowerInvariant() }
    )

    $candidateProcesses = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
        $_.ProcessId -ne $PID -and
        $_.CommandLine -and
        $_.Name -in @("powershell.exe", "pwsh.exe", "ffmpeg.exe")
    })

    foreach ($processInfo in $candidateProcesses) {
        $commandLineLower = ([string]$processInfo.CommandLine).ToLowerInvariant()
        $shouldStop = $false

        if (($processInfo.Name -in @("powershell.exe", "pwsh.exe")) -and $commandLineLower.Contains("invoke-encode-worker.ps1") -and $commandLineLower.Contains($taskFolderLower)) {
            $shouldStop = $true
        } elseif ($processInfo.Name -eq "ffmpeg.exe") {
            foreach ($inputPathLower in $inputPathsLower) {
                if ($commandLineLower.Contains($inputPathLower)) {
                    $shouldStop = $true
                    break
                }
            }
        }

        if ($shouldStop) {
            [void]$matchedProcessIds.Add([int]$processInfo.ProcessId)
        }
    }

    $stoppedCount = 0
    foreach ($processId in $matchedProcessIds) {
        try {
            Stop-Process -Id $processId -Force -ErrorAction SilentlyContinue
            $stoppedCount++
        } catch {
        }
    }

    return $stoppedCount
}

$taskRoot = Get-TaskRootPath
Ensure-Directory -Path $taskRoot

if (-not $PSBoundParameters.ContainsKey("TaskFolder")) {
    $TaskFolder = Read-RequiredInput -Prompt "任务目录"
}

$resolvedTaskFolder = (Resolve-Path -LiteralPath $TaskFolder).Path

Assert-RequiredVideoTools -RequireFfmpeg -RequireFfprobe
$ffmpegPath = Resolve-ToolPath -CommandName "ffmpeg.exe" -LocalFileName "ffmpeg.exe"

$task = Read-TaskFile -TaskFolder $resolvedTaskFolder
$task.updatedAt = [DateTime]::UtcNow.ToString("o")

$replaceOriginal = $false
$keepBackup = $false
$encoderForRecoveryLog = if ($Encoder) { $Encoder } else { "-" }

$resetProcessingCount = 0
$removedTempFileCount = 0
$removedParallelStateFileCount = 0
$recoveryResult = Invoke-VideoCompassTaskRecovery -TaskFolderPath $resolvedTaskFolder -TaskObject $task -EncoderForRecoveryLog $encoderForRecoveryLog -ReplaceOriginal $replaceOriginal -KeepBackup $keepBackup
$resetProcessingCount = [int]$recoveryResult.ResetProcessingCount
$removedTempFileCount = [int]$recoveryResult.RemovedTempFileCount
$removedParallelStateFileCount = [int]$recoveryResult.RemovedParallelStateFileCount
$removedWatchdogContextCount = [int]$recoveryResult.RemovedWatchdogContextCount
$stoppedOrphanProcessCount = [int]$recoveryResult.StoppedOrphanProcessCount
if ($resetProcessingCount -gt 0) {
    Write-Host ("检测到 {0} 个上次中断的处理中项目，已重置为待处理。" -f $resetProcessingCount) -ForegroundColor Yellow
}
if ($removedTempFileCount -gt 0) {
    Write-Host ("已清理遗留临时文件 {0} 个。" -f $removedTempFileCount) -ForegroundColor Yellow
}
if ($removedParallelStateFileCount -gt 0) {
    Write-Host ("已清理遗留并行状态文件 {0} 个。" -f $removedParallelStateFileCount) -ForegroundColor Yellow
}
if ($removedWatchdogContextCount -gt 0) {
    Write-Host ("已清理遗留 watchdog 目录 {0} 个。" -f $removedWatchdogContextCount) -ForegroundColor Yellow
}
if ($stoppedOrphanProcessCount -gt 0) {
    Write-Host ("已停止遗留编码进程 {0} 个。" -f $stoppedOrphanProcessCount) -ForegroundColor Yellow
}

$pendingAvailableCount = @($task.items | Where-Object { $_.status -eq "pending" }).Count
if ($pendingAvailableCount -eq 0) {
    Write-TaskSummary -TaskFolder $resolvedTaskFolder -Task $task
    Write-Host "没有可处理的待压缩项目。" -ForegroundColor Yellow
    exit 0
}

Clear-AllVideoCompassProgress

if (-not $PSBoundParameters.ContainsKey("Count")) {
    $Count = Read-IntOrDefault -Prompt "本次要处理多少个文件" -DefaultValue $pendingAvailableCount
}

if ($Count -gt $pendingAvailableCount) {
    Write-Host ("输入数量大于待处理总数，已自动按剩余待处理数量 {0} 执行。" -f $pendingAvailableCount) -ForegroundColor Yellow
    $Count = $pendingAvailableCount
}

if (-not $PSBoundParameters.ContainsKey("ParallelCount")) {
    $ParallelCount = Read-IntOrDefault -Prompt "并行任务数（当前支持 1 或 2）" -DefaultValue 1
}

if ($ParallelCount -notin @(1, 2)) {
    throw "并行任务数当前只支持 1 或 2。"
}

if (-not $PSBoundParameters.ContainsKey("Encoder")) {
    Write-Host "请选择编码器：" -ForegroundColor Cyan
    $Encoder = Read-MenuChoiceOrDefault -Prompt "输入编号" -Options @{
        "1" = "qsv"
        "2" = "nvenc"
        "3" = "amf"
        "4" = "cpu"
    } -DefaultKey "1"
}

if (-not $PSBoundParameters.ContainsKey("AudioCodec")) {
    $AudioCodec = Read-ChoiceOrDefault -Prompt "音频编码器" -Choices @("aac", "libfdk_aac") -DefaultValue "aac"
}

Assert-AudioCodecSupported -FfmpegPath $ffmpegPath -AudioCodec $AudioCodec

if (($Encoder -eq "nvenc") -and ($ParallelCount -gt 1)) {
    Write-Host "提示: NVENC 双并行会同时占用两路编码任务，建议先确认显卡驱动和显存稳定；脚本会为每个任务单独创建临时输出文件。" -ForegroundColor Yellow
}

if (-not $PSBoundParameters.ContainsKey("ReplaceOriginalMode")) {
    $ReplaceOriginalMode = if (Read-YesNoOrDefault -Prompt "压缩成功后是否替换原文件" -DefaultValue $true) { "yes" } else { "no" }
}

if (-not $PSBoundParameters.ContainsKey("KeepBackupMode")) {
    $KeepBackupMode = if (Read-YesNoOrDefault -Prompt "替换原文件时是否保留备份" -DefaultValue $false) { "yes" } else { "no" }
}

$replaceOriginal = ($ReplaceOriginalMode -eq "yes")
$keepBackup = ($KeepBackupMode -eq "yes")
$task.encoderPreference = $Encoder

$pendingItems = @($task.items | Where-Object { $_.status -eq "pending" } | Select-Object -First $Count)
if (-not $pendingItems -or $pendingItems.Count -eq 0) {
    Write-TaskSummary -TaskFolder $resolvedTaskFolder -Task $task
    Write-Host "没有可处理的待压缩项目。" -ForegroundColor Yellow
    exit 0
}

$encoderScriptByName = @{
    qsv = Get-VideoCompassCommandPath -FileName "encode-hevc-qsv-ffmpeg.ps1"
    nvenc = Get-VideoCompassCommandPath -FileName "encode-hevc-nvenc-ffmpeg.ps1"
    amf = Get-VideoCompassCommandPath -FileName "encode-hevc-amf-ffmpeg.ps1"
    cpu = Get-VideoCompassCommandPath -FileName "encode-hevc-cpu-ffmpeg.ps1"
}

$encoderScriptPath = $encoderScriptByName[$Encoder]
if (-not (Test-Path -LiteralPath $encoderScriptPath)) {
    throw "找不到编码脚本: $encoderScriptPath"
}

$batchTotalCount = $pendingItems.Count
$batchTotalSizeBytes = Get-SumOrZero -Items $pendingItems -PropertyName "sizeBytes"
$batchEstimatedSavedBytes = Get-SumOrZero -Items $pendingItems -PropertyName "estimatedSavedBytes"
$batchTotalMediaSec = Get-SumOrZero -Items $pendingItems -PropertyName "durationSec"
$batchCompletedMediaSec = 0.0
$batchStartedAtUtc = [DateTime]::UtcNow
$processed = 0
$failedCount = 0
$skippedCount = 0
$workingDirectory = Get-VideoCompassProjectRoot
$parallelWorkerHostJobHandle = [IntPtr]::Zero

$env:VIDEO_COMPASS_BATCH_TOTAL_SIZE_BYTES = $batchTotalSizeBytes.ToString([System.Globalization.CultureInfo]::InvariantCulture)
$env:VIDEO_COMPASS_BATCH_ESTIMATED_SAVED_BYTES = $batchEstimatedSavedBytes.ToString([System.Globalization.CultureInfo]::InvariantCulture)
$env:VIDEO_COMPASS_TEXT_ONLY_MAIN_PROGRESS = "1"

Initialize-VideoCompassTui -WorkerCount $ParallelCount

if ($ParallelCount -eq 1) {
    $batchIndex = 0
    foreach ($item in $pendingItems) {
        $batchIndex++

        if ($batchIndex -eq 1) {
            Write-BatchSelectionSummary -BatchTotalCount $batchTotalCount -BatchTotalSizeBytes $batchTotalSizeBytes -BatchEstimatedSavedBytes $batchEstimatedSavedBytes
        }

        $itemStartedAt = Get-Date
        $sourceKbps = 0.0
        if ($item.PSObject.Properties.Match("videoBitrateKbps").Count -gt 0) {
            $sourceKbps = [double]$item.videoBitrateKbps
        }
        Write-VideoCompassTuiLog (Get-EncodeStartLogLine -Path $item.path -SourceKbps $sourceKbps -TargetKbps $task.targetKbps -DurationSec ([double]$item.durationSec)) -ForegroundColor Cyan

        $env:VIDEO_COMPASS_BATCH_TOTAL_COUNT = [string]$batchTotalCount
        $env:VIDEO_COMPASS_BATCH_CURRENT_INDEX = [string]$batchIndex
        $env:VIDEO_COMPASS_BATCH_TOTAL_MEDIA_SEC = $batchTotalMediaSec.ToString([System.Globalization.CultureInfo]::InvariantCulture)
        $env:VIDEO_COMPASS_BATCH_COMPLETED_MEDIA_SEC = $batchCompletedMediaSec.ToString([System.Globalization.CultureInfo]::InvariantCulture)
        $env:VIDEO_COMPASS_BATCH_STARTED_AT_UTC = $batchStartedAtUtc.ToString("o")
        $env:VIDEO_COMPASS_CURRENT_FILE_PATH = $item.path

        if (-not (Test-Path -LiteralPath $item.path)) {
            $item.status = "skipped"
            $item.lastAttemptAt = [DateTime]::UtcNow.ToString("o")
            $item.lastResult = "源文件已不存在。"
            Save-TaskArtifacts -TaskFolderPath $resolvedTaskFolder -TaskObject $task
            Append-HistoryLine -TaskFolder $resolvedTaskFolder -Line ("{0}`t{1}`t{2}`t{3}`t{4}`t{5}`t{6}`t{7}" -f [DateTime]::UtcNow.ToString("o"), $item.path, $Encoder, $task.targetKbps, "skipped", $replaceOriginal, $keepBackup, "源文件不存在")
            $skippedCount++
            $batchCompletedMediaSec += [double]$item.durationSec
            continue
        }

        $item.status = "processing"
        $item.lastAttemptAt = [DateTime]::UtcNow.ToString("o")
        $item.lastResult = "正在使用 $Encoder 处理。"
        Save-TaskArtifacts -TaskFolderPath $resolvedTaskFolder -TaskObject $task
        Set-VideoCompassActiveTaskContext -TaskFolder $resolvedTaskFolder -Task $task -Item $item -Encoder $Encoder -ReplaceOriginal:$replaceOriginal -KeepBackup:$keepBackup

        try {
            $scriptArgs = New-EncodeScriptArgs -TaskItem $item -TaskObject $task -SelectedAudioCodec $AudioCodec -ReplaceOriginalValue $replaceOriginal -KeepBackupValue $keepBackup
            $encodeResult = & $encoderScriptPath @scriptArgs

            if ($global:VideoCompassShutdownRequested) {
                throw ($global:VideoCompassShutdownReason)
            }

            $finalEncodeResult = $encodeResult | Select-Object -Last 1
            Complete-TaskItemSuccess -TaskItem $item -TaskObject $task -TaskFolderPath $resolvedTaskFolder -SelectedEncoder $Encoder -ReplaceOriginalValue $replaceOriginal -KeepBackupValue $keepBackup -EncodeResult $finalEncodeResult
            $processed++

            $outputBytes = 0.0
            if ($finalEncodeResult -and ($finalEncodeResult.PSObject.Properties.Match("OutputPath").Count -gt 0)) {
                $outputPath = [string]$finalEncodeResult.OutputPath
                if ((-not [string]::IsNullOrWhiteSpace($outputPath)) -and (Test-Path -LiteralPath $outputPath)) {
                    $outputBytes = (Get-Item -LiteralPath $outputPath).Length
                }
            }
            Write-VideoCompassTuiLog (Get-EncodeDoneLogLine -Path $item.path -SourceBytes ([double]$item.sizeBytes) -OutputBytes $outputBytes -ElapsedSec ((Get-Date) - $itemStartedAt).TotalSeconds) -ForegroundColor Green
        } catch {
            if ($global:VideoCompassShutdownRequested) {
                Write-VideoCompassTuiLog ("[中断] " + (Get-PaddedShortName -Path $item.path) + "  已重置为待处理") -ForegroundColor Yellow
                break
            }

            Complete-TaskItemFailure -TaskItem $item -TaskObject $task -TaskFolderPath $resolvedTaskFolder -SelectedEncoder $Encoder -ReplaceOriginalValue $replaceOriginal -KeepBackupValue $keepBackup -FailureMessage $_.Exception.Message
            $failedCount++
            Write-VideoCompassTuiLog (Get-EncodeFailureLogLine -Path $item.path -Message $_.Exception.Message) -ForegroundColor Red
        } finally {
            Clear-VideoCompassActiveTaskContext
            Remove-Item Env:VIDEO_COMPASS_CURRENT_FILE_PATH -ErrorAction SilentlyContinue
            $batchCompletedMediaSec += [double]$item.durationSec
        }
    }
} else {
    $jobQueue = [System.Collections.Queue]::new()
    foreach ($item in $pendingItems) {
        $jobQueue.Enqueue($item)
    }

    $availableSlots = [System.Collections.Queue]::new()
    for ($slotId = 1; $slotId -le $ParallelCount; $slotId++) {
        $availableSlots.Enqueue($slotId)
    }

    $activeWorkers = New-Object System.Collections.Generic.List[object]
    $launchIndex = 0
    $parallelWorkerHostJobHandle = New-VideoCompassKillOnCloseJob

    try {
        while ($jobQueue.Count -gt 0 -or $activeWorkers.Count -gt 0) {
            while (($activeWorkers.Count -lt $ParallelCount) -and ($jobQueue.Count -gt 0)) {
                $item = $jobQueue.Dequeue()
                $launchIndex++

                if (-not (Test-Path -LiteralPath $item.path)) {
                    $item.status = "skipped"
                    $item.lastAttemptAt = [DateTime]::UtcNow.ToString("o")
                    $item.lastResult = "源文件已不存在。"
                    Save-TaskArtifacts -TaskFolderPath $resolvedTaskFolder -TaskObject $task
                    Append-HistoryLine -TaskFolder $resolvedTaskFolder -Line ("{0}`t{1}`t{2}`t{3}`t{4}`t{5}`t{6}`t{7}" -f [DateTime]::UtcNow.ToString("o"), $item.path, $Encoder, $task.targetKbps, "skipped", $replaceOriginal, $keepBackup, "源文件不存在")
                    $skippedCount++
                    continue
                }

                $slotId = [int]$availableSlots.Dequeue()

                if ($launchIndex -eq 1) {
                    Write-BatchSelectionSummary -BatchTotalCount $batchTotalCount -BatchTotalSizeBytes $batchTotalSizeBytes -BatchEstimatedSavedBytes $batchEstimatedSavedBytes
                }

                $sourceKbps = 0.0
                if ($item.PSObject.Properties.Match("videoBitrateKbps").Count -gt 0) {
                    $sourceKbps = [double]$item.videoBitrateKbps
                }
                Write-VideoCompassTuiLog (Get-EncodeStartLogLine -Path $item.path -SourceKbps $sourceKbps -TargetKbps $task.targetKbps -DurationSec ([double]$item.durationSec)) -ForegroundColor Cyan

                $item.status = "processing"
                $item.lastAttemptAt = [DateTime]::UtcNow.ToString("o")
                $item.lastResult = "正在使用 $Encoder 并行处理。"
                Save-TaskArtifacts -TaskFolderPath $resolvedTaskFolder -TaskObject $task

                $scriptArgs = New-EncodeScriptArgs -TaskItem $item -TaskObject $task -SelectedAudioCodec $AudioCodec -ReplaceOriginalValue $replaceOriginal -KeepBackupValue $keepBackup
                $workerRuntime = Start-EncodeJobWorker -ScriptPath $encoderScriptPath -ScriptArgs $scriptArgs -WorkingDirectory $workingDirectory -TaskFolderPath $resolvedTaskFolder -SlotId $slotId -HostJobHandle $parallelWorkerHostJobHandle
                $activeWorkers.Add([pscustomobject]@{
                    Process = $workerRuntime.Process
                    ProgressFilePath = $workerRuntime.ProgressFilePath
                    ResultFilePath = $workerRuntime.ResultFilePath
                    SlotId = $slotId
                    Item = $item
                    StartedAt = Get-Date
                })
            }

            $completedCount = $processed + $failedCount + $skippedCount
            Update-ParallelBatchProgress -BatchTotalCount $batchTotalCount -CompletedCount $completedCount -RunningCount $activeWorkers.Count -BatchTotalSizeBytes $batchTotalSizeBytes -BatchEstimatedSavedBytes $batchEstimatedSavedBytes -BatchTotalMediaSec $batchTotalMediaSec -BatchCompletedMediaSec $batchCompletedMediaSec -ActiveWorkers ($activeWorkers.ToArray()) -BatchStartedAtUtc $batchStartedAtUtc
            Update-ParallelWorkerProgressDisplays -ActiveWorkers $activeWorkers -ParallelTotal $ParallelCount

            if (Test-VideoCompassAbortKeyPressed) {
                Request-VideoCompassShutdown -Reason "用户按 q 中断"
            }

            if ($global:VideoCompassShutdownRequested) {
                if ($parallelWorkerHostJobHandle -ne [IntPtr]::Zero) {
                    try {
                        Close-VideoCompassJobHandle -JobHandle $parallelWorkerHostJobHandle
                    } catch {
                    }
                    $parallelWorkerHostJobHandle = [IntPtr]::Zero
                }

                [void](Stop-OrphanedEncodeProcessesForTask -TaskFolderPath $resolvedTaskFolder -TaskObject $task)

                foreach ($worker in $activeWorkers.ToArray()) {
                    Reset-TaskItemToPending -TaskItem $worker.Item -TaskObject $task -TaskFolderPath $resolvedTaskFolder -SelectedEncoder $Encoder -ReplaceOriginalValue $replaceOriginal -KeepBackupValue $keepBackup -Reason "父任务中断，已重置为待处理。"
                    Clear-ParallelWorkerArtifacts -Worker $worker
                    Write-VideoCompassProgress -Id (20 + $worker.SlotId) -Activity ("并行任务槽位 {0}" -f $worker.SlotId) -Completed
                }

                $activeWorkers.Clear()
                break
            }

            $completedWorkers = @()
            foreach ($worker in $activeWorkers.ToArray()) {
                if ($worker.Process.HasExited) {
                    $completedWorkers += $worker
                }
            }

            if ($completedWorkers.Count -eq 0) {
                Start-Sleep -Milliseconds 500
                continue
            }

            foreach ($worker in $completedWorkers) {
                $resultObject = Wait-ForParallelWorkerPayload -FilePath $worker.ResultFilePath
                if ($resultObject -and $resultObject.Success) {
                    Complete-TaskItemSuccess -TaskItem $worker.Item -TaskObject $task -TaskFolderPath $resolvedTaskFolder -SelectedEncoder $Encoder -ReplaceOriginalValue $replaceOriginal -KeepBackupValue $keepBackup -EncodeResult $resultObject
                    $processed++
                    $batchCompletedMediaSec += [double]$worker.Item.durationSec

                    $outputBytes = 0.0
                    if ($resultObject.PSObject.Properties.Match("OutputPath").Count -gt 0) {
                        $outputPath = [string]$resultObject.OutputPath
                        if ((-not [string]::IsNullOrWhiteSpace($outputPath)) -and (Test-Path -LiteralPath $outputPath)) {
                            $outputBytes = (Get-Item -LiteralPath $outputPath).Length
                        }
                    }
                    Write-VideoCompassTuiLog (Get-EncodeDoneLogLine -Path $worker.Item.path -SourceBytes ([double]$worker.Item.sizeBytes) -OutputBytes $outputBytes -ElapsedSec ((Get-Date) - $worker.StartedAt).TotalSeconds) -ForegroundColor Green
                } else {
                    $message = "编码任务失败。"
                    if ($resultObject -and $resultObject.Message) {
                        $message = [string]$resultObject.Message
                    } elseif ($worker.Process.ExitCode -ne 0) {
                        $message = ("编码工作进程退出码 {0}" -f $worker.Process.ExitCode)
                    }

                    Complete-TaskItemFailure -TaskItem $worker.Item -TaskObject $task -TaskFolderPath $resolvedTaskFolder -SelectedEncoder $Encoder -ReplaceOriginalValue $replaceOriginal -KeepBackupValue $keepBackup -FailureMessage $message
                    $failedCount++
                    $batchCompletedMediaSec += [double]$worker.Item.durationSec
                    Write-VideoCompassTuiLog (Get-EncodeFailureLogLine -Path $worker.Item.path -Message $message) -ForegroundColor Red
                }

                Write-VideoCompassProgress -Id (20 + $worker.SlotId) -Activity ("并行任务槽位 {0}" -f $worker.SlotId) -Completed
                Clear-ParallelWorkerArtifacts -Worker $worker
                $availableSlots.Enqueue($worker.SlotId)
                [void]$activeWorkers.Remove($worker)
            }
        }
    } finally {
        if ($parallelWorkerHostJobHandle -ne [IntPtr]::Zero) {
            try {
                Close-VideoCompassJobHandle -JobHandle $parallelWorkerHostJobHandle
            } catch {
            }
        }
    }
}

if ($global:VideoCompassShutdownRequested) {
    [void](Invoke-VideoCompassTaskRecovery -TaskFolderPath $resolvedTaskFolder -TaskObject $task)
}

Write-VideoCompassProgress -Id 1 -Activity "正在压缩当前文件" -Completed
Write-VideoCompassProgress -Id 2 -Activity "批量压缩任务" -Completed
Write-VideoCompassProgress -Id 21 -Activity "并行任务槽位 1" -Completed
Write-VideoCompassProgress -Id 22 -Activity "并行任务槽位 2" -Completed

Remove-Item Env:VIDEO_COMPASS_BATCH_TOTAL_COUNT -ErrorAction SilentlyContinue
Remove-Item Env:VIDEO_COMPASS_BATCH_CURRENT_INDEX -ErrorAction SilentlyContinue
Remove-Item Env:VIDEO_COMPASS_BATCH_TOTAL_MEDIA_SEC -ErrorAction SilentlyContinue
Remove-Item Env:VIDEO_COMPASS_BATCH_COMPLETED_MEDIA_SEC -ErrorAction SilentlyContinue
Remove-Item Env:VIDEO_COMPASS_BATCH_STARTED_AT_UTC -ErrorAction SilentlyContinue
Remove-Item Env:VIDEO_COMPASS_BATCH_TOTAL_SIZE_BYTES -ErrorAction SilentlyContinue
Remove-Item Env:VIDEO_COMPASS_BATCH_ESTIMATED_SAVED_BYTES -ErrorAction SilentlyContinue
Remove-Item Env:VIDEO_COMPASS_TEXT_ONLY_MAIN_PROGRESS -ErrorAction SilentlyContinue

$remainingPending = @($task.items | Where-Object { $_.status -eq "pending" }).Count

Write-VideoCompassTuiLog ""
Write-VideoCompassTuiLog "本次完成数量: $processed"
Write-VideoCompassTuiLog "本次失败数量: $failedCount"
Write-VideoCompassTuiLog "本次跳过数量: $skippedCount"
Write-VideoCompassTuiLog "剩余待处理数量: $remainingPending"
Write-VideoCompassTuiLog "任务目录: $resolvedTaskFolder"

Reset-VideoCompassTui

if ($global:VideoCompassShutdownRequested) {
    Write-Host "压缩已中断（按 q），返回主菜单。" -ForegroundColor Yellow
}
