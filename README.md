# SynthTag

SynthTag 是 Windows 上的图片和视频元数据标签工具。可一次检查、添加或移除内置的 XMP 标签。

## 功能

- 窗口标题显示 **SynthTag（打AI标签） v1.4.4**，浅色简洁界面
- 在本地盘、网盘挂载和共享目录按原文件名原位写回
- 文件名前显示等比缩略图，后台按可见行加载；损坏或无解码器时显示占位图，不改变标签处理状态
- 拖入文件或文件夹，递归检查多层子目录
- **加入即检测**：共享盘和挂载盘文件分批复制到本机检查，每批完成后刷新进度与文件状态。完整性检查随每批执行。
- 窗口底部显示当前进度或最近一次操作的结果。操作结束后会收起进度条，显示全部完成、部分失败、全部失败或完成有警告，并列出数量。
- 顶部显示全部 / 待添加 / 已有标签 / 需关注数量；选中一行即可查看、复制完整路径及异常原因
- 继续添加文件会追加到当前列表，保留前一批结果；清空列表、移出选中项均不删除文件
- 写入前查重自动跳过，写入后立即回读验证，重复标签自动归一
- 检查标签：区分 已有标签 / 待添加 / 重复 / 读取失败
- 支持移除标签、导出带完整路径和错误原因的问题清单 CSV
- 设置中打开本地日志目录、导出诊断 ZIP；INFO / WARNING / ERROR 分级，保留近30天
- 支持中文、空格、方括号路径；处理本地目录、UNC/映射共享目录和虚拟挂载盘
- 应用不主动上传日志或诊断包；共享目录/网盘挂载的文件读写由 Windows 和对应客户端执行

### 列表操作

| 操作 | 说明 |
|---|---|
| `Delete` / `Backspace` | 把选中项移出列表（不动文件本身） |
| `Ctrl + V` | 粘贴添加：支持资源管理器里复制的文件/文件夹，或直接粘贴路径文本（可多行） |
| `Ctrl + A` | 全选 |
| `F5` | 重新检测标签状态并刷新缩略图 |
| 双击 | 在资源管理器中定位该文件 |
| 右键 | 打开所在文件夹 / 复制路径 / 移除选中 / 仅保留选中 |
| 点列头 | 按文件名、类型、状态、文件夹排序 |

支持格式：jpg / jpeg / png / tif / tiff / webp / mp4 / mov / m4v / 3gp

## 使用

**方式一（推荐）**：下载 `SynthTag.exe`，双击即用。单文件免安装，首次运行自动解压内置组件（约 35MB）到本机缓存。

**方式二**：克隆仓库后双击 `start.bat`（需 `app.ps1`、`ui.ps1`、`thumbnail-worker.ps1`、`runtime.ps1`、`metadata.ps1`、`fast-metadata.ps1`、`updater.ps1`、`VERSION` 与 `exiftool_bin` 在同一目录）。

> 首次运行如遇 SmartScreen 提示，点「更多信息 → 仍要运行」。

操作：拖入文件/文件夹 → 点「开始添加标签」→ 查看结果统计。可用「检查标签」再次核对。出现异常时选中对应行，底部会显示详细原因，可复制或导出。

## 原位写回与原图备份

- 批次开始时重新读取当前标签。目录导入跳过目录联接与符号链接，未扫描的路径会显示提示。
- 写回前验证文件与本机快照一致。带足够 XMP 填充的 JPEG 可以只写标签所在字节范围，其余格式先在本机生成并验证修改结果，再写入已独占打开的原文件。写回会保持原路径和文件标识。
- 「保留原始文件备份」默认关闭，开启后在实际写入前备份原文件并比对 SHA-256。备份保存在 `%LOCALAPPDATA%\SynthTag\SafetyBackups`，可在设置中打开。
- 处理期间发现源文件变化、备份失败或无法验证独占访问时会跳过或报错。写回中断后，只在原句柄仍可用且能够验证结果时自动恢复。其他情况在本机留存恢复副本及记录，重启后提醒核对。
- 写入后回读确认标签和文件内容。网盘客户端的同步完成状态可在客户端或另一台电脑核对。

## 在线更新

