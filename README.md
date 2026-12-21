# UpdateScan v3.24（Windows · macOS · Linux 跨平台硬件/软件/驱动自动检测与更新管家）

[![Multi-OS CI](https://github.com/hesdsa/UpdateScan/actions/workflows/ci.yml/badge.svg)](https://github.com/hesdsa/UpdateScan/actions/workflows/ci.yml)
[![Latest Release](https://img.shields.io/github/v/release/hesdsa/UpdateScan?label=Release&color=2563eb)](https://github.com/hesdsa/UpdateScan/releases/latest)
[![License](https://img.shields.io/badge/License-Apache_2.0-green.svg)](./LICENSE)
[![Platforms](https://img.shields.io/badge/Platforms-Windows%20%7C%20macOS%20%7C%20Linux-0ea5e9)](https://github.com/hesdsa/UpdateScan/releases/latest)
[![MCP Ready](https://img.shields.io/badge/MCP-Read--Only%20AI%20Server-8b5cf6)](#mcp-ai-访问)

**简体中文** | [English](./README.en.md) | [下载最新版](https://github.com/hesdsa/UpdateScan/releases/latest) | [商业版与 Open-Core 版本矩阵](./COMMERCIAL.md) | [安全架构与漏洞披露](./SECURITY.md) | [贡献指南](./CONTRIBUTING.md)

### 全平台一键下载（[GitHub Releases](https://github.com/hesdsa/UpdateScan/releases/latest)）

| 操作系统 | 推荐安装包 | 运行要求 | 说明 |
| :--- | :--- | :--- | :--- |
| **Windows 10 / 11（标准安装）** | `UpdateScan-Setup-v3.24.exe` | 系统自带 PowerShell 5.1 | 标准安装向导，自动生成快捷方式与开始菜单 |
| **Windows 10 / 11（绿色便携）** | `UpdateScan-v3.24-Portable.zip` | 零安装、解压即用 | 双击 `UpdateScan.exe` 直接打开零黑窗 GUI |
| **macOS（Apple Silicon / Intel）** | `UpdateScan-v3.24-macOS-Universal.tar.gz` | Python 3.8+（零 `pip` 依赖） | `bash install.sh` 后支持 `updatescan -i` / `--web` / `--mcp` |
| **Linux（Ubuntu / Debian / Fedora / Arch）** | `UpdateScan-v3.24-Linux-Universal.tar.gz` | Python 3.8+（零 `pip` 依赖） | 支持 APT / DNF / Pacman / Flatpak / Snap / AppImage |
| **完整性校验** | `SHA256SUMS.txt` | — | 所有四端产物均由 GitHub Actions 自动生成 SHA-256 校验值 |

全平台（**Windows / macOS / Linux**）软件资产盘点、官方源交叉核验、**16 类工业/科研软件保护锁** 与 **原生 MCP AI 接口** 工具箱：
- **自动配置画像与智能勾选（v3.22 新增）**：打开即 1 秒内自动检测安装者电脑的 **CPU/核数、内存、显卡、磁盘、主板/BIOS、已装软件与驱动健康**，扫描后自动预勾选官方核实的安全更新项，支持 GUI「推荐勾选」、Windows CLI `-Interactive` 与 macOS/Linux `-i` 交互式按编号勾选更新，以及 `--web` 网页版复选框与命令生成
- **Windows 原生版**：零黑窗 `UpdateScan.exe` 图形界面 + PowerShell 5.1 引擎（`WinGet` / `Microsoft Store` / `Windows Update COM` / `PnP 驱动` / 数字签名与版本回验 / `PCTools` PC 助手）
- **macOS 原生版**（`cross-platform/updatescan.py`，零第三方依赖）：支持 `Homebrew`（Formulae & Casks）、`Mac App Store`（`mas`）、`/Applications/*.app` `Info.plist` 扫描、`Brewfile` 装机束导出、`--web` 本地控制台与 `--mcp` 服务
- **Linux 原生版**（`cross-platform/updatescan.py`，零第三方依赖）：支持 `APT/dpkg`、`DNF/RPM`、`Pacman`、`Flatpak`、`Snap`、`AppImage` 扫描、`restore-bundle.sh` 装机束导出、`--web` 本地控制台与 `--mcp` 服务
- **跨系统多机合规看板（Lab & Enterprise Fleet）**：支持汇总实验室/团队内任意混合 Windows + macOS + Linux 节点的 `ScanReport.json`，一键生成 `FleetReport.html` 合规总览看板

两个独立软件，共用同一份共享模块与 config.ini：

- **UpdateScan 更新管家**（`UpdateScan.vbs`）：软件 / 驱动更新扫描、并发安装、软件卸载、更新趋势
- **PC 助手**（`PCTools.vbs`）：垃圾清理、强制删除、性能加速（游戏优化）、开机启动项管理

Windows 每日更新扫描软件：盘点本机全部软件与驱动，检查可用更新（**所有结果均为本机适配项**），生成报告与日志。
默认以**图形界面**运行，双击即开、全程无终端窗口；命令行菜单保留给脚本调用。两者共用同一份配置，互不覆盖。

## 快速开始

1. 把整个文件夹放到固定位置（例如 `C:\Users\<你的用户名>\Scripts\UpdateScan` 或 `D:\Tools\UpdateScan`）——**请保持文件夹内所有文件完整**，`Config.ps1` 与 `UpdateScan.Shared.psm1` 是共用模块
2. **双击 `UpdateScan.vbs` 打开「更新管家」；双击 `PCTools.vbs` 打开「PC 助手」**，全程不会出现任何终端窗口
3. 首次启动会各自在桌面自动创建带图标的快捷方式（`UpdateScan.lnk` / `PC助手.lnk`）
4. 更新管家打开即自动扫描；PC 助手在「垃圾清理」页点「扫描垃圾」后一键清理，「性能加速」页开启游戏优化

> 双击 `UpdateScan.cmd` 也会转发到图形界面，但 `.cmd` 本身是控制台程序，可能闪一下黑窗；**追求零终端请用 `.vbs` 或桌面快捷方式**。
> 命令行菜单仍保留给脚本调用：`powershell -NoProfile -ExecutionPolicy Bypass -File .\Menu.ps1`

**更新管家界面（v2.6）**：无边框窗口 + 深色侧边导航 + 浅色圆角卡片，五个页面：

- **扫描结果**：本机配置、三张统计卡片（可升级应用 / Windows 与驱动 / 已排除）、可升级应用与更新列表（显示已勾选数量与合计体积），勾选后一键安装；右键可复制 ID / winget 命令 / 加入「永不更新」，双击查看详情
- **软件清单**：本机全部已安装软件（注册表实时枚举），关键词过滤，右键 **winget 静默卸载**（带确认与 15 分钟看门狗），双击查看详情
- **更新趋势**：最近 14 天待处理更新**堆叠柱状图**（可升级应用 / Windows 更新 / 组件三色）+ 明细列表（数据来自 history.csv）
- **安装进度**：总体百分比、Windows/驱动下载速度与进度、应用并发安装逐项状态、深色日志区、完成后一键**重新扫描**
- **设置**：安装位置、并发路数、默认勾选、永不更新清单、**开机自启 / 最小化到托盘 / 记住窗口位置 / 注册每日计划任务**、报告文件夹 / 快捷方式 / 关于

**PC 助手界面（PCTools.ps1）**：两个标签页 —— 「垃圾清理 / 强制删除」与「性能加速 / 启动项」，详见下文 [PC 助手](#pc-助手清理与性能加速) 章节。

**系统托盘**：最小化时隐藏到托盘（设置里可关），扫描 / 安装完成后气泡通知，托盘菜单可打开主界面或立即扫描。双击标题栏最大化 / 还原，窗口位置与大小可记住。

**命令行菜单（高级，需手动运行 `Menu.ps1`）：**

```
 1. 立即扫描（仅检查，生成报告）
 2. 立即扫描并自动更新（并发升级应用 + 安装 Windows/驱动更新，需管理员授权）
 3. 注册 / 重新注册每日计划任务（仅检查）
 4. 注册每日计划任务并自动安装（需管理员授权）
 5. 删除每日计划任务
 6. 修改每日运行时间
 7. 打开报告文件夹
 8. 创建桌面快捷方式
 9. 设置不更新的软件（排除关键词）
10. 查看最新扫描摘要
11. 查看最近 14 天更新趋势
 0. 退出
```

**图形界面**：三个标签页（扫描结果 / 安装进度 / 设置），可逐项勾选要更新的应用与驱动、设置并发路数、安装位置、跳过清单，并实时显示下载速度与进度。

桌面快捷方式：首次启动图形界面时自动创建（已存在则不覆盖）；也可在「设置」页或菜单选 **8** 手动生成，图标自动关联。

## 不更新某些软件（排除机制）

Zemax、CAD 等工程软件对版本/许可证敏感，默认**不检查、不升级**：

- `config.ini` 的 `Excludes=`（分号分隔关键词，菜单 9 修改）：软件**名称或包 ID 包含任一关键词即排除**
- `config.ini` 的 `SkipApps=`（逗号分隔应用 ID，图形界面「设置」页修改）：**永不更新**的应用 ID
- 默认值：`zemax;autodesk;autocad;cad`
- **两处设置会合并生效**：不管是在菜单还是图形界面里设置的排除项，扫描、自动升级、组件升级都会遵守
- 排除项在报告的 `AppUpdates.csv` 中标注 `Excluded=是`，摘要中单独计数，绝不参与自动升级
- 图形界面里被排除的应用显示为灰色、默认不勾选

## 配置文件（config.ini，统一由 Config.ps1 读写）

| 键 | 含义 | 由谁维护 |
|---|---|---|
| `Time` | 每日计划任务运行时间（HH:mm） | 菜单 6 / 计划任务脚本读取 |
| `Excludes` | 不更新的关键词（分号分隔） | 菜单 9 |
| `SkipApps` | 永不更新的应用 ID（逗号分隔） | 图形界面设置页 |
| `KeepDays` | 报告保留天数（默认 30） | 手工编辑 |
| `MaxParallel` | winget 并发升级路数 1-8（默认 4） | 图形界面设置页 / 手工编辑 |
| `InstallLocation` | 应用安装位置（留空=默认） | 图形界面设置页 |
| `AutoWindows` | 扫描后默认勾选系统更新（true/false） | 图形界面设置页 |
| `AutoDriver` | 扫描后默认勾选驱动更新（true/false） | 图形界面设置页 |
| `MinimizeToTray` | 最小化时隐藏到系统托盘（true/false） | 图形界面设置页 |
| `RememberWindow` | 记住窗口位置与大小（true/false；位置存于 WindowLeft/Top/Width/Height 键） | 图形界面设置页（关窗时自动写入） |

> 早期版本三处各自读写、保存时整体覆盖，导致**在图形界面点一次「保存设置」就把菜单的排除清单和 KeepDays 抹掉**。v1.1 起统一走 `Config.ps1`：所有写操作都是「先读完整配置 → 只改本次要改的键 → 整体保存」，未知键也原样保留。手工编辑同样安全。
> v2.3 起保存改为**原子替换**（临时文件 + Replace）：进程中途崩溃 / 断电不会留下半写的 config.ini；跨进程用命名 Mutex 保护读-改-写，GUI 与菜单并发保存不再互相覆盖。

## 文件说明

| 文件 | 作用 |
|---|---|
| `UpdateScan.vbs` | **推荐入口**：无窗口启动器，双击零终端直接打开「更新管家」图形界面 |
| `UpdateScanGUI.ps1` | 更新管家图形界面（无边框现代 UI，含 `-SelfTest` 自检开关） |
| `UpdateScan.ElevatedInstall.ps1` | **提权安装助手**：图形界面非管理员时由 `Start-Process -Verb RunAs` 调用，负责 Windows/驱动安装并把日志回传给主界面（勿单独删除） |
| `UpdateScan.cmd` / `UpdateScanGUI.cmd` | 兼容入口，转发到 VBS（`.cmd` 自身可能闪一下黑窗） |
| `PCTools.vbs` | **PC 助手入口**：无窗口启动器，打开「清理与性能加速」 |
| `PCTools.ps1` | PC 助手图形界面（垃圾清理 / 强制删除 / 性能加速 / 启动项；`-AutoClean -OnceDaily` 为无界面自动清理入口，含 `-SelfTest`） |
| `PCTools.cmd` | PC 助手兼容入口，转发到 VBS |
| `Menu.ps1` | 命令行交互菜单（高级用途） |
| `Check-Updates.ps1` | 扫描引擎，可单独手动 / 计划任务运行 |
| `UpdateScan.Shared.psm1` | **共享模块**：winget 解析 / Windows 更新搜索与安装 / 垃圾清理 / 强制删除 / 性能项 / 启动项等全部业务逻辑（三个界面与引擎共用，勿单独删除） |
| `Config.ps1` | **统一配置模块**（原子写入，勿单独删除） |
| `Register-DailyTask.ps1` | 注册 / 删除计划任务（支持 `-CleanJunk` 每日顺带清理） |
| `config.ini` | 配置文件（见上表） |
| `UpdateScan.ico` | 程序图标 |
| `README.md` | 本说明 |

## 扫描内容（全部仅针对本机适配项）

| 类别 | 来源 | 适配性保证 | 结果文件 |
|---|---|---|---|
| 已安装软件清单 | 注册表 Uninstall 键 | 本机实际安装的软件 | `Software.csv` |
| 可升级应用 | winget（JSON 优先，文本表格兜底） | 只列本机已安装的软件 | `AppUpdates.csv` |
| Windows 更新 / 驱动 / 病毒定义 | Windows Update（COM 接口） | 微软按本机硬件 ID + 系统版本过滤，只返回适用项（驱动与具体设备型号匹配） | `WindowsUpdates.csv` |
| Windows 组件（PowerShell / .NET / Edge / VC++ 等） | 本地版本 vs winget 目录 | 只查本机**已安装**组件，且只在其**同大版本线内**查补丁（装的是 .NET 8 就只查 8.x，不会推 9.x） | `Components.csv` |
| 第三方驱动清单 | Win32_PnPSignedDriver | 本机实际安装的驱动 | `Drivers.csv` |

报告输出：`%USERPROFILE%\UpdateScan\<运行时间戳>\`（Summary.txt 摘要 + 5 个 CSV 明细 + Scan.log 日志），自动保留最近 30 天（`KeepDays` 可改）。

**每次扫描完成后**：
- 弹出 Windows 桌面通知（发现多少更新 / 是否需要重启），**点击通知直接打开报告文件夹**
- 固定写入 `C:\Users\<用户名>\UpdateScan\最新摘要.txt`、机器可读 `LatestReport.json` 与**单文件可视化体检报告 `LatestReport.html`**（各批次目录下同步生成 `ScanReport.json` 与 `Report.html`，支持深浅主题自适应与浏览器一键打印导出 PDF）
- 支持**装机软件束（Software Bundle）一键导出与重装恢复**：在图形界面「设置 > 导出装机软件束」即可自动生成 `SoftwareBundle.json`、微软标准 `WingetImport.json` 与 `Restore-Bundle.ps1` 恢复脚本（自动跳过 Zemax / AutoCAD 等受保护工程软件，并附无 WinGet 软件的官网下载链接）
- 支持**便携模式与标准安装模式自适应**：便携文件夹直接原位读写 `config.ini`；打包部署至 `Program Files` / `WindowsApps` 等只读目录时自动将用户配置与运行缓存重定向到 `%LOCALAPPDATA%\UpdateScan`
- 原生支持 **AI 访问（MCP 服务器模式）**：运行 `UpdateScan.exe --mcp`（或在图形界面「设置 > 交给 AI 配置 (MCP)」一键复制指令），即可让 Claude、Antigravity、Cursor、Codex 等 AI 客户端通过只读 MCP 接口查询本机软件清单、双源更新核实、官网覆盖率、驱动健康度与工程软件保护锁状态
- 内置 **「智能识别工程软件并加锁」向导**：自动检测本机已装的 Zemax、AutoCAD/Autodesk、Ansys、COMSOL、LabVIEW/NI、SOLIDWORKS、MATLAB、Vivado 等 16 类对许可证/版本敏感的科研与工业套件，一键补齐保护锁
- 提供 **模块化架构（`Modules\`）与标准发行打包工程（`Packaging\`）**：运行 `Packaging\Build-Installer.ps1` 即可自动编译、自检、回归测试并产出便携发行包 `dist\UpdateScan-v3.19-Portable.zip` 及 Inno Setup 安装包
- 追加一行到 `history.csv`，菜单 **11** 查看最近 14 天趋势

## 命令行方式（高级）

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\Check-Updates.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .\Check-Updates.ps1 -Install          # 检查并安装（需管理员）
powershell -NoProfile -ExecutionPolicy Bypass -File .\Check-Updates.ps1 -SkipComponents   # 跳过组件检查
```

可选参数：`-Install`、`-SkipWinget`、`-SkipWindowsUpdate`、`-SkipDriverInventory`、`-SkipComponents`、`-OnceDaily`、`-CleanJunk`、`-MaxParallel 1~8`、`-ExcludeKeywords`、`-NoManualDriverFallback`、`-ReportRoot <路径>`

> `-CleanJunk` 在扫描结束后自动清理常规垃圾（用户临时文件、系统临时文件、更新下载缓存、缩略图缓存、错误报告与崩溃转储），**不含回收站**；释放体积写入摘要。

> 请带上 `-ExecutionPolicy Bypass`：系统默认执行策略可能禁止直接运行本地 .ps1（启动器与计划任务已内置该参数）。

**退出码**：`0` 无更新；`1` 发现可用更新（含"执行安装后仍有剩余"）；`2` 运行出错。
（计划任务"上次运行结果 0x1"属正常，表示发现了更新）

## 扫描后自动更新

- **立即更新**：菜单选 **2**（或命令行 `-Install`）—— 先扫描，然后**并发**升级全部可升级应用（默认 4 路 winget 同时下载，`-MaxParallel 1~8` 可调；MSI 类安装包由 Windows Installer 自动排队执行），并安装 Windows / 驱动更新，结束后重新复查并报告剩余数量。
- **实时进度**：应用升级时每 3 秒输出一行看板（已完成数 + 各路下载百分比）；Windows/驱动更新逐个报告下载大小与安装结果；全部结果写入 `AppInstallResults.csv`。
- **驱动直连兜底**：当系统下载传输层因 VPN / 按流量计费网络拒绝启动时（表现为 ResultCode=0），自动改用直连通道从微软官方地址下载**同一个**驱动包并 `pnputil` 安装（适配性由 Windows 更新判定，不变）。参数 `-NoManualDriverFallback` 可关闭此兜底。
- **智能跳过列表**：winget 报"新版本不适配本机系统"的包，自动记录到 `.skipapps`，**30 天内不再重试**；报告中单列"自动跳过"计数，到期自动恢复。
- **组件自动升级**：`-Install` 模式下，有新版本的组件（Edge / WebView2 / .NET 运行库等）也走 winget 官方通道自动升级，且**同样遵守排除清单**。
- **每天自动更新**：菜单选 **4**（管理员授权）重新注册计划任务，之后每天到点自动"扫描 + 安装"。
- `-Install` 的覆盖范围：winget 应用 + Windows 更新 / 驱动 / 病毒定义。非管理员运行时，用户级应用仍可升级，系统级项会跳过并提示。
- 单个软件升级失败不影响其他软件；需要重启或带独立更新器的软件会在"剩余"清单中提示，可手动处理。

## 计划任务

- 推荐用菜单（选项 3 / 4 / 5）注册与管理；命令行等价：
  - `.\Register-DailyTask.ps1 -Time 10:00` —— 每天 10:00 仅检查
  - `.\Register-DailyTask.ps1 -Time 10:00 -Install` —— 检查并自动安装（管理员）
  - `.\Register-DailyTask.ps1 -Remove` —— 删除
- 未指定 `-Time` 时自动沿用 `config.ini` 的 `Time`；修改配置时间后需重新注册生效
- 非管理员注册 = 普通权限（仅检查）；管理员注册 = 可自动安装
- **双触发器**：每天 `Time` + 登录后 10 分钟补跑——机器 10:00 睡眠/关机也不漏跑；引擎的 `-OnceDaily` 守护保证**每天最多跑一次**（手动运行不受限）
- 默认"仅当用户登录时运行"；计划任务带 3 小时执行上限与错过补跑（StartWhenAvailable）

## 稳定性与可靠性设计

- 每个检查部分独立 try/catch，单点失败不影响整体与后续部分
- 完整运行日志（Scan.log），报告自动清理（保留 30 天）
- 零第三方依赖：仅系统自带 Windows PowerShell 5.1 + winget，无需安装任何模块
- 所有 .ps1 均为 **UTF-8 with BOM**（Windows PowerShell 5.1 读取中文的必要条件）
- 更新检查为只读查询；只有明确选择"安装"（-Install / 菜单 2 / 4 / 图形界面"开始安装"）才会改动系统
- 版本查询失败时如实显示"仓库查询失败"，绝不猜测、不误报"有新版本"
- `-OnceDaily` 的"今天已跑"标记写在 `finally` 中：即使主流程中途出错，当天也不会被开机补跑反复触发

## PC 助手（清理与性能加速）

独立软件 `PCTools.vbs` / `PCTools.ps1`，与更新管家共用共享模块与 config.ini。

**「垃圾清理 / 强制删除」页**

- **七类垃圾**：用户临时文件、Windows 系统临时文件、更新下载缓存、缩略图缓存、错误报告与崩溃转储、传递优化缓存、回收站
- **扫描 → 勾选 → 一键清理**，清理完自动重新统计；**先测后删再测**统计真实释放量；被占用 / 无权限文件自动跳过并如实报告
- **新文件保护窗（v2.6）**：只清理修改时间早于 N 小时的文件（默认 24，可调 0-720），防止误删正在使用的安装包 / 下载缓存；跳过数量如实显示，并写入审计日志 `%USERPROFILE%\UpdateScan\Cleanup.log`
- **安全护栏（v2.6）**：Windows、Program Files、ProgramData、用户主目录 / Documents / Desktop / Downloads、`Windows\Installer`、`WinSxS`、`Prefetch` 等关键位置即使被误配进清理类别也会被强制拦截
- **管理员深度清理**：UAC 提权清除普通权限删不掉的内容，结果弹窗报告
- **强制删除**：支持拖拽；三级策略（`Remove-Item -Force` → `takeown + icacls` 取得所有权 → 排程下次重启自动删除）；磁盘根目录与系统关键目录拒绝删除
- **每日自动清理**：勾选后 UpdateScan 每日任务自动带 `-CleanJunk`；也可单独注册无界面任务：`PCTools.ps1 -AutoClean -OnceDaily`

**「性能加速 / 启动项」页**

- **游戏与系统性能优化**（勾选 → 应用，全部可一键恢复 Windows 默认）：
  - **Windows 游戏模式**：游戏时优先分配 CPU / GPU 资源
  - **禁用 Xbox 后台录制 (Game DVR)**：释放游戏时的 CPU 与磁盘开销——最常见的"免费"游戏提速项
  - **硬件加速 GPU 计划 (HAGS)**：GPU 调度交给显卡硬件，降低输入延迟（需管理员 + 重启生效）
  - **高性能电源计划**：避免 CPU 降频（需管理员；笔记本用电池会更耗电）
- **开机启动项管理**：枚举注册表 Run 键（HKCU / HKLM / 32 位）与用户启动文件夹；**禁用 = 移入备份区**（`HKCU\Software\UpdateScan\StartupBackup` 与 `%USERPROFILE%\UpdateScan\StartupBackup`），随时可恢复；HKLM 项自动合并为一次 UAC 授权
- **快捷工具**：刷新 DNS 缓存、重启资源管理器（释放内存 / 修复托盘）

## v3.1 深度优化

| 类别 | 项 | 说明 |
|---|---|---|
| **稳定性** | winget 调用超时封装 | 新增 `Invoke-WingetWithTimeout`（Start-Process + WaitForExit 超时 + 杀进程）：升级列表 / 目录版本查询全部带超时（240s / 90s），winget 网络挂起不再卡死扫描 |
| **安全** | 安装前自动系统还原点 | `-Install` 且管理员时自动 `Checkpoint-Computer`（config `AutoRestorePoint` 可关；当日已建 / 系统还原禁用时不阻断）；管家设置页新增开关 |
| **稳定性** | GUI 扫描看门狗 | 更新管家扫描超过 10 分钟无完成（WU 服务无响应）自动终止后台作业并恢复界面 |
| **稳定性** | PC 助手忙碌看门狗 | 后台操作 15 分钟无回音自动解锁按钮，不再永久禁用 |
| **可用性** | PC 助手系统托盘 | 最小化隐藏到托盘、双击恢复、托盘菜单；后台操作中关窗先确认 |
| **架构** | UI 绘制函数去重 | `New-USRoundedPath` / `Set-USRound` 上收共享模块，两个 GUI 删除各自副本 |
| **功能** | 趋势页清理列 | history.csv 新增「清理MB」列（旧记录显示 —），趋势明细可见每次顺带清理的释放量 |

## v3.3 安装进度页重构

| 类别 | 项 | 说明 |
|---|---|---|
| **视觉** | 环形总进度 + 渐变总览卡 | 左侧环形进度（平滑动画）、状态、下载/安装/完成计数与已用时；右上保留「重新扫描」 |
| **视觉** | 下载 / 安装双阶段卡 | 下载卡：Windows/驱动实际百分比 + 下载速度 + 应用已下载数；安装卡：已处理项目数 + 当前安装项 |
| **视觉** | 卡片式应用进度 | 每个应用一张卡片：名称、阶段胶囊（下载中/安装中/已完成/失败/已跳过）、进度条、结果与退出码 |
| **视觉** | 彩色日志 | RichTextBox 按行着色：错误红、成功绿、提示橙，自动滚动 |
| **进度** | winget 阶段解析 | 后台把 winget 输出重定向到临时日志，解析"正在下载 / 启动程序包安装 / 已成功安装"阶段；命令行不输出百分比时使用不确定进度动画 |
| **统计** | 失败/跳过可见 | 失败应用显示真实退出码；`-1978335189` 标为"已跳过"并写入 `.skipapps`；总览显示"已完成（有失败）" |
| **性能** | 界面响应提速 | 进度页文本/进度条/胶囊按"值变化才刷新"；日志批量关闭重绘后一次刷新、单 tick 上限 600 条消息；软件清单过滤 300ms 防抖、非当前页延迟填充；勾选统计合并到 tick 更新；窗口先画首帧再启动扫描 |
| **内核** | 扫描提速 | winget 升级列表磁盘缓存（8 分钟内重复扫描直接读缓存，跳过最慢的 winget 枚举）+ PnP 硬件厂商枚举进程内缓存（避免重复 CIM 查询） |
| **视觉** | 导航细节 | 导航图标统一为单色几何符号（去除跨平台渲染不一致的 emoji）；选中页加左侧高亮指示条 |

## v3.2 修复：Windows / 驱动更新"总是下载失败"

| 类别 | 项 | 说明 |
|---|---|---|
| **修复（关键）** | 已下载更新被误报"下载失败" | Windows Update 可能已把更新下载完成（`IsDownloaded=True`）。旧代码仍对它调用 `Download()`，返回 `ResultCode=4 / 0x80240044` 后按失败处理 → 日志红字"下载失败" → 后续直接跳过安装。现改为：已下载项直接进入安装队列并标注"已下载（跳过重复下载）" |
| **修复** | 逐项结果判定 | 下载结果改用 `GetUpdateResult(0)` 的逐项 `ResultCode`，并以 `IsDownloaded` 为最终判据，兼容"返回 3/4 但内容其实已完整"的情况 |
| **修复** | 整批 / 直连兜底误触发 | 整批下载与驱动直连兜底只处理仍未下载成功的项，已缓存更新不再重复触发失败 |
| **修复** | 过期链接被误判为 VPN 拦截 | 直连链接的 `P1` 参数是过期时间；过期后微软 CDN 返回 HTTP 403（openresty）。旧版把 403 误报成"被 VPN/代理拦截"。现先校验链接时效，403 时给出"链接已过期"的准确提示 |
| **可用性** | 非管理员安装改为提权子进程 | `IUpdateInstaller` 仅管理员可用。图形界面检测到非管理员时，改为启动 `UpdateScan.ElevatedInstall.ps1`（`Start-Process -Verb RunAs`），主窗口保持打开并实时显示子进程日志；安装结束按 ResultFile 判定成功/失败。不再关闭重开主窗口，不会闪退 |
| **稳定性** | 提权助手提前退出导致进度卡住 | 驱动安装会交接给 Windows 更新服务 / TrustedInstaller，提权子进程可能提前退出且不写 ResultFile；旧逻辑用 `Process.HasExited` 等待会永远停在 67%。现改为按 PID 存活检测 + 结果文件 + 重新扫描待安装列表判定，并逐项标注"已完成 / 仍待安装"；驱动已交接给系统时也能正确收尾 |
| **修复** | 应用失败时退出码为空 | 后台 runspace 里 `Start-Process -PassThru` 的 `ExitCode` 实测为 `$null`，界面因此显示"失败 (退出码 )"。改用 .NET `Process` 启动 winget，退出码稳定可读，失败原因不再丢失 |
| **可用性** | GUI 与 CLI 共用 .skipapps | 图形界面现在也读取 `.skipapps`：新版不适配本机的应用（如 Xiaomi MiMo）显示为"自动跳过（至日期）"并取消勾选，不再每次红字失败；GUI 安装遇到 `-1978335189` 时会自动写入 30 天跳过 |

> 复现环境：`tlu.dl.delivery.mp.microsoft.com` 的缓存链接已于 2026-11-07 过期（403），但两个更新本身早已下载完成；旧版因此每次都显示下载失败。修复后同一环境下会直接进入安装阶段。

## 架构总览

```
桌面快捷方式（蓝色=更新管家 / 绿色=PC助手）
   │ wscript 零终端启动
   ▼
UpdateScanGUI.ps1（更新管家）      PCTools.ps1（PC 助手）
  扫描/安装/卸载/趋势/设置           清理/强删/电竞/性能/启动项
   └────────────┬──────────────────────┘
                ▼  Import-Module（全部业务逻辑沉淀于此）
      UpdateScan.Shared.psm1
        winget解析/超时封装 · WU搜索与安装 · 驱动直连兜底
        垃圾清理(保护窗/护栏) · 强制删除 · 性能项 · 启动项
        内存/刷新率/网络 · 活动日志 · 官方清理接口
                ▼
      Config.ps1（原子写 + Mutex，全部软件共用 config.ini）
                ▼
      %USERPROFILE%\UpdateScan\（报告 / 摘要 / history / Cleanup.log / Activity.log）

Check-Updates.ps1（引擎，计划任务 -OnceDaily [-Install] [-CleanJunk]）─┘ 同样依赖共享模块
Menu.ps1 / Register-DailyTask.ps1（CLI 管家）
```

## v3.0 架构 · 算法 · 界面

| 类别 | 项 | 说明 |
|---|---|---|
| **架构** | 统一活动日志 | 新增 `Write-USActivity` / `Get-USActivityLog`：三个软件 + 引擎的关键操作统一写入 `%USERPROFILE%\UpdateScan\Activity.log`；PC 助手全部操作（清理 / 强删 / 性能 / 启动项 / 电竞模式 / DNS / 刷新率）自动埋点，界面一键查看 |
| **算法** | 垃圾统计符号链接护栏 | 统计与删除均跳过 ReparsePoint（符号链接 / junction）：防统计越界、防误删链接指向的内容 |
| **算法** | 延迟测试预热包 | Ping 各 5 发、第 1 发不计入统计——排除 ARP / 路由建立造成的虚高 |
| **算法** | DNS 测速取中位数 | 各 4 次解析、首次预热、取中位数——单次抖动不再影响排名 |
| **功能** | PC 助手「查看活动日志」 | 一键用记事本打开 Activity.log，做过什么一目了然 |
| **功能** | F5 快捷扫描 | 更新管家任意页面按 F5 重新扫描 |
| **稳定性** | 定时器异常保护 | 两个 GUI 的 UI 定时器整体 try/catch：单次消息处理异常不再中断界面循环 |
| **UI** | PC 助手全面换装 | 浅蓝背景 + 白色圆角卡片分组 + 圆角扁平彩色按钮（主操作蓝 / 执行绿 / 潜在破坏红 / 辅助灰），与更新管家视觉统一 |

## v2.9 电竞模式

PC 助手新增第三个标签页「电竞模式」：

| 功能 | 说明 |
|---|---|
| **一键电竞模式 / 一键还原** | 开启 = 游戏模式 + 关后台录制 + 禁后台应用 + 游戏调度 MMCSS + 高性能电源（管理员项合并一次 UAC）+ 释放工作集内存 + 清理待机内存 + 刷新 DNS；还原 = 全部恢复 Windows 默认 |
| **实时状态仪表** | 内存负载 / 可用 / 进程数、当前与最高刷新率，每 2 秒自动刷新 |
| **网络优化** | **延迟测试**（网关 + 公共 DNS，各 4 发，延迟分级着色）；**DNS 测速并切换**（6 大公共 DNS 各解析 3 次测速 → 一键切到最快两个，当前 DNS 自动备份、随时还原）；**游戏 TCP 参数**（关闭 Nagle：TcpAckFrequency=1 + TCPNoDelay=1，仅活动网卡，可恢复） |
| **内存优化** | **释放工作集内存**（EmptyWorkingSet，前后对比显示释放量与进程数）；**清理待机内存**（NtSetSystemInformation MemoryPurgeStandbyList，ISLC 同款原理，需管理员） |
| **刷新率** | 读取主显示器当前/最高刷新率（同分辨率同色深枚举），**一键切到最高刷新率**——专治"高刷屏停在 60Hz"；临时生效、重启自动还原，可一键恢复 |
| **进程管理** | 按内存排序 Top 25，结束选中进程（双保险确认）；系统关键进程受保护不可结束 |
| **稳定性加固** | UI 定时器整体异常保护（单次异常不再中断界面循环）；SelfTest 覆盖三个标签页 |

## v2.8 继续借鉴：官方清理接口与系统修复

继续从 **winutil** 借鉴 Fixes（修复）思路与官方工具调用方式：

| 项 | 说明 |
|---|---|
| **官方磁盘清理接口** | 借鉴 Windows 自带磁盘清理机制：在 `VolumeCaches` 各处理器键写 `StateFlags0001` 白名单，再运行 `cleanmgr /sagerun:1`——用**微软自己的清理实现**处理临时文件、缩略图、DirectX 缓存、传递优化、升级日志、错误转储等；只启用安全白名单，绝不碰"以前的 Windows 安装"等高危类别 |
| **系统修复组**（4 项，全部官方工具 + UAC + 完成弹窗报告） | ① **SFC 系统扫描**（`sfc /scannow`，报告结果末尾）② **DISM 系统映像修复**（`RestoreHealth`，修复组件存储损坏）③ **重置 Windows 更新组件**（停服务 → SoftwareDistribution 改名备份 → 重启服务，专治更新卡死/反复失败，与更新管家配套）④ **网络重置**（Winsock/IP，需重启生效） |
| **性能项 6 → 8** | **卓越性能电源计划**（winutil 同款 `powercfg -duplicatescheme` 启用微软隐藏的 Ultimate Performance；台式机可选，恢复切回平衡）+ **视觉效果最佳性能**（关闭透明动画，需注销/重启生效，恢复=让 Windows 选择） |

## v2.7 学习 GitHub 后的增强

参考了 GitHub 上的两个标杆项目：**ChrisTitusTech/winutil**（Windows 优化工具，确认了游戏模式注册表值与"禁用后台应用"的做法及其 OriginalValue 恢复模式）与 **bleachbit/bleachbit**（按类别定义清理目标的模式）。

| 项 | 说明 |
|---|---|
| **性能项 +2** | 「禁用后台应用」（Store 应用不再后台常驻，用户级）与「游戏调度优化 MMCSS」（SystemResponsiveness=0、关闭网络节流、Games 任务优先级提升；管理员级，恢复即写回系统默认值 20/10/2/Medium/Normal） |
| **垃圾类别 +3** | 着色器缓存（DirectX / NVIDIA / AMD，清后游戏首次加载稍慢并自动重建）、系统更新日志 CBS（保护窗内的新日志不动）、旧系统备份 Windows.old（**高危**：双重确认 + 建议管理员执行，删除后无法回滚） |
| **DISM 组件存储清理** | 一键调用 Windows 官方 `Dism /Online /Cleanup-Image /StartComponentCleanup` 清理 WinSxS 中被取代的旧组件（通常可释放数 GB；管理员授权，耗时几分钟到十几分钟） |
| **性能项路由重构** | 应用 / 恢复不再硬编码项清单，按各行的 Admin 标记自动分流（用户级就地执行，管理员级合并为一次 UAC） |

## v2.6 优化与拆分记录

| 项 | 说明 |
|---|---|
| **拆分为双软件** | 更新管家（UpdateScanGUI.ps1）与 PC 助手（PCTools.ps1）独立界面、独立入口，业务逻辑全部沉淀在共享模块；各自文件更小、职责更清晰 |
| **清理准确性：新文件保护窗** | 默认只清理修改时间早于 24 小时的文件（`JunkMinAgeHours` 可调），正在下载的更新缓存、正在使用的安装包不再被误删 |
| **清理安全性：审计日志 + 纵深护栏** | 每次清理逐类别写入 `Cleanup.log`（释放量 / 跳过数 / 原因）；`Test-JunkPathSafe` 在删除前再次校验路径，关键系统目录双重保护 |
| **性能加速** | 新增性能项框架：游戏模式 / Game DVR / HAGS / 电源计划，状态实时读取、一键应用、一键恢复默认；需管理员项自动 UAC（结果弹窗回报） |
| **启动项管理** | 禁用 / 恢复完全可逆（备份区设计），HKLM 批量操作合并为一次提权 |
| **PC 助手独立调度** | `-AutoClean -OnceDaily` 无界面自动清理入口，带独立 `.cleanlastrun` 守护，可注册为自己的每日任务 |

## v2.5 清理功能明细（已并入 PC 助手）

| 功能 | 说明 |
|---|---|
| **垃圾清理** | 七类垃圾（用户临时文件、Windows 系统临时文件、更新下载缓存、缩略图缓存、错误报告与崩溃转储、传递优化缓存、回收站）：扫描显示各类文件数与体积 → 勾选 → 一键清理；采用「先测后删再测」统计真实释放量，被占用 / 无权限文件自动跳过并如实报告；清理完自动重新统计。回收站与传递优化默认不勾选（回收站是用户数据） |
| **管理员深度清理** | 一键以管理员权限运行同样的清理（UAC 授权），可清除系统临时目录、更新缓存里普通权限删不掉的内容，结果弹窗报告 |
| **每日自动清理** | 「清理工具」页勾选「每日计划任务同时清理垃圾」→ 自动以新参数重新注册每日任务（引擎 `-CleanJunk`）；每日扫描结束后顺带清理并把释放量写入摘要 |
| **强制删除** | 清理工具页内：路径输入框支持**拖拽**；三级策略——① `Remove-Item -Force`（处理只读 / 隐藏）→ ② `attrib + takeown + icacls` 取得所有权与完全控制后删除 → ③ 仍被占用则 `MoveFileEx` 排程**下次重启自动删除**（需管理员，失败时弹窗提供管理员重试）。磁盘根目录与系统关键目录（Windows / Program Files / ProgramData / 用户主目录）受保护拒绝删除 |
| **安全设计** | 清理与强删都在后台 runspace 执行，不阻塞 UI；安装中禁止清理（避免误删正在下载的更新缓存）；回收站清空前二次确认；所有失败均如实报告 |

## v2.4 界面与功能增强

| 功能 | 说明 |
|---|---|
| **软件清单页** | 全部已安装软件（与引擎同源：注册表 Uninstall 键），关键词实时过滤（名称 / 发布者）；右键**卸载**走 winget 静默通道（确认弹窗 + 15 分钟看门狗 + 完成后自动刷新清单）；双击查看详情 |
| **更新趋势页** | 最近 14 次扫描的堆叠柱状图（待升应用 / Win 更新 / 组件三色）+ 明细表格，读取 `history.csv`，进入页面或点「刷新数据」即时加载 |
| **系统托盘** | 最小化隐藏到托盘（设置可关）；托盘菜单：打开主界面 / 立即扫描 / 退出；窗口隐藏时扫描、安装完成弹**气泡通知** |
| **右键菜单** | 应用列表：复制应用 ID、复制 winget 升级命令、**加入「永不更新」**（写入 SkipApps 即时生效）；更新列表：复制标题 / KB；双击任意列表项查看详情 |
| **已选统计** | 应用 / 更新卡片右上角实时显示已勾选数量，Windows/驱动额外显示合计下载体积 |
| **一键重扫** | 安装完成后「重新扫描」按钮直达扫描页并自动开始 |
| **设置增强** | 开机自动启动（HKCU Run 键，随「保存设置」生效）、最小化到托盘、记住窗口位置与大小（跨屏位置自动纠正）、GUI 内直接**注册 / 删除每日计划任务**（自动安装模式走管理员授权） |
| **修复** | `--location` 安装路径含空格时参数被拆散的 winget 调用 bug（Start-Process 不自动加引号） |

## v2.3 稳定性与性能优化

| 类别 | 项 | 说明 |
|---|---|---|
| **稳定性** | Windows 更新搜索看门狗 | 搜索放入后台作业与其它检查**并行执行**；搜索阶段 12 分钟无响应自动跳过并如实报告，不再整夜挂起 |
| **稳定性** | winget 安装看门狗 | 引擎与 GUI 的并发升级作业均有**单应用 30 分钟超时**，网络挂起时不再无限等待 |
| **稳定性** | 主流程异常兜底 | 引擎主 try 补 catch：异常时写错误摘要、退出码正确返回 2 |
| **稳定性** | 失败日允许补跑 | `.lastrun` 记录「日期 + 结果」，`-OnceDaily` 只跳过当天已**成功**的运行，出错的日子开机补跑会重试 |
| **稳定性** | GUI 关窗收尾 | 安装中关窗先弹确认；退出时停止全部后台任务与管道，不再硬杀 WU 安装事务 / 泄漏 PowerShell 实例 |
| **稳定性** | 配置原子写入 | 临时文件 + 原子替换 + 命名 Mutex：崩溃不留半写文件，GUI 与菜单并发保存不互相覆盖 |
| **性能** | 扫描并行化 | Windows 更新搜索（最耗时）与软件清单 / winget 检查 / 驱动清单 / 组件检查并行；GUI 扫描拆成应用与 Windows 更新两个并行作业，先完成先上屏 |
| **性能** | 组件目录缓存 | `.catalog` 本地缓存（12 小时）+ 最多 4 路并发查询；缓存命中后组件段从约 1-2 分钟降到**秒级** |
| **性能** | 驱动枚举提速 | WMI 查询改为 WQL 服务端过滤 + 限定字段，速度提升一半以上 |
| **性能** | GUI 不再卡顿 | 下载体积 / 速度改由后台任务每秒采样推送；旧版在 UI 线程每 0.9 秒递归扫描数 GB 下载目录，是安装期间卡顿的根源 |
| **体验** | 失败如实显示 | GUI 的 Windows/驱动安装失败显示红色状态（旧版伪装成绿色 100%）；WU 搜索失败写入日志而非静默显示 0 项 |
| **体验** | 最大化布局 | 双击标题栏最大化 / 还原，窗口尺寸变化时导航与内容区自动重排 |
| **重构** | 共享模块 `UpdateScan.Shared.psm1` | 引擎与 GUI 约 300 行重复代码（winget 解析、WU 搜索、驱动直连兜底、表格切分等）合并为一份；GUI 因此获得与引擎一致的驱动直连兜底；同名应用不再互相覆盖状态；winget JSON 解析剥离 BOM，避免误走慢速文本回退 |
| **修复** | 其余 | `appPending` 排除∪跳过并集扣减（不再重复扣减）、直连兜底系统盘判断、菜单时间校验、计划任务 `-Install` 识别、非管理员删除任务可提权重试等 |

## v2.2 界面重做（零终端启动）

| 项 | 说明 |
|---|---|
| **不再有终端** | 新增 `UpdateScan.vbs` 无窗口启动器（`WScript.Shell.Run` 隐藏窗口 + `-STA -WindowStyle Hidden`）；两个 `.cmd` 改为隐藏转发；桌面快捷方式指向 `wscript.exe + vbs` 并绑定图标 |
| **现代界面** | 无边框窗体 + 自绘标题栏（可拖动 / 最小化 / 关闭）+ 深色侧边导航 + 浅色圆角卡片 + 扁平圆角按钮 + 自绘进度条 + 统计卡片 + 深色日志区；后台扫描/安装逻辑完全保留 |
| **打开即有内容** | 启动后自动开始扫描（后台 runspace，不阻塞界面），状态灯与统计卡片实时更新 |
| **首次运行** | 静默创建桌面快捷方式，已存在则不覆盖，失败不影响使用 |
| **可自检** | `powershell -NoProfile -ExecutionPolicy Bypass -STA -File .\UpdateScanGUI.ps1 -SelfTest` 构建完整界面但不显示窗口，用于验证控件与事件绑定 |

## v1.1 优化与修复记录

| 项 | 说明 |
|---|---|
| **配置互相覆盖（严重）** | 新增 `Config.ps1` 统一模块；GUI 保存不再抹掉 `Excludes` / `KeepDays`，菜单保存不再抹掉 GUI 字段；未知键原样保留 |
| **排除清单双向生效** | `Excludes`（关键词）与 `SkipApps`（应用 ID）合并；GUI、菜单、扫描引擎、组件升级一致遵守 |
| **显式 `-ExcludeKeywords` 时配置失效** | 旧代码把整个配置读取包在 `if (-not $ExcludeKeywords)` 里，传参时 `KeepDays` / `MaxParallel` 也读不到，已修正 |
| **GUI winget 表解析错表** | 旧 GUI 用"第一条横线"定位表头（winget 横幅/进度条里也有横线，会把 ID 解析成 "ID"）；改为锚定"表头行 + 紧邻横线分隔行"，并加 JSON 输出优先 |
| **GUI 并发安装可能崩溃** | `BeginInvoke($null, $out)` 的泛型重载不接受 null 输入集合，改为空 `PSDataCollection` |
| **GUI 跳过显卡驱动** | 旧 GUI 跳过所有 `CanRequestUserInput` 的更新（显卡驱动常带此标记）；改为只提示不跳过，与命令行引擎一致 |
| **GUI 下载因 VPN 挂起** | GUI 的 Windows 更新下载加 `IsForeground = $true`，绕过计费网络/VPN 的静默挂起 |
| **退出码语义** | 旧逻辑"执行了安装但仍有剩余"返回 0（与文档不符），改为按剩余数量返回 1 |
| **计划任务 / 文档** | `-Time` 未指定时读配置；删除任务失败给出权限提示；README 补全菜单 10/11、GUI、全部配置键与命令行 Bypass 说明 |

## 已知限制

- **驱动更新**只覆盖 Windows Update 目录中发布的驱动；NVIDIA / AMD 等厂商自发布的最新驱动请配合厂商工具（如 GeForce Experience、官网）
- winget 未收录的软件不会出现在升级列表（仍在 `Software.csv` 清单中）
- Windows 更新检索一般需要 1~5 分钟（联网状态），属正常耗时
- 修改 `Config.ps1` 中的默认排除关键词不会影响已有 `config.ini`；请改 `config.ini` 或走菜单 / 图形界面
