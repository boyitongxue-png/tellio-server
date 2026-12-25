# Tellio Server

<img align="right" width="180" src="docs/icon.png" alt="Tellio Server icon">

一个轻量、原生、零依赖的 macOS 菜单栏 / 桌面性能监控小工具。
单文件 SwiftUI 应用，实时查看 CPU、GPU、内存、显存、存储和占用最高的进程，还能缩成一枚桌面悬浮球。

[Features](#功能) · [Screenshots](#界面) · [Build](#从源码构建) · [Usage](#使用) · [License](#许可)

## 功能

- **系统概览** — CPU 使用率与负载、GPU 使用率与渲染器、内存、GPU 显存、存储占用与读写速率
- **实时走势** — CPU / GPU 近几十秒的折线趋势
- **进程监控** — 面板内高占用 Top 6；独立进程窗口可按 CPU / 内存排序、按名称或 PID 搜索，并可一键打开「活动监视器」
- **三种形态** — 完整面板 / 迷你条 / 圆形悬浮球，随时切换
- **悬浮球** — 双击展开完整面板，拖动移动，右键菜单快速操作
- **菜单栏图标** — 实时显示 CPU / GPU 百分比，可隐藏、折叠、置顶、退出
- **深浅色自动适配** — 界面所有配色跟随系统外观切换
- **隐私友好** — 所有指标均在本机通过系统 API 读取，不联网、不上报、无统计

## 界面

| 完整面板（深色） | 进程列表（深色） |
| :---: | :---: |
| <img src="docs/panel-dark.png" width="320" alt="panel dark"> | <img src="docs/process-dark.png" width="460" alt="process list dark"> |

> 同一套布局在浅色模式下会自动切换为浅色主题。

## 环境要求

- macOS 13 Ventura 及以上
- 编译需要 Xcode Command Line Tools（`xcode-select --install`），无任何第三方依赖

## 从源码构建

```bash
git clone https://github.com/boyitongxue-png/tellio-server.git
cd tellio-server
./scripts/build.sh
open "build/Tellio Server.app"
```

构建脚本会编译 `arm64` 与 `x86_64` 两个架构并合并为通用二进制，自动组装 `.app` 并做 ad-hoc 签名。

由于没有使用 Apple 开发者证书签名 / 公证，首次从浏览器下载后打开若被 Gatekeeper 拦截，请右键 → 打开，或执行：

```bash
xattr -dr com.apple.quarantine "/Applications/Tellio Server.app"
```

## 使用

- **拖动**：按住面板任意空白处拖动即可移动窗口
- **完整面板**：右上角三个按钮分别切换悬浮球、迷你条、隐藏
- **悬浮球**：双击展开完整面板；单击不做操作，拖动移动位置；右键弹出菜单
- **菜单栏**：点击菜单栏里的 CPU / GPU 状态可显示 / 隐藏、切换形态、打开进程窗口、置顶、退出

### 启动参数

| 参数 | 作用 |
| :--- | :--- |
| `-bubble` | 以悬浮球形态启动 |
| `-collapsed` | 以迷你条形态启动 |
| `-processes` | 启动时同时打开进程窗口 |
| `-light` / `-dark` | 强制使用浅色 / 深色外观（调试用） |

### 数据来源

所有指标均为本地实时采样（约每秒刷新）：

- CPU / 内存 / 负载：`host_processor_info`、`host_statistics64`、`getloadavg`
- GPU 与显存：`IOAccelerator`（IOKit）
- 存储容量与 I/O：`FileManager`、`IOBlockStorageDriver`
- 进程 CPU / 内存：`proc_pid_rusage`（`RUSAGE_INFO_V0`）、`proc_taskinfo`

## 项目结构

```
.
├── Sources/TellioServer.swift    # 全部源码（单一文件）
├── Resources/
│   ├── Info.plist                # 应用信息
│   ├── AppIcon.icns              # 应用图标
│   └── icon-1024.png             # 图标源图
├── tools/make_icon.swift         # 用 CoreGraphics 生成图标的脚本
├── scripts/build.sh              # 一键构建通用二进制 .app
├── docs/                         # README 配图
└── .github/workflows/build.yml   # CI 自动构建并上传产物
```

重新生成图标（可选）：

```bash
swift tools/make_icon.swift /tmp/icon-1024.png
```

## 许可

[MIT](LICENSE) © 2026 boyitongxue-png
