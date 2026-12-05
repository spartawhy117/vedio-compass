# personal-tools

个人批量处理脚本，**不属于发布内容**。`build/package.ps1` 的打包清单是写死的，不包含此目录，不会进 release zip。

## 脚本

| 脚本 | 作用 | 默认源目录 | 默认目标 |
| --- | --- | --- | --- |
| `encode-watch` | 核显硬解批量压缩；压缩成功后删除原片，低码率文件移入 `encode\` | `D:\hx\movie\watched` | 同目录下 `encode\` |
| `copy-to-external` | 把 `encode\` 里的 mp4 / mkv 拷到外置盘，拷完删除源文件 | `D:\hx\movie\watched\encode` | `E:\entertament\hx\movie` |

两个脚本都不写死文件数量，每次运行实时扫描源目录，支持 `.mp4` 和 `.mkv`。

## 用法

双击同名 `.cmd`，或命令行执行：

```powershell
# 压缩（TUI 显示总进度、剩余时间、每路速度）
pwsh -NoProfile -File .\encode-watch.ps1

# 只列清单，不动文件
pwsh -NoProfile -File .\encode-watch.ps1 -DryRun

# 拷贝到外置盘（显示 第 N/M 个、已传 X/Y、剩余时间）
pwsh -NoProfile -File .\copy-to-external.ps1
```

## 完整流程

```text
D:\hx\movie\watched\*.mp4 / *.mkv
   ↓ encode-watch.ps1
D:\hx\movie\watched\encode\*.mp4        （低码率文件原样移入）
   ↓ copy-to-external.ps1
E:\entertament\hx\movie\
```

## 换机器

默认路径写死在两个 `.ps1` 顶部的 `param` 块里，改这几行即可：

```powershell
# encode-watch.ps1
[string]$SourceDirectory = 'D:\hx\movie\watched'

# copy-to-external.ps1
[string]$SourceDirectory = 'D:\hx\movie\watched\encode'
[string]$DestinationDirectory = 'E:\entertament\hx\movie'
```

不改也可以，直接用参数覆盖。

## 常用参数

`encode-watch.ps1`

| 参数 | 默认 | 说明 |
| --- | --- | --- |
| `-MinSourceKbps` | 4500 | 只处理高于此码率的文件 |
| `-TargetKbps` | 3500 | 目标视频码率 |
| `-Parallel` | 2 | 并行路数 |
| `-KeepOriginals` | 关 | 压缩后保留原片 |
| `-DryRun` | 关 | 只看清单 |

`copy-to-external.ps1`

| 参数 | 默认 | 说明 |
| --- | --- | --- |
| `-KeepOriginals` | 关 | 拷贝后保留源文件 |
| `-DryRun` | 关 | 只看清单 |

## 注意

- 两个脚本默认都会**删除源文件**，首次使用建议先 `-DryRun` 看清单，或先用 `-KeepOriginals` 跑一轮确认效果
- `encode-watch.ps1` 依赖 Intel 核显（QSV）；没有核显时会自动退回软件解码
- `copy-to-external.ps1` 内部调用 Robocopy，目标盘为 exFAT 时已加 `/FFT` 避免时间戳精度导致的重复拷贝
