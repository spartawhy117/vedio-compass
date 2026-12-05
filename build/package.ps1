param(
    [string]$Version,
    [string]$OutputDirectory,
    [switch]$Force,
    [switch]$SkipArchive,
    [switch]$SkipSyntaxCheck
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Write-Section {
    param([string]$Message)
    Write-Host ""
    Write-Host ("== " + $Message) -ForegroundColor Cyan
}

function Write-Detail {
    param([string]$Message)
    Write-Host ("   " + $Message)
}

function Write-WarningLine {
    param([string]$Message)
    Write-Host ("[警告] " + $Message) -ForegroundColor Yellow
}

function Get-RelativePathText {
    param(
        [Parameter(Mandatory = $true)][string]$BasePath,
        [Parameter(Mandatory = $true)][string]$FullPath
    )

    return $FullPath.Substring($BasePath.Length + 1).Replace("\", "/")
}

function Get-Sha256Hex {
    param([Parameter(Mandatory = $true)][string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

function New-PackageArchive {
    param(
        [Parameter(Mandatory = $true)][string]$PackageDirectory,
        [Parameter(Mandatory = $true)][string]$RootName,
        [Parameter(Mandatory = $true)][string]$DestinationPath
    )

    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
    Add-Type -AssemblyName System.IO.Compression -ErrorAction Stop

    $fixedTimestamp = [DateTime]::new(1980, 1, 2, 0, 0, 0, [DateTimeKind]::Local)

    $directoryEntries = @(
        Get-ChildItem -LiteralPath $PackageDirectory -Recurse -Directory |
            ForEach-Object { Get-RelativePathText -BasePath $PackageDirectory -FullPath $_.FullName } |
            Sort-Object
    )
    $fileEntries = @(
        Get-ChildItem -LiteralPath $PackageDirectory -Recurse -File |
            ForEach-Object { Get-RelativePathText -BasePath $PackageDirectory -FullPath $_.FullName } |
            Sort-Object
    )

    $entryNames = New-Object System.Collections.Generic.List[string]
    $entryNames.Add($RootName + "/")
    foreach ($directoryEntry in $directoryEntries) {
        $entryNames.Add($RootName + "/" + $directoryEntry + "/")
    }
    foreach ($fileEntry in $fileEntries) {
        $entryNames.Add($RootName + "/" + $fileEntry)
    }

    $archiveStream = [System.IO.File]::Open($DestinationPath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::ReadWrite)
    try {
        $archive = New-Object System.IO.Compression.ZipArchive($archiveStream, [System.IO.Compression.ZipArchiveMode]::Create)
        try {
            foreach ($entryName in $entryNames) {
                $entry = $archive.CreateEntry($entryName, [System.IO.Compression.CompressionLevel]::Optimal)
                try {
                    $entry.LastWriteTime = [DateTimeOffset]$fixedTimestamp
                } catch {
                }

                if ($entryName.EndsWith("/")) {
                    continue
                }

                $relativePath = $entryName.Substring($RootName.Length + 1).Replace("/", "\")
                $sourcePath = Join-Path -Path $PackageDirectory -ChildPath $relativePath
                $inputStream = $null
                $outputStream = $null
                try {
                    $inputStream = [System.IO.File]::OpenRead($sourcePath)
                    $outputStream = $entry.Open()
                    $inputStream.CopyTo($outputStream)
                } finally {
                    if ($outputStream) { $outputStream.Dispose() }
                    if ($inputStream) { $inputStream.Dispose() }
                }
            }
        } finally {
            $archive.Dispose()
        }
    } finally {
        $archiveStream.Dispose()
    }

    return @($directoryEntries.Count, $fileEntries.Count)
}

function Test-PackageArchive {
    param(
        [Parameter(Mandatory = $true)][string]$ArchivePath,
        [Parameter(Mandatory = $true)][string]$RootName,
        [Parameter(Mandatory = $true)][string]$PackageDirectory
    )

    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop

    $failures = New-Object System.Collections.Generic.List[string]
    $expectedFiles = @(
        Get-ChildItem -LiteralPath $PackageDirectory -Recurse -File |
            ForEach-Object { Get-RelativePathText -BasePath $PackageDirectory -FullPath $_.FullName } |
            Sort-Object
    )
    $expectedSet = @{}
    foreach ($expectedFile in $expectedFiles) {
        $expectedSet[$expectedFile] = $true
    }

    $archive = [System.IO.Compression.ZipFile]::OpenRead($ArchivePath)
    try {
        $seenFiles = @{}
        foreach ($entry in $archive.Entries) {
            $entryFullName = $entry.FullName
            if (-not $entryFullName.StartsWith($RootName + "/", [System.StringComparison]::Ordinal)) {
                $failures.Add("归档条目不在包根目录下: " + $entryFullName)
                continue
            }

            if ($entryFullName.EndsWith("/")) {
                continue
            }

            $entryRelative = $entryFullName.Substring($RootName.Length + 1)
            $seenFiles[$entryRelative] = $true

            if (-not $expectedSet.ContainsKey($entryRelative)) {
                $failures.Add("归档中存在多余条目: " + $entryRelative)
                continue
            }

            $sha = [System.Security.Cryptography.SHA256]::Create()
            $entryStream = $null
            $hashHex = $null
            try {
                $entryStream = $entry.Open()
                $hashBytes = $sha.ComputeHash($entryStream)
                $hashHex = ([System.BitConverter]::ToString($hashBytes)).Replace("-", "")
            } finally {
                if ($entryStream) { $entryStream.Dispose() }
                $sha.Dispose()
            }

            $sourcePath = Join-Path -Path $PackageDirectory -ChildPath ($entryRelative.Replace("/", "\"))
            $sourceHash = Get-Sha256Hex -Path $sourcePath
            if ($hashHex -ne $sourceHash) {
                $failures.Add("归档条目内容与源文件不一致: " + $entryRelative)
            }
        }

        foreach ($expectedFile in $expectedFiles) {
            if (-not $seenFiles.ContainsKey($expectedFile)) {
                $failures.Add("归档缺少条目: " + $expectedFile)
            }
        }
    } finally {
        $archive.Dispose()
    }

    return $failures.ToArray()
}

$repoRoot = Split-Path -Path $PSScriptRoot -Parent
if ([string]::IsNullOrWhiteSpace($repoRoot)) {
    throw "无法定位仓库根目录。"
}

$repoRoot = [System.IO.Path]::GetFullPath($repoRoot)

$versionFilePath = Join-Path -Path $repoRoot -ChildPath "VERSION"
if (-not (Test-Path -LiteralPath $versionFilePath -PathType Leaf)) {
    throw ("缺少版本号来源: " + $versionFilePath)
}

$fileVersion = ([string](Get-Content -LiteralPath $versionFilePath -TotalCount 1)).Trim()
if ([string]::IsNullOrWhiteSpace($fileVersion)) {
    throw ("VERSION 文件内容为空: " + $versionFilePath)
}

$effectiveVersion = $fileVersion
if (-not [string]::IsNullOrWhiteSpace($Version)) {
    $effectiveVersion = $Version.Trim()
    if ($effectiveVersion -ne $fileVersion) {
        Write-WarningLine ("-Version 与 VERSION 文件不一致（文件为 {0}，本次使用 {1}）；发布前请确认是否需要更新 VERSION。" -f $fileVersion, $effectiveVersion)
    }
}

if ($effectiveVersion -notmatch '^\d+(\.\d+){1,2}$') {
    throw ("版本号格式非法: {0}（应形如 6.1 或 6.1.2）" -f $effectiveVersion)
}

$packageName = "video-compass-" + $effectiveVersion

if ([string]::IsNullOrWhiteSpace($OutputDirectory)) {
    $outputRoot = Join-Path -Path $repoRoot -ChildPath "release"
} else {
    $outputRoot = $OutputDirectory
    if (-not [System.IO.Path]::IsPathRooted($outputRoot)) {
        $outputRoot = Join-Path -Path $repoRoot -ChildPath $outputRoot
    }
    $outputRoot = [System.IO.Path]::GetFullPath($outputRoot)
}

if ($outputRoot.TrimEnd([char]92) -eq $repoRoot.TrimEnd([char]92)) {
    throw "输出目录不能是仓库根目录，请用 -OutputDirectory 指定子目录。"
}

$rootFiles = @(
    "start.cmd"
    "video-compass.ps1"
    "VERSION"
    "README.md"
    "README.en.md"
)

$appRoot = Join-Path -Path $repoRoot -ChildPath "app"
if (-not (Test-Path -LiteralPath $appRoot -PathType Container)) {
    throw ("缺少 app 目录: " + $appRoot)
}

$appFiles = @(
    Get-ChildItem -LiteralPath $appRoot -Recurse -File |
        Where-Object { $_.Extension -eq ".ps1" } |
        ForEach-Object { Get-RelativePathText -BasePath $repoRoot -FullPath $_.FullName } |
        Sort-Object
)

$appUnexpectedFiles = @(
    Get-ChildItem -LiteralPath $appRoot -Recurse -File |
        Where-Object { $_.Extension -ne ".ps1" } |
        ForEach-Object { Get-RelativePathText -BasePath $repoRoot -FullPath $_.FullName } |
        Sort-Object
)

if ($appUnexpectedFiles.Count -gt 0) {
    Write-Host "app 目录下存在非 .ps1 文件，已中止打包：" -ForegroundColor Red
    foreach ($unexpectedFile in $appUnexpectedFiles) {
        Write-Host ("   " + $unexpectedFile) -ForegroundColor Red
    }
    throw "请确认这些文件是否需要随包发布，并把需要发布的文件显式加入 build/package.ps1 的清单。"
}

$manifest = @($rootFiles + $appFiles)

$missingEntries = New-Object System.Collections.Generic.List[string]
foreach ($relativePath in $manifest) {
    $absolutePath = Join-Path -Path $repoRoot -ChildPath ($relativePath.Replace("/", "\"))
    if (-not (Test-Path -LiteralPath $absolutePath -PathType Leaf)) {
        $missingEntries.Add($relativePath)
    }
}

if ($missingEntries.Count -gt 0) {
    throw ("打包清单中的文件不存在: " + (($missingEntries.ToArray()) -join ", "))
}

$forbiddenPrefixes = @("e2e/", "test/", "build/", "release/", ".git/", "tasks/")
foreach ($relativePath in $manifest) {
    foreach ($forbiddenPrefix in $forbiddenPrefixes) {
        if ($relativePath.StartsWith($forbiddenPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw ("打包清单包含不允许发布的内容: " + $relativePath)
        }
    }
}

Write-Section "版本与产物"
Write-Detail ("版本来源     : " + $versionFilePath)
Write-Detail ("版本号       : " + $effectiveVersion)
Write-Detail ("包名         : " + $packageName)
Write-Detail ("输出目录     : " + $outputRoot)
if (-not [string]::IsNullOrWhiteSpace($OutputDirectory)) {
    Write-Detail ("输出目录来源 : -OutputDirectory 参数")
}

try {
    $latestTag = (& git -C $repoRoot describe --tags --abbrev=0 2>$null | Select-Object -First 1)
    if (-not [string]::IsNullOrWhiteSpace([string]$latestTag)) {
        $latestTagVersion = ([string]$latestTag).Trim().TrimStart("v")
        if ($latestTagVersion -ne $effectiveVersion) {
            Write-WarningLine ("最近一次 tag 为 {0}，与本次版本 {1} 不一致。" -f ([string]$latestTag).Trim(), $effectiveVersion)
        }

        $existingTag = (& git -C $repoRoot tag -l ("v" + $effectiveVersion) 2>$null | Select-Object -First 1)
        if (-not [string]::IsNullOrWhiteSpace([string]$existingTag)) {
            Write-WarningLine ("tag v" + $effectiveVersion + " 已存在，重新打包会与已发布内容产生差异。")
        }
    }

    $dirtyEntries = @(& git -C $repoRoot status --porcelain 2>$null | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    if ($dirtyEntries.Count -gt 0) {
        Write-WarningLine ("工作区有未提交改动（{0} 项），该产物无法由 tag 复现。" -f $dirtyEntries.Count)
    }
} catch {
    Write-Detail ("git 检查跳过: " + $_.Exception.Message)
}

Write-Section "打包清单"
Write-Detail ("文件数: " + $manifest.Count)
$manifestTotalBytes = 0
foreach ($relativePath in $manifest) {
    $absolutePath = Join-Path -Path $repoRoot -ChildPath ($relativePath.Replace("/", "\"))
    $fileLength = (Get-Item -LiteralPath $absolutePath).Length
    $manifestTotalBytes += $fileLength
    Write-Detail ("{0,9}  {1}" -f $fileLength, $relativePath)
}
Write-Detail ("合计字节: " + $manifestTotalBytes)

if (-not $SkipSyntaxCheck) {
    Write-Section "语法预检"
    $syntaxFailures = New-Object System.Collections.Generic.List[string]
    $checkedCount = 0
    foreach ($relativePath in $manifest) {
        if (-not $relativePath.EndsWith(".ps1", [System.StringComparison]::OrdinalIgnoreCase)) {
            continue
        }

        $absolutePath = Join-Path -Path $repoRoot -ChildPath ($relativePath.Replace("/", "\"))
        $parseTokens = $null
        $parseErrors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($absolutePath, [ref]$parseTokens, [ref]$parseErrors)
        $checkedCount++
        if ($parseErrors -and $parseErrors.Count -gt 0) {
            $syntaxFailures.Add(("{0} (行 {1}: {2})" -f $relativePath, $parseErrors[0].Extent.StartLineNumber, $parseErrors[0].Message))
        }
    }

    if ($syntaxFailures.Count -gt 0) {
        foreach ($syntaxFailure in $syntaxFailures) {
            Write-Host ("   " + $syntaxFailure) -ForegroundColor Red
        }
        throw "语法预检未通过，已终止打包。"
    }

    Write-Detail ("通过: " + $checkedCount + " 个 .ps1")
}

$stagingRoot = Join-Path -Path $repoRoot -ChildPath ("build/package-temp-" + [System.Guid]::NewGuid().ToString("N"))
$stagingPackage = Join-Path -Path $stagingRoot -ChildPath $packageName
$stagingZip = Join-Path -Path $stagingRoot -ChildPath ($packageName + ".zip")

$targetDirectory = Join-Path -Path $outputRoot -ChildPath $packageName
$targetArchive = Join-Path -Path $outputRoot -ChildPath ($packageName + ".zip")

try {
    Write-Section "生成暂存目录"
    [void](New-Item -ItemType Directory -Path $stagingPackage -Force)
    [void](New-Item -ItemType Directory -Path (Join-Path -Path $stagingPackage -ChildPath "tasks") -Force)

    foreach ($relativePath in $manifest) {
        $sourcePath = Join-Path -Path $repoRoot -ChildPath ($relativePath.Replace("/", "\"))
        $destinationPath = Join-Path -Path $stagingPackage -ChildPath ($relativePath.Replace("/", "\"))
        $destinationDirectory = Split-Path -Path $destinationPath -Parent
        if (-not (Test-Path -LiteralPath $destinationDirectory -PathType Container)) {
            [void](New-Item -ItemType Directory -Path $destinationDirectory -Force)
        }
        Copy-Item -LiteralPath $sourcePath -Destination $destinationPath -Force
    }

    $stagedFiles = @(
        Get-ChildItem -LiteralPath $stagingPackage -Recurse -File |
            ForEach-Object { Get-RelativePathText -BasePath $stagingPackage -FullPath $_.FullName } |
            Sort-Object
    )
    $expectedFiles = @($manifest | Sort-Object)

    if (($stagedFiles -join "|") -ne ($expectedFiles -join "|")) {
        throw "暂存目录文件集合与清单不一致，已终止打包。"
    }

    foreach ($relativePath in $manifest) {
        $sourcePath = Join-Path -Path $repoRoot -ChildPath ($relativePath.Replace("/", "\"))
        $stagedPath = Join-Path -Path $stagingPackage -ChildPath ($relativePath.Replace("/", "\"))
        if ((Get-Sha256Hex -Path $sourcePath) -ne (Get-Sha256Hex -Path $stagedPath)) {
            throw ("暂存文件与源文件哈希不一致: " + $relativePath)
        }
    }

    Write-Detail ("通过: " + $stagedFiles.Count + " 个文件已校验（集合与 SHA256）")

    if (-not $SkipArchive) {
        Write-Section "生成压缩包"
        $entryCounts = New-PackageArchive -PackageDirectory $stagingPackage -RootName $packageName -DestinationPath $stagingZip
        Write-Detail ("目录条目: " + $entryCounts[0])
        Write-Detail ("文件条目: " + $entryCounts[1])

        $archiveFailures = @(Test-PackageArchive -ArchivePath $stagingZip -RootName $packageName -PackageDirectory $stagingPackage)
        if ($archiveFailures.Count -gt 0) {
            foreach ($archiveFailure in $archiveFailures) {
                Write-Host ("   " + $archiveFailure) -ForegroundColor Red
            }
            throw "压缩包校验未通过，已终止发布。"
        }

        Write-Detail "通过: 归档条目集合与 SHA256 均与源文件一致"
    }

    Write-Section "写入输出目录"
    $existingTargets = New-Object System.Collections.Generic.List[string]
    if (Test-Path -LiteralPath $targetDirectory) { $existingTargets.Add($targetDirectory) }
    if ((-not $SkipArchive) -and (Test-Path -LiteralPath $targetArchive)) { $existingTargets.Add($targetArchive) }

    if ($existingTargets.Count -gt 0) {
        if (-not $Force) {
            throw ("目标已存在，确认覆盖请加 -Force: " + (($existingTargets.ToArray()) -join ", "))
        }

        foreach ($existingTarget in $existingTargets.ToArray()) {
            Write-Detail ("覆盖删除: " + $existingTarget)
            Remove-Item -LiteralPath $existingTarget -Recurse -Force
        }
    }

    if (-not (Test-Path -LiteralPath $outputRoot -PathType Container)) {
        [void](New-Item -ItemType Directory -Path $outputRoot -Force)
    }

    Move-Item -LiteralPath $stagingPackage -Destination $targetDirectory
    Write-Detail ("目录: " + $targetDirectory)

    if (-not $SkipArchive) {
        Move-Item -LiteralPath $stagingZip -Destination $targetArchive
        Write-Detail ("压缩包: " + $targetArchive)
    }

    Write-Section "完成"
    Write-Detail ("版本: " + $effectiveVersion)
    Write-Detail ("文件数: " + $stagedFiles.Count)
    if (-not $SkipArchive) {
        $archiveItem = Get-Item -LiteralPath $targetArchive
        Write-Detail ("压缩包大小: " + $archiveItem.Length + " 字节")
        Write-Detail ("压缩包 SHA256: " + (Get-Sha256Hex -Path $targetArchive))
    }

    Write-Host ""
    Write-Host "下一步（本脚本不会自动执行）:" -ForegroundColor Cyan
    Write-Host ("   git tag v" + $effectiveVersion)
    Write-Host ("   git push origin v" + $effectiveVersion)
    Write-Host "注意: release/ 已在 .gitignore 中，发布产物不入库，版本号以 VERSION 文件为准。" -ForegroundColor DarkGray

    exit 0
} finally {
    if (Test-Path -LiteralPath $stagingRoot) {
        Remove-Item -LiteralPath $stagingRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
