# 麒麟刻录助手（Kylin Disc Burner）

专为解决 **macOS 刻录光盘到银河麒麟 V10（Linux）与 Windows 无法识别、乱码、校验失败** 问题而打造的轻量级原生 macOS Swift 应用与命令行工具集。

> 当前版本：`v1.2.1` ｜ 实测环境：macOS (Apple Silicon) + 外接 USB 刻录机（`CD-R` / `DVD-R` / `DVD-RW` / `DVD+RW`）⇄ 银河麒麟 V10 ⇄ Windows

## 为什么 Mac 访达直接刻录会在银河麒麟 / 内网机翻车？

1. **苹果混合分区表与私有文件系统**：macOS 默认生成的混合盘常包含 `Apple_partition_map`、`Apple_HFS`、`Apple_UDF` 等格式，部分银河麒麟挂载器或内网摆渡软件会直接拒认或报错。
2. **未封盘 / 损坏的追加轨道**：部分刻录留下 `appendable` 状态或异常增量轨道，Linux 内核校验目录表（TOC）失败后直接判定光盘损坏或空盘。
3. **扩展坞供电不足与 `hdiutil burn` 缺陷**：外接便携刻录机经由未插电的 USB 扩展坞写盘/封盘时极易因 5V 压降报 `0x80020063` 回读校验失败；同时新版 macOS 上 `hdiutil burn` 的部分参数组合存在兼容缺陷并会禁用缓存欠载保护。
4. **隐藏垃圾文件与跨平台文件名冲突**：`.DS_Store`、`._*`、`.Spotlight-V100` 等 macOS 元数据残留，以及 Windows 非法字符、末尾空格/句点、仅大小写不同的同名文件。

## 核心特性

- **原生 `DiscRecording` 引擎（`DRBurn` + `DRErase`）**：
  - 直接调用苹果底层框架写盘与抹除，自动开启硬件防缓存欠载保护（**BURN-Proof**）；
  - 按介质类型自动匹配最优写入策略：`CD-R/RW` 走 `CD-SAO`，`DVD-R/RW` 走 `DVD-DAO`，`DVD+RW` / `DVD+R` / `DVD-RAM` 走介质原生策略（避免 `0x80020200` 策略冲突）；
  - 精准解析错误码与光驱 **SCSI Sense** 原始帧并给出排查建议；写盘失败时自动退盘避免内核陷入长时间 SCSI 重试卡死；支持中途点击「停止刻录」安全中止。
- **三端通用纯净格式（Mac / 银河麒麟 V10 / Windows）**：
  - 仅生成纯净 **`ISO9660 + Joliet`**（无 `HFS+`、无 `UDF`、无 `Apple_partition_map`），原生支持中文长文件名；
  - 自动过滤 `.DS_Store`、`._*`、`.Spotlight-V100` 等隐藏垃圾文件；
  - 刻前预检：拦截超过 4GB 的单文件、同名冲突、误拖 `.dmg`、超过 64 字符文件名、非法符号及 Windows 末尾空格/句点与大小写冲突。
- **可擦写光盘（`DVD-RW` / `DVD+RW` / `CD-RW`）全流程支持**：
  - 内置原生 **快速抹除 / 完全抹除**（带实时进度条与抹前自动卸载旧卷）；
  - 放入已有数据的 RW 光盘时，点击 **「抹除并刻录到光盘」** 可先校验容量（防误抹）、再自动抹除并刻录新内容，一步到位。
- **刻后留盘挂载 + 5 项验收（含逐字节 SHA-256 核对）**：
  - 正式刻录完成后先留盘由系统重新挂载，自动核验：① 封盘/覆写状态、② TOC 目录表、③ 轨道健康度（兼容 `DVD+RW` ECC 覆写块）、④ 文件系统纯净度、⑤ 全文件体积与流式 **SHA-256** 逐字节一致；全部绿灯才自动弹出。