软件启动后会自动检查更新。发现新版时会弹窗，可选择「下载新版」或「稍后」。也可在「设置与诊断」手动检查。检查和下载使用公开渠道，无需 GitHub 账号。[GitHub Releases](https://github.com/shuizifan/SynthTag/releases)

下载并校验通过后，点击「重启并更新」。程序退出后会在原路径替换 EXE，再打开新版，原快捷方式仍可使用。原目录需要有写入权限。若无法完成更新，可从 `%LOCALAPPDATA%\SynthTag\Updates` 找到下载的新版。

从 v1.4.2 或更早的版本首次升级时，关闭旧程序后手动替换原路径的 EXE 一次。之后可从应用内重启并更新。

维护者先在 Windows 运行回归测试并重新打包，将新版 `SynthTag.exe` 与源码一并提交，再在 GitHub Actions 运行 `Verify and publish SynthTag`。默认只验证，打开 `publish` 才发布。也可在版本提交上推送与 `VERSION` 对应的 `vX.Y.Z` 标签。客户端只展示带有 `SynthTag.exe` 和 SHA-256 摘要的较新正式版。

## 日志与诊断包

- 日志：`%LOCALAPPDATA%\SynthTag\Logs`，按本地日期记录，保留今天及前29天；启动及跨日记录时清理过期日志。
- 严重等级：`INFO`（正常操作）、`WARNING`（警告/兼容处理）、`ERROR`（读取、写入、校验或运行异常）。包含时间、会话、软件版本和必要文件路径。
- 软件中点 **设置 → 打包诊断压缩包**，选择保存位置即可得到 ZIP。ZIP含近30天应用/启动器日志、软件/ExifTool版本、Windows/PowerShell/.NET、架构、语言、时区、磁盘类型/文件系统和 Dokan 安装证据及问题状态。
- 诊断包不含图片、视频、恢复副本或凭证文件；用户名目录和识别到的敏感字段脱敏。文件名、共享路径可能保留，分享前请确认。
- 故障恢复副本与日志分开保存于本机 `%LOCALAPPDATA%\SynthTag\Work`；它们可能含原始图片，不随诊断包导出，也不会套用30天日志清理。
- 单文件组件缓存：`%LOCALAPPDATA%\SynthTag\Cache\1.4.4-<payload SHA256>`，升级不会仅凭包大小复用旧代码。

## 从源码构建

依赖：[Zig](https://ziglang.org/)（交叉编译启动器）+ Python 3。

```powershell
# 1. 编译图标资源
zig rc build/app.rc build/app.res

# 2. 编译启动器 (任意平台均可交叉编译出 Windows exe)
zig cc -target x86_64-windows-gnu -O2 -s '-Wl,--subsystem,windows' -o launcher.exe build/launcher.c build/app.res -lbcrypt

# 3. 打包: launcher + 应用脚本 + 版本 + 图标 + exiftool_bin -> 单文件 exe
python build/make_payload.py launcher.exe SynthTag.exe .
```

如果通过 `python -m pip install ziglang` 安装编译器，将上述 `zig` 替换为 `python -m ziglang`。

Windows 回归测试：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -STA -File tests/metadata.tests.ps1
powershell -NoProfile -ExecutionPolicy Bypass -STA -File tests/fast-metadata.tests.ps1
powershell -NoProfile -ExecutionPolicy Bypass -STA -File tests/updater.tests.ps1
powershell -NoProfile -ExecutionPolicy Bypass -STA -File tests/runtime.tests.ps1
powershell -NoProfile -ExecutionPolicy Bypass -STA -File tests/app.tests.ps1
powershell -NoProfile -ExecutionPolicy Bypass -STA -File tests/thumbnail-worker.tests.ps1
powershell -NoProfile -ExecutionPolicy Bypass -STA -File tests/thumbnails.tests.ps1 -StressCache
zig cc -target x86_64-windows-gnu -O2 -DTEST_CLI '-Wl,--subsystem,console' -o build/launcher_test.exe build/launcher.c -lbcrypt
python build/test_launcher.py build/launcher_test.exe
python build/test_packaging.py launcher.exe
```

## 目录结构

```
SynthTag.exe        单文件版（launcher + app.ps1 + ExifTool 自解压包）
app.ps1             主程序（PowerShell + WinForms 图形界面）
ui.ps1              窗口布局、现代控件与设置页
thumbnail-worker.ps1 独立只读缩略图进程
metadata.ps1        安全文件读写、校验、恢复流程
fast-metadata.ps1   JPEG XMP 原位写入候选
updater.ps1         检查、下载和校验新版 EXE
runtime.ps1         本地日志、环境诊断、ZIP导出
VERSION             应用版本
start.bat           文件夹版启动入口
exiftool_bin/       内置 ExifTool
assets/             图标源文件（icon.svg + 多尺寸 ICO）
build/launcher.c    自解压启动器源码（C）
build/app.rc        图标资源脚本
build/make_payload.py  打包脚本
tests/              Windows PowerShell 回归测试
```

图标基于 [Lucide](https://lucide.dev)（ISC License）的 tag / sparkle 图形二次设计。

## 技术说明

标签写入 XMP `dc:subject`（与 Windows 资源管理器"标记"字段同一位置），可用 ExifTool 回读。

```
exiftool -G1 文件名
# [XMP-dc] Subject : contains-synthetic-performer
```

## License

MIT。内置的 ExifTool 遵循其自身的 [Perl Artistic License](https://exiftool.org)。
