# QuickTransfer（快传）

面向 **Windows、macOS、iPhone** 三端的原生局域网照片、文件与文字互传工具。三端原生界面共用同一套 Rust 传输核心，兼容 **LocalSend v2.2** HTTPS 双向证书协议。

| 模块 | 当前版本 | 技术栈 | 产物形态 |
| --- | --- | --- | --- |
| 传输核心 (`core`) | `0.1.0` | Rust 2021 / Tokio / LocalSend Core | `libquicktransfer.a` / `quicktransfer.dll` |
| Windows 客户端 (`windows`) | `0.2.1` | C# / WPF / .NET 10 (`win-x64`) | 自包含单目录 `QuickTransfer.exe` |
| macOS 客户端 (`apple/Mac`) | `0.1.0` | SwiftUI / AppKit (macOS 14.0+) | `QuickTransferMac.app`（含菜单栏常驻） |
| iPhone 客户端 (`apple/iOS`、`Share`) | `0.1.0` | SwiftUI / UIKit / Core Haptics | `QuickTransferiOS.app` + 系统分享扩展 |

---

## 整体架构

三端均采用**原生 UI + 共享 Rust 内核**的分层架构，网络协议、证书身份、设备发现与收发状态机集中在 `core/`，各端只负责界面呈现与系统能力集成：

```text
+-------------------------------------------------------------------+
|                        原生展示与交互层                            |
|   Windows (C# / WPF)    |   macOS (SwiftUI/AppKit)  |   iPhone    |
|   瀑布流图库 / 多选框选   |   主窗 / 菜单栏 / 快捷键    |  分享扩展/触感|
+-------------------------------------------------------------------+
|                         平台系统集成层                             |
|  OLE拖放 / 托盘 / HEIC   |   GlobalShortcut / Bonjour / 剪贴板     |
|  FileSystemWatcher      |   BackgroundKeeper / App Group / 相册   |
+-------------------------------------------------------------------+
|                   JSON over C ABI 异步桥接层                       |
|      qt_start / qt_command / qt_stop / qt_poll / qt_free          |
+-------------------------------------------------------------------+
|                    Rust 共享传输引擎 (core/)                       |
|   Engine 状态机 | HTTPS 服务端与客户端 | UDP 多播 | 身份与文件落盘  |
|                vendor/localsend/packages/core (v2.2)              |
+-------------------------------------------------------------------+
```

### 核心通信与发现机制

- **C ABI 桥接**：`core/include/QuickTransfer.h` 暴露 C 接口（`qt_start` / `qt_command` / `qt_wait` / `qt_poll` / `qt_free` / `qt_stop` / `qt_stop_wait`），控制指令与事件均使用强类型 UTF-8 JSON 传递。内部通过 `Tokio` 多线程运行时异步执行，高频 `devices` 与 `progress` 事件在队列中原位合并，并通过条件变量阻塞等待（`qt_wait`）替代固定高频轮询。
- **传输协议**：基于 LocalSend v2.2 HTTPS，首次启动自动生成本机自签名 TLS 证书与指纹（`identity.json`），支持接收端校验和验证与可信设备记录（`trusted.json`），默认端口 `53317`。
- **双通道设备发现**：核心层使用 LocalSend UDP 多播发现；Apple 端与 Windows 端同时发布并浏览 Bonjour 服务 `_quicktransfer._tcp.`；离线网络环境或跨网段可直接按 `IP:端口` 手动探测连接。

---

## 仓库目录结构

