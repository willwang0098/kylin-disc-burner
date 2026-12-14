# Changelog

## 1.2.1 - 2026-12-14

### 修复
- 按实际盘片类型分流刻录策略：`CD-R/RW` 使用 `CD-SAO`，`DVD-R/RW` 使用 `DVD-DAO`，`DVD+RW` / `DVD+R` / `DVD-RAM` 交由 `DiscRecording` 自动选择介质原生策略，彻底修复 `DVD+RW` 勾选强制封盘时报错 `0x80020200` 的问题
- 兼容 `DVD+RW` / `DVD-RAM` 可覆写介质的 16 扇区 ECC 区块结构（`packetOrIncremental=true`）与状态判定，避免刻后体检误报轨道未闭合
- 新增 `preferredBurnStrategy` 与 `DVD+RW` 轨道判定单元测试，并脱敏测试样例文件名以便开源

## 1.2.0 - 2026-12-08

### 新功能
- 新增原生 `DiscRecording` (`DRErase`) 抹除引擎，支持 `DVD-RW` / `DVD+RW` / `CD-RW` 快速抹除与完全抹除（含实时进度与抹前自动卸载旧卷）
- 支持一键「抹除并刻录到光盘」：检测到已有数据的可擦写盘时，先校核容量防误抹，确认后自动抹除/覆写并无缝衔接刻录与 5 项验收
- 新增 Mac / 银河麒麟 V10 / Windows 三端跨平台文件名预检（拦截 Windows 末尾空格/句点及仅大小写冲突）
- 解析并展示可覆写空间（`isOverwritable` / `overwritableBlocks`）与 `DVD+RW` 状态标识

## 1.1.0 - 2026-12-07

### 新功能
- 底层刻录引擎全面由 `hdiutil burn` 迁移至原生 `DiscRecording` (`DRBurn`)，开启硬件防缓存欠载保护（BURN-Proof）
- 新增精确错误码与光驱 SCSI Sense 原始帧解析及排查建议
- 新增 USB 扩展坞检测（识别 Hub 厂商名称与供电 mA 配额）及正式刻录前确认提醒
- 新增无损模拟空刻测试（`-test`）模式与刻录中途安全中止（`DRBurn.abort()`）
- 新增刻后留盘挂载与流式 `SHA-256` 逐字节文件核对（5 项全绿才自动退盘）

### 修复
- 正式刻录失败时改为自动退盘（`DRBurnFailureActionEject`），避免损坏光盘留在光驱引发 macOS 内核长时间 SCSI 重试阻塞
- 修复中文混合卷标清理时首尾下划线与连续分隔符处理问题

## 1.0.0 - 2026-12-07

### 新功能
- 首个可用版本：支持拖拽文件/文件夹自动清理 macOS 隐藏文件、生成纯净 `ISO9660 + Joliet` 镜像、低速刻录与 4 项基础光盘体检
