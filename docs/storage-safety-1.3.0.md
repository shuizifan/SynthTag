# 1.3.0 挂载盘与共享文件夹安全加固

这是 1.3.0 的历史记录。当前流程见 [README](../README.md#原位写回与原图备份)。

目标：解决虚拟挂载网盘（如 `PDSDrive` / `dasfs`、Dokan、WinFsp、WebDAV）与 SMB/UNC 共享文件夹在批量检测、写回标签时偶发误报“找不到文件/检查异常”，以及在异步同步或替换中途失败时导致源文件消失或被 0 字节覆盖的问题。

## 已定位并复现的根因

1. **中文路径下 ExifTool `Exists()` 共享锁缺失 + 缩略图并发争用（读取时报“找不到文件”）**：
   - `Add-Paths` 加入列表后触发可见行缩略图加载，随后 `Update-TagStatus` 未暂停缩略图就直接调用 `Get-Subjects` 把挂载盘路径传给 `exiftool.exe`。
   - 内置 `ExifTool.pm` 在 Windows 处理含中文路径时，`Exists()` 调用 `CreateFileW(..., GENERIC_READ, FILE_SHARE_READ)`，漏传 `FILE_SHARE_WRITE | FILE_SHARE_DELETE`；当挂载盘按需拉取缓存（水合）、资源管理器预览或同步客户端持有写/删共享句柄时，`CreateFileW` 触发 `ERROR_SHARING_VIOLATION (32)` 并被误报为 `Error: File not found`。
   - `metadata.ps1` 旧版读取/哈希/PNG 校验也仅允许 `FileShare.Read` 且无退避重试。
2. **虚拟挂载网盘 `.tmp`/`.bak` 快速重命名替换引发 0 字节同步覆盖（写回后变为零字节）**：
   - 挂载盘（例如 `DriveType=Fixed`、`DriveFormat=dasfs`）属于异步上传文件系统。旧流程在目标目录新建隐藏 `.synthtag-*.tmp` 后毫秒级将原图改名为 `.bak`、将 `.tmp` 改名为原图并立即删 `.bak`；云端尚未完成 `.tmp` 内容上传时可能先生成 0 字节占位对象或触发多端同步冲突，而本机紧接的 SHA-256 回读命中本地缓存误判成功并清理了本地恢复副本。
3. **非原子 `ReplaceFileW` 中间态失败无自动回滚 + `$guard` 句柄自锁**：
   - 旧版在持有 `$guard` 读句柄期间调用 `File.Replace`，在 NAS/Samba 或挂载驱动上易报 `32/5/1176` 自锁失败；且 `ReplaceFileW` 第一步把原文件移为隐藏 `.synthtag-*.bak`、第二步失败时，代码未自动将 `.bak` 或本地 `original` 还原回原路径，导致源文件名在共享目录消失。
4. **非像素元数据规范警告过度拦截**：
   - Photoshop / 相机导出的无害 EXIF/XMP/IPTC 规范提示（如 `PantryPartOfCompilation` 布尔大小写、IFD 条目顺序等）此前被当作致命错误拒绝写入。

## 1.3.0 改进方案

1. **存储类型精确识别（`Get-TargetStorageInfo`）**：结合 UNC、`HKCU:\Network`、`QueryDosDeviceW`、`DriveInfo.DriveFormat`（识别非标准文件系统如 `dasfs`）及云文件占位属性（`Offline`/`RecallOnDataAccess` 等），区分 `LocalDisk`、`VirtualMount` 与 `NetworkShare`。
2. **完全本地快照隔离检查 + 缩略图互斥 + 长路径支持**：
   - `Update-TagStatus` 检查期间自动暂停后台缩略图进程，完成后恢复。
   - `SafeIo` 基于 Win32 `CreateFileW` 支持 `>260` 字符长路径，读取统一采用 `FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE` 与 4 级指数退避重试；挂载盘/共享盘文件先顺序流式拉取到本机 `ScanTemp` 再交由 ExifTool 与 `PngIntegrity` 检查，单文件异常隔离；同时补齐内置 `ExifTool.pm` 的 `FILE_SHARE_WRITE | FILE_SHARE_DELETE`。
3. **存储感知提交 + 失败自愈回滚 + 7 天本机自动安全备份**：
   - `LocalDisk`：释放所有读句柄后执行替换提交；若中途失败导致原文件缺失或校验不符，自动从备份或本机 `original` 还原原图。
   - `VirtualMount` / `NetworkShare`：写前先将完整原图存入 `%LOCALAPPDATA%\SynthTag\SafetyBackups`（保留近 7 天、上限 512MB），随后以独占 `OPEN_EXISTING`（不预先清空、不建 `.tmp`/`.bak` 隐藏文件、无需删除权限）原位流式写回并刷盘校验 SHA-256；任何写回或回读异常立即触发 `Restore-OriginalFile` 自动将原图字节恢复回源路径。
   - 设置页新增「打开自动备份与恢复目录」快捷入口。
4. **媒体校验策略优化**：保留 PNG 全块 CRC 校验与写入前后 `ImageDataHash` 一致性校验；拦截截断、CRC、损坏等真实结构异常，非像素 EXIF/XMP/IPTC 规范小提示仅记入日志不阻断处理。