```text
QuickTransfer/
├── core/                         # Rust 共享传输核心 (staticlib + cdylib)
│   ├── include/QuickTransfer.h   # C ABI 头文件
│   └── src/                      # lib(FFI) / engine / send / receive / storage / types
├── apple/                        # macOS 与 iPhone 原生端 (Xcode 工程)
│   ├── Shared/                   # 跨 Apple 共享：Services/、Views/、Bonjour、剪贴板、触感、快速相册
│   │   ├── Services/             # TransferService 核心、CoreBridge、Outbox、PhotoImport、Storage
│   │   └── Views/                # ContentView、TransferRowView、SettingsView、AddressView、ReceiveSheet
│   ├── Mac/                      # macOS 入口、菜单栏常驻、全局快捷键
│   ├── iOS/                      # iPhone 入口、短暂后台保活与通知
│   ├── Share/                    # iOS 系统分享扩展（从相册 / Safari 一步发送）
│   ├── ShareHost/                # 真机分享扩展验证宿主（非交付产物）
│   └── Tests/                    # Apple 端冒烟测试
├── windows/                      # Windows 原生端 (WPF / .NET 10)
│   ├── Controls/                 # 瀑布流面板 MasonryPanel、文件卡片 FileTile、框选 Selection/
│   ├── Models/                   # 附件、设备、画廊项、HEIC 格式、传输记录模型
│   ├── Services/                 # Rust DLL 桥接、Bonjour、HEIC 转换、收发缓存、文件监听、托盘
│   ├── Themes/                   # 深浅双主题与通用控件样式（跟随系统主题）
│   ├── ViewModels/               # 主状态、时间轴分组、收发事件调度
│   ├── Views/                    # 预览窗、文字编辑窗、接收文字弹窗、设置对话框
│   ├── build.json                # Windows 工具链路径配置（不使用环境变量）
│   └── build.ps1                 # Windows 编译与自包含发布脚本
├── scripts/                      # Apple 构建、工程生成、协议与真机验收、打包脚本
├── docs/                         # 专项设计文档（如全局震动交互设计方案）
├── vendor/localsend/             # 上游 LocalSend Rust 核心源码与许可
├── QuickTransfer.xcodeproj       # Apple 端 Xcode 工程
└── QuickTransfer.slnx            # Windows 端解决方案
```

---

## 各端核心能力

### Windows (`windows/`)

- **图库与预览**：多列虚拟化瀑布流（最新内容位于左上角），支持按传输批次时间分组或切换为连续图片流；支持 HEIC / HEIF 缩略图与内置缩放预览，并可配置将新收到的 HEIC 保留原格式或自动转为 JPG（质量 95）/ PNG（原图备份在本地 `originals/` 目录）。
- **多选与文件联动**：支持点击勾选、长按约半秒拖拽框选及空白处直接框选（支持跨时间分组、边缘自动滚动、`Ctrl` 增减与 `Shift` 连选）；支持批量复制、重发、移除记录、删除至回收站、置顶以及标准 OLE 批量拖出到桌面或其他应用。
- **后台维护**：通过 `GalleryFileWatcher` 实时监听接收目录，文件被外部删除或改名时自动清理画廊失效项；`OutboxCache` 按保留天数（1–365 天，默认 7 天）清理发送缓存；关闭主窗口后保留托盘常驻。
- **文字传输**：独立文字编辑窗，关闭后保留草稿；收到文字时单独弹窗展示，不混入图片流且不自动覆盖系统剪贴板。

| Windows 快捷键 | 功能 |
| --- | --- |
| `Ctrl + Alt + S` | 全局唤起并填入剪贴板内容 |
| `Ctrl + O` / `Ctrl + V` | 选择文件 / 粘贴剪贴板图片、文件或文字 |
| `Ctrl + T` | 打开或切换文字发送窗口 |
| `Ctrl + Enter` | 发送当前待发内容 |
| `Ctrl + R` / `Ctrl + ,` | 刷新设备列表 / 打开设置 |
| `Ctrl + A` / `Ctrl + C` / `Delete` / `Esc` | 多选全选 / 批量复制 / 移至回收站 / 退出多选 |

### macOS (`apple/Mac` + `apple/Shared`)

- 提供主窗口与顶部菜单栏常驻入口，支持全局快捷键 `Option + Shift + S` 快速唤起并填入剪贴板。
- 记住最近连接设备并区分在线/离线状态，支持传输记录置顶、删除与一键重发。
- 支持手动添加 `IP:端口` 设备及本地发送缓存统计与清理。

### iPhone (`apple/iOS` + `apple/Share` + `apple/Shared`)