- **USB 扩展坞实时识别与无损模拟空刻（`-test`）**：
  - 自动检测是否经由 USB Hub 连接并展示 Hub 型号及供电配额（`mA`），提醒接好独立 PD 电源或直连 Mac；
  - 支持 `-test` 模拟空刻测试，不消耗空白盘即可先排查接线与通道。

## 快速开始

### 方式一：直接下载预编译应用（推荐）

前往 [GitHub Releases](../../releases) 下载最新 `KylinDiscBurner-v*-arm64.zip`，解压得到 `麒麟刻录助手.app` 后拖入「应用程序」文件夹。

> **首次打开提示**：由于应用采用本地 ad-hoc 签名（未公证），如 macOS 提示“无法验证开发者”，请右键点击应用选择 **「打开」**，或在终端执行：
> ```bash
> xattr -dr com.apple.quarantine /Applications/麒麟刻录助手.app
> ```

### 方式二：从源码本地编译

环境要求：macOS 13.0+，已安装 Xcode Command Line Tools（`xcode-select --install`）。

```bash
git clone https://github.com/willwang0098/kylin-disc-burner.git
cd kylin-disc-burner
./build.sh
open ./build/麒麟刻录助手.app
```

运行自动化单元测试与纯净 ISO 挂载校验（只读检测，不会对实体光盘执行写入或抹除）：

```bash
./scripts/smoke_test.sh
```

### 方式三：命令行脚本

```bash
# 模拟空刻测试（不消耗空白盘）
./scripts/burn_for_kylin.sh --test /path/to/data DATA_20261214 4

# 正式刻录并执行刻后体检（加 --eject 验收后自动弹出）
./scripts/burn_for_kylin.sh --eject /path/to/data DATA_20261214 4

# 体检当前光驱内光盘的物理与文件系统状态
./scripts/check_disc.sh
```

## Mac ⇄ 银河麒麟 V10 ⇄ Windows 三端实用建议

- **介质推荐**：日常高频跨机传文件优先使用 **`DVD+RW` 或 `DVD-RW`**（4.7GB 可反复擦写）；需正式归档或目标机明确只收一次性盘时使用 **`DVD-R`**。
- **供电要求**：经由 USB-C 扩展坞外接便携光驱时，**务必给扩展坞接上独立 PD 电源**（或使用可靠短线直连机身接口），并选择最低稳定倍速（如 `2.4x` / `4x`）。
- **Windows 端刻录注意**：使用 Windows 自带刻录功能时，插盘弹框**务必选「用于 CD/DVD 播放器（Mastered）」**，**切勿选「类似于 USB 闪存驱动器（Live File System）」**（UDF 分组写入在银河麒麟 V10 上极易无法识别）；重刻 RW 盘前右键光驱选择「擦除此光盘」。
- **银河麒麟 V10 端刻录注意**：使用系统自带刻录工具时勾选 **Windows 兼容（Joliet）** 即可保证三端通读。

## 目录结构

```text
├── Sources/
│   ├── main.swift                  # 应用入口与菜单栏
│   ├── Models.swift                # 光驱/介质/RW/体检状态模型
│   ├── DiscService.swift           # DiscRecording (DRBurn/DRErase)、USB Hub 检测、ISO 打包与 SHA-256 验收
│   └── MainWindowController.swift  # AppKit 原生界面与一键刻录/抹除编排
├── scripts/
│   ├── burn_for_kylin.sh           # CLI 一键纯净刻录脚本
│   ├── check_disc.sh               # CLI 光盘 4 项物理/文件系统体检脚本
│   ├── smoke_test.sh               # 构建校验、纯净 ISO 与单元测试入口
│   └── unit_tests.swift            # Swift 单元与虚拟镜像挂载 SHA-256 往返测试
├── build.sh                        # 一键编译、生成矢量图标并打包 .app
├── VERSION                         # 当前版本号
├── CHANGELOG.md                    # 版本更新日志
└── LICENSE                         # MIT 开源协议
```

## 开源协议

本项目基于 [MIT License](LICENSE) 开源。