- **系统分享扩展**：可直接在系统照片、Safari 等 App 的分享菜单中选择“快传”，发送完成后自动返回原 App。
- **原生交互体验**：内置快速相册滑选（`FastPhotoPicker`）、下拉刷新，以及基于 `Core Haptics` 的全局触感反馈分层（[全局震动交互设计方案](docs/全局震动交互设计方案.md)）。
- **后台接收机制**：切到后台后仅使用 iOS 允许的短暂后台时间（约 30 秒）完成当前接收并发送本地通知；超时暂停，回到前台自动恢复。

---

## 构建与打包

### 工具链要求

- **Rust**：`1.99.1`（Windows 使用 MSVC 工具链，路径配置在 `windows/build.json`）
- **Windows**：.NET 10 SDK + PowerShell
- **macOS / iPhone**：Xcode（macOS 14.0+ SDK / iOS SDK）

### 常用命令

```powershell
# Windows：编译 Rust 核心并自包含发布到 build/windows/x64/Release/QuickTransfer.exe
powershell -File windows/build.ps1

# Windows：仅重新编译 WPF 界面（跳过 Rust 核心）
powershell -File windows/build.ps1 -SkipCore
```

```bash
# macOS：编译 Rust 静态库并构建 Release 应用
/usr/bin/python3 scripts/build.py mac --configuration Release

# iPhone：构建 Release 应用（SSH 环境需要桌面钥匙串签名时可改用 desktop_build.py）
/usr/bin/python3 scripts/build.py ios --configuration Release
/usr/bin/python3 scripts/desktop_build.py --release

# 打包：生成 Mac zip、iPhone ipa 与源码归档包到 distribution/
/usr/bin/python3 scripts/package.py
```

> 源码仓库不包含 Cargo 与 NuGet 离线依赖缓存，首次构建需联网拉取依赖。旧版 WinUI 产物归档在 `build/archive/`，当前 Windows 端已完全迁移至 WPF 且自带 .NET 运行时，无需安装 Windows App SDK。

---

## 数据目录与配置文件

### 各端存储位置

| 平台 | 应用配置与数据目录 | 默认文件保存位置 |
| --- | --- | --- |
| Windows | `%LOCALAPPDATA%\QuickTransfer` | `%USERPROFILE%\Downloads\快传`（可在设置中修改） |
| macOS | `~/Library/Application Support/QuickTransfer` | 应用数据目录内 `received/` |
| iPhone | App Group (`group.com.chongyang.quicktransfer`) 下 `Library/Application Support/QuickTransfer` | App Group 内 `received/`，可在预览页存至相册 |

### 核心文件说明

| 文件 / 目录 | 用途 |
| --- | --- |
| `settings.json` | 界面偏好、设备名、监听端口、接收目录、HEIC 转换策略、缓存保留天数、置顶路径 |
| `identity.json` | 本机 TLS 私钥、自签名证书与设备指纹（**切勿提交到仓库或分发给他人**） |
| `trusted.json` / `known.json` | 已信任证书指纹列表 / 传输核心记忆的局域网设备信息 |
| `last-peers.json` | 界面最近连接设备缓存（用于离线占位显示） |
| `received-files.json` | Windows 接收文件落地路径与批次记录（修改保存目录后仍兼容显示旧路径文件） |
| `outbox/` / `originals/` | 待发与重发文件缓存（按保留天数清理）/ Windows HEIC 转换前的原图备份 |

---

## 当前范围与使用边界

- **接收策略与安全边界**：支持在设置中切换“自动接收 / 仅信任设备自动 / 每次确认”，可按需开启确认弹窗与可信设备记录；支持顶部一键清理历史记录（仅移除记录，不删除磁盘已保存文件）。
- **端口冲突处理**：若本机已运行官方 LocalSend 占用 `53317`，可在设置中修改端口（Windows 修改设备名或端口后会自动重启接收服务，传输进行中禁止修改）。
- **未实现范围**：暂不支持文件夹整包传输、LocalSend 网页分享、PIN 校验输入界面、断点续传及后台剪贴板自动同步。
- **开发调试说明**：`--verify-config` 仅在显式传入检查配置时启用，Apple Release 构建不编译验证代码；详细迭代记录与待人工验收项见 `当前进度.txt`。
