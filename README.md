<p align="center">
  <img src="assets/app-icon.png" width="160" alt="ProxyCat app icon">
</p>

# ProxyCat

[mihomo](https://github.com/MetaCubeX/mihomo) 的原生 iOS 和 macOS 客户端。SwiftUI 宿主 App 通过 `NEPacketTunnelProvider` 扩展承载网络隧道，扩展内嵌由 `gomobile` 生成的 mihomo XCFramework。架构参考 [sing-box-for-apple](https://github.com/SagerNet/sing-box-for-apple)。

应用图标使用 Xcode 26 的 Icon Composer 格式（`AppIcon.icon/`），单一 SVG 源 + `icon.json` 描述图层、阴影、半透明，在打包时自动渲染出 iOS 26 Liquid Glass 所需的全部尺寸/外观（Default / Tinted / Dark / Clear）。

> [!NOTE]
> [加入 ProxyCat TestFlight 公测 / Join the ProxyCat TestFlight beta](https://testflight.apple.com/join/rC17t4nQ)

## 功能

- **配置管理**：支持本地 YAML、订阅 URL、粘贴导入、分享和重命名。导入与保存由 mihomo 校验。iOS 可滑动配置行打开 MITM 编辑器，macOS 可从配置行操作菜单打开。
- **仪表盘**：连接状态、实时上下行、累计流量、扩展内存预算与活动连接数。
- **控制中心**。iOS 18 及以上可在「添加控制」中搜索「ProxyCat VPN」。首次在应用内连接并允许添加 VPN 配置后，即可用该控件连接或断开当前配置。
- **代理与连接监视**。支持代理组选择和延迟测试。连接页提供实时速率、累计流量、搜索、排序和关闭操作。
- **日志**：等级过滤、搜索高亮、暂停/复制；按会话保存 mihomo 与 ProxyCat 日志，标记正在写入的 LIVE 文件并支持保留策略。
- **MITM**：每个 profile 独立的域名 / 端口 / ECH 策略 / 重写规则编辑器，配合本地根 CA 安装与信任检测。
- **网页配置**：通过局域网在浏览器编辑 YAML，需要访问令牌。iOS 版需要保持 App 在前台，macOS 版在 App 运行时可用。
- **自动化与统计**：Auto Connect（SSID / 蜂窝 / 默认动作）、7 / 14 / 30 天流量统计、iCloud 备份。
- **本地化**：English（源语言）、简体中文、日本語、Русский。
- **构建**：`python3 build.py` 统一管理 mihomo xcframework、xcodegen、资源下载、模拟器/真机构建与诊断。

## 截图

截图使用简体中文界面。连接列表与详情中的地址和流量为示例数据。

| Dashboard | Profiles | Statistics | Settings |
|:---:|:---:|:---:|:---:|
| <img src="assets/dashboard.png" width="200" alt="Dashboard"> | <img src="assets/profiles.png" width="200" alt="Profiles"> | <img src="assets/statistics.png" width="200" alt="Statistics"> | <img src="assets/settings.png" width="200" alt="Settings"> |
| 状态 / 流量 / 内存预算 / 活动连接 | 配置列表与 active 标记 | 7 / 14 / 30 天上下行统计 | 隐私 / 日志 / 存储 / MITM / 高级 |

| 连接列表 | 连接详情 | 配置导入 |
|:---:|:---:|:---:|
| <img src="assets/connections.png" width="200" alt="连接列表"> | <img src="assets/connection-detail.png" width="200" alt="连接详情"> | <img src="assets/profile-import.png" width="200" alt="配置导入菜单"> |
| 搜索 / 排序 / 实时速率 | 上传与下载 / 路由 / 目标 | 导入 YAML / 从 URL 下载 / 粘贴 YAML |

| Profile Editor | MITM Config | Saved Logs | Auto Connect |
|:---:|:---:|:---:|:---:|
| <img src="assets/profile-editor.png" width="200" alt="Profile Editor"> | <img src="assets/mitm-config.png" width="200" alt="MITM Config"> | <img src="assets/saved-logs.png" width="200" alt="Saved Logs"> | <img src="assets/auto-connect.png" width="200" alt="Auto Connect"> |
| YAML 编辑与 mihomo 校验 | 域名 / 端口 / 重写规则 | 会话日志 / 实时标记 / 保留策略 | SSID / 蜂窝 / 默认动作 |

| MITM Certificate | Diagnostics |
|:---:|:---:|
| <img src="assets/mitm-certificate.png" width="200" alt="MITM Certificate"> | <img src="assets/diagnostics.png" width="200" alt="Diagnostics"> |
| 本地根证书安装与信任 | App Group / 内核版本 / 构建标识 |

## 本地化文案风格

ProxyCat 以英文为源语言，提供简体中文、日文与俄文翻译，并采用统一的产品文案风格：

- **语气**：简洁、中性、偏 iOS 系统设置风格；按钮和菜单使用短动词（如“保存”“取消”“重置”），提示语直接说明结果或前置条件。
- **术语**：`profile` 统一译为“配置”，`Dashboard` 统一译为“仪表盘”，`Statistics` 译为“统计”，`Saved Logs` 译为“已保存日志”，`Web UI` 保留英文写法。
- **日文术语**：`profile` 统一译为“プロファイル”，`Dashboard` 统一译为“ダッシュボード”，`Statistics` 译为“統計”，`Saved Logs` 译为“保存済みログ”，`Web UI` 保留英文写法。
- **俄文术语**：`profile` 统一译为「Профиль」，`Dashboard` 统一译为「Панель」，`Statistics` 译为「Статистика」，`Saved Logs` 译为「Сохранённые журналы」，`Web UI` 保留英文写法。
- **技术名词**：保留 `ProxyCat`、`mihomo`、`YAML`、`SSID`、`Wi-Fi`、`HTTP`、`URL`、`VPN`、`TUN`、`gRPC`、`App Group`、`GitHub`、`Go`、`iOS` 等原文。
- **标点**：中文句子使用全角标点（`，。？！；（）`），日文句子使用日文标点（`、。`），俄文句子使用半角标点并配合 «…» 引号；UI 名称引用使用中文 / 日文引号（`「…」`）或俄文 «…»；占位符（如 `%@`、`%lld`）和路径、命令、协议名保持原样。
- **一致性**：相同功能入口在不同页面使用同一译名；说明文字不混用“链接 / URL”“仪表板 / 仪表盘”“网页 UI / Web UI”等变体。

## 目录结构

```
proxycat/
├── libmihomo/              Go gomobile 包装层。对外暴露一个极简的 C 友好接口：
│   ├── binding.go          生命周期（Start / Reload / Stop）、路径配置、TUN fd 注入、Version
│   ├── settings.go         读取宿主写入的 runtime_settings.json（active profile + 运行时偏好的真源）
│   ├── command_server.go   扩展内的 gRPC 服务（Status + Logs 流，日志事件含 timestamp_ns）
│   ├── command_client.go   宿主侧 gRPC 客户端，回调通过 gomobile 抛回 Swift
│   ├── log_pump.go         单点 helper：订阅 mihomo log.Subscribe() 并把事件灌进给定 handler
│   ├── log_persist.go      把每次会话的日志写到 App Group 的滚动文件中（log_pump 的消费者）
│   ├── traffic.go          上下行 / 总流量 / 连接数快照
│   ├── oom.go              移植自 sing-box 的 OOM 守护，应对 NE jetsam
│   ├── proto/command/      gRPC 协议定义（Status / Log）
│   └── tools.go            固定 golang.org/x/mobile/bind 依赖（gobind 需要）
├── build.py                 Python 构建入口（替代原 Makefile + shell 脚本）
├── tools/proxycat_build/    构建实现：mihomo / xcodegen / assets / xcodebuild / doctor
├── tools/tests/             构建工具单元测试
├── BundledAssets/          编译期资源（geo DB / external UI / default-profile.yaml / web-editor）
├── Library/                共享 Swift framework：
│   ├── Models/             纯值类型（Profile / Connections / MitmProfileConfig /
│   │                       ICloudBackup / DailyUsage / AutoConnect / HostSettings /
│   │                       LogEntry / SavedLogFile / TrafficSnapshot）
│   ├── Stores/             可观察状态容器（ProfileStore / ProxiesStore /
│   │                       ConnectionsStore / RuntimeSettings / HostSettingsStore /
│   │                       DailyUsageStore / ICloudBackupStore / CommandClient）
│   ├── Services/           跨进程 / 系统能力（MihomoController / ControllerTransport /
│   │                       LibmihomoBridge / ExtensionProfile / ExtensionEnvironment /
│   │                       Coordinators（VPN 生命周期 / 设置 / Auto Connect / 流量）/
│   │                       RemoteProfileFetcher /
│   │                       ProxyCatLogger / ProxyCatLogPersistence /
│   │                       PersistentLogFile / BundledAssets / MemoryMonitor）
│   └── Support/            基础设施（AppConfiguration / FilePath / StorageMaintenance /
│                           JSONFileStore / ByteFormatter / ExponentialBackoff /
│                           Observed / AsyncOneShot / YAMLLine）
├── ApplicationLibrary/     SwiftUI 视图：
│   ├── App/                MainView（Tab 容器 + 环境注入）
│   ├── Dashboard/          Dashboard 及其卡片组件
│   ├── Profiles/           列表 / 编辑器 / 下载 / MITM 配置 / 分享
│   ├── Proxies/            代理组与节点
│   ├── Connections/        连接列表 / 详情
│   ├── Logs/               实时日志 / Saved Logs / 对应 ViewModel
│   ├── Statistics/         用量图表 / 数据整形
│   ├── Settings/           设置各子页
│   └── Components/         设计系统 / 共享弹窗 / YAML 编辑器 / 表单工具栏
├── Pcat/                   iOS App target（入口、Info.plist、entitlements）
├── PcatExtension/          Network Extension target（PacketTunnelProvider、
│                           NetworkPathMonitor、TunnelFileDescriptor）
├── AppIcon.icon/           Xcode 26 Icon Composer 资源（单一 SVG + icon.json 图层描述）
├── docs/                   ProxyCat 专属文档（MITM 证书与 YAML 配置等）
├── Tests/LibraryTests/     Swift Testing 套件 — ExponentialBackoff / RetryLoop / JSONFileStore /
│                           AutoConnect / DailyUsage / MemoryStats / TrafficSnapshot /
│                           ByteFormatter / LogEntry / Profile codable / MihomoController /
│                           WebConfig，运行: `xcodebuild test -scheme Library`
├── Tests/PcatUITests/      XCUITest — Web Editor 令牌隐藏与端口自动保存，
│                           运行: `xcodebuild test -scheme Pcat -destination '<simulator>'`
├── project.yml             XcodeGen 描述文件 — 用于（重新）生成 ProxyCat.xcodeproj
└── sample-profile.yaml     最小可用的 mihomo 配置示例
```

## 环境要求

- Python 3.10+（运行 `python3 build.py`，仅使用标准库；`app-icon` 子命令需要 Pillow）
- Xcode 26 / xcodegen
- Go + gomobile（构建 `Libmihomo.xcframework`）

```bash
brew install xcodegen
go install golang.org/x/mobile/cmd/gomobile@latest
go install golang.org/x/mobile/cmd/gobind@latest
gomobile init
```

运行 `python3 build.py doctor` 可以检查上述工具、mihomo submodule 与生成产物的状态。

mihomo 源码以 git submodule 形式 vendored 在 `proxycat/mihomo/`，跟踪上游 `Meta` 分支。`libmihomo/go.mod` 中的 `replace` 指向该子模块。

```bash
git clone --recurse-submodules <proxycat repo>
# 或者已经 clone 过：
python3 build.py mihomo-init    # 等价于 git submodule update --init --recursive mihomo
```

升级到最新 Meta tip 并重建 xcframework：

```bash
python3 build.py mihomo-upgrade  # checkout origin/Meta + 重建 xcframework
git add mihomo && git commit -m "Bump mihomo to <sha>"
```

或者钉到指定的 tag / commit / 分支（不跟踪 Meta tip）：

```bash
python3 build.py mihomo-checkout v1.19.5         # 锁定到一个稳定 tag
python3 build.py mihomo-checkout 35d5d4e44d7a    # 锁定到具体 commit
python3 build.py mihomo-checkout Meta            # 等效于 mihomo-upgrade（取 origin/Meta 当前 tip）
git add mihomo && git commit -m "Pin mihomo to <sha> (<ref>)"
```

`mihomo-upgrade` / `mihomo-checkout` 会先 `git fetch --tags origin`，再以 detached HEAD 方式 checkout 给定的 ref，最后调用 Python 构建器重建 xcframework。

`libmihomo/tools.go` 显式 import 了 `golang.org/x/mobile/bind`。没有这个文件 `gomobile bind` 会报错 `unable to import bind: no Go package in golang.org/x/mobile/bind`，因为 `go mod tidy` 会把没有源码引用的依赖剪掉，而 `gobind` 只在临时目录里 import 它。

## 首次构建

```bash
cd proxycat
export XCODE_DEVELOPMENT_TEAM=ABCDE12345  # your Apple Team ID
python3 build.py assets  # 下载 GeoIP / GeoSite / mmdb 与 metacubexd（仓库只跟踪 .gitkeep）
python3 build.py all     # 构建 xcframework + 生成 xcodeproj
open ProxyCat.xcodeproj
```

`python3 build.py project` / `python3 build.py all` 会从 `XCODE_DEVELOPMENT_TEAM` 自动填入 `DEVELOPMENT_TEAM`。未设置时生成的项目不会写入开发者团队；真机构建或 Archive 前需要设置该环境变量，或临时在 Xcode 中选择 Team。`python3 build.py sim` 会先重新生成项目并关闭签名；`python3 build.py build` 会先检查 `XCODE_DEVELOPMENT_TEAM`，再重新生成项目和执行真机构建。

常用命令：

| 命令 | 说明 |
|------|------|
| `python3 build.py libmihomo` | 仅重建 `Frameworks/Libmihomo.xcframework`；`--target sim` 只构建模拟器 slice |
| `python3 build.py libmihomo-obf` | 通过 garble 构建混淆版 xcframework |
| `python3 build.py project` | 运行 `xcodegen` 并自动注入版本号与 `XCODE_DEVELOPMENT_TEAM`（见下） |
| `python3 build.py version` | 打印下一次 `project` 会写入的版本/编号 |
| `python3 build.py all` | `mihomo-init` + `libmihomo` + `project`，首次 clone 后跑一次 |
| `python3 build.py all-obf` | `mihomo-init` + obfuscated `libmihomo` + `project`，用于提交前构建 |
| `python3 build.py mihomo-init` | 初始化或刷新 `mihomo/` submodule |
| `python3 build.py mihomo-upgrade` | 拉取最新 Meta tip 并重建 xcframework |
| `python3 build.py mihomo-checkout <ref>` | 钉到指定 tag / commit / 分支并重建 xcframework |
| `python3 build.py assets [geo\|ui]` | 下载 geo 资源与 metacubexd 到 `BundledAssets/` |
| `python3 build.py clean-assets` | 清空 `BundledAssets/{geo,ui}`（保留 `.gitkeep`） |
| `python3 build.py sim` | 不签名地为 iOS 模拟器构建 |
| `python3 build.py build --team <id>` | 真机构建（需要签名） |
| `python3 build.py clean` | 清理生成产物 |
| `python3 build.py doctor` | 检查工具链、submodule 与生成产物 |
| `python3 build.py app-icon` | 重新渲染 1024×1024 应用图标（需要 Pillow） |

> `app-icon` 需要 Pillow；推荐 `uv run --with pillow build.py app-icon`，或在 Python 环境中安装 Pillow。

构建工具自身的单元测试：

```bash
python3 -m unittest discover -s tools/tests -t . -v
```

## macOS 构建与运行

`PcatMac` 是原生 macOS 目标，最低版本为 macOS 14，默认生成包含 Apple Silicon 和 Intel 的通用二进制。桌面版提供侧边栏、菜单栏 VPN 控制和独立设置窗口。

在仓库根目录构建并打开界面预览。预览版使用独立的 Bundle ID 和本地数据目录，VPN 按钮需要签名构建才能启用。

```bash
python3 build.py macos --adhoc --run
```

VPN 开发版使用 `PcatMac` 和 `PcatExtensionMac` 两个目标。为宿主 `io.proxycat.Pcat` 与扩展 `io.proxycat.Pcat.PcatExtension` 配置 macOS 开发描述文件，并使用同一开发团队签名。Xcode 中可选择 `PcatMac` scheme 和 `My Mac` 进行设置。宿主和扩展需要 Network Extension 与同一个 App Group，宿主还需要 iCloud 能力供备份使用。

```bash
python3 build.py macos --team ABCDE12345 --run
```

预览和开发版分别输出到 `build/macos/Build/Products/Debug/ProxyCat.app` 和 `build/macos-signed/Build/Products/Debug/ProxyCat.app`。`python3 build.py libmihomo` 默认生成 iOS 设备、iOS 模拟器和 macOS 切片，`macos` 命令会在切片缺失时重建。

当前 macOS Packet Tunnel 采用 App Extension 打包方式，适用于开发签名与 Mac App Store 分发。通过站外 `.dmg` 发布需要改用 System Extension 和 Developer ID 签名。参见 [Apple TN3134](https://developer.apple.com/documentation/technotes/tn3134-network-extension-provider-deployment)。

## 版本与显示信息

应用元数据集中在 `project.yml` 中，由 `xcodegen` 写入 `ProxyCat.xcodeproj`，再由 Xcode 在编译时合并到 `Info.plist`：

| 项目                  | 来源                                                       | Xcode Target → General 字段 |
|-----------------------|------------------------------------------------------------|------------------------------|
| Marketing version     | `VERSION` 文件（手动 bump）                                | Version                      |
| Build number          | `git rev-list --count HEAD`（自动单调递增）                | Build                        |
| Display Name          | `INFOPLIST_KEY_CFBundleDisplayName`（`project.yml`）       | Display Name                 |
| App Category          | `INFOPLIST_KEY_LSApplicationCategoryType`                  | Category                     |

调用链：`python3 build.py project` → `tools/proxycat_build/project.py` 读取 `VERSION` 与 git，导出 `PROXYCAT_MARKETING_VERSION` / `PROXYCAT_BUILD_NUMBER`，并透传 `XCODE_DEVELOPMENT_TEAM`，由 `project.yml` 的 `${...}` 占位符插入。

要发布新版只需 `echo 1.0.0 > VERSION && python3 build.py project`；build number 会随 commit 自动递增，无需手动维护。需要临时覆盖时（例如手工 archive 至 TestFlight）可：

```bash
XCODE_DEVELOPMENT_TEAM=ABCDE12345 PROXYCAT_BUILD_NUMBER=4242 python3 build.py project
```

`Pcat/Info.plist` 与 `PcatExtension/Info.plist` 现在只保留 `INFOPLIST_KEY_*` 不能表达的条目（YAML profile 的 UTI、Network Extension 的 `NSExtension` 字典）。其他都从 `project.yml` 的 build settings 流入，避免一处版本三处改。

## 内存预算与 OOM 守护

iOS 对 `NEPacketTunnelProvider` 单独计算进程内存。扩展用 `phys_footprint + os_proc_available_memory()` 估算系统预算。内存守护程序使用估值和 40 MiB 中较小的值，取不到估值时使用 40 MiB。预算为 40 MiB 时，30 MiB 开始预警，35 MiB 开始强制回收。Dashboard 经 gRPC 显示扩展的实际占用和守护程序预算。

扩展通过 `libmihomo/oom.go` 管理内存。

1. **启动。** 在解析配置前，根据进程占用和 Go 运行时已管理的内存估算原生开销，设置 Go GC 的软上限。仍被解析器或活动连接引用的对象会继续占用内存。
2. **收包。** Go 与 Network Extension 共用 1500 字节的 MTU。gVisor 逐包读取，在同一收包线程交付数据。高流量下，这种模式会增加读取系统调用次数。
3. **压力响应。** Go 定时检查进程占用，Swift 收到内存压力事件时也会唤醒同一守护程序。达到临界阈值后，先强制回收并重新测量；仍处于临界区时才关闭活动连接。

导入的配置若指定 `geodata-loader: standard`，iOS 会使用 `memconservative` 按分类读取 GeoIP 和 GeoSite。隧道在编译 DNS 规则前就选定运行时使用的 `redir-host` 模式，跳过仅供 fake-IP 使用的地址池和域名过滤器。编辑器保存配置时仍会校验 YAML 中的 fake-IP 规则。

低内存构建会逐条解码域名来构建默认的 GeoSite 匹配器。隧道的两个 UDP DNS 入口合计最多同时转发 64 个查询。上游响应缓慢且名额已满时，会释放新到达的数据报；客户端可以重试，隧道线程可以继续收包。

修改 `libmihomo/` 或 `mihomo/` 后，先运行 `python3 build.py libmihomo` 更新真机和模拟器的 XCFramework，再构建和安装 App。可在 Settings → Diagnostics 核对内核构建时间。

mihomo 自身的运行时日志缓冲被刻意保持在很小的规模——真正的日志保留发生在宿主 App 中。

## 宿主 App ↔ 扩展 IPC

完全对应 sing-box `experimental/libbox.CommandServer` 的方案，所有通信集中在一条 gRPC 通道上：扩展端启动 gRPC server，监听 App Group 容器内的一个 Unix domain socket（路径来自 `Library/Support/FilePath.swift`），宿主 App 通过 `Library/Stores/CommandClient.swift` 拨入。

**Streaming（扩展 → 宿主）** — 高频遥测：

- `SubscribeStatus(StatusRequest) returns (stream StatusMessage)`：每秒推送 `up / down / upTotal / downTotal / connections / memoryResident / memoryBudget`；
- `SubscribeLogs(LogRequest) returns (stream LogMessage)`：转发 `log.Subscribe()` 的事件流，每条都带 `timestamp_ns`（扩展端从 observable 取出事件的瞬间打的戳，宿主直接落到 `LogEntry.timestamp`，即便经过 backpressure 排队也对得上同会话的 `mihomo-*.log` 行）。日志流没有服务端等级过滤：mihomo observable 永远广播全部事件，由宿主 LogView 的 `selectedLevel` 在本地裁剪。该流只在 Logs 标签可见且 App 处于前台时开启——后台或离开页签都会断开，避免被挂起的宿主反过来 backpressure 死 mihomo 的 logger。
- 状态流与日志流分别由独立的 `LibmihomoCommandClient` 实例承载，宿主端日志流随 Logs 视图生命周期开关。

**Unary（宿主 → 扩展）** — 低频控制信号：

| RPC | 作用 |
|---|---|
| `Reload(ReloadRequest) returns (ReloadResponse)` | 重读 `runtime_settings.json` + 当前 active profile YAML 并触发完整 `hub.ApplyConfig`（用于切换 profile / 编辑当前 YAML / 切换 `disableExternalController` 等需要重建监听 / 代理 / 规则 / DNS 的变更）。失败时 Go 端的错误信息通过 gRPC `status.Error` 直接返回，宿主能在 UI 上原样显示 |
| `ControllerRequest(ControllerRequestRequest) returns (ControllerRequestResponse)` | 原生 Proxies / Connections UI 的统一 controller 通道。宿主只把 method/path/body 发到 gRPC；扩展端用 Go 标准 `net/http` 通过 mihomo 的私有 Unix socket 调用 `/proxies`、`/group/.../delay`、`/connections` 等 REST handler |

> 没有 `SetLogLevel` RPC：日志等级是宿主端的显示过滤器，扩展永远推全量日志。这同时简化了 IPC 表面，又规避了"扩展挂起 → 日志流堵塞 → mihomo observable 全 buffer 写满 → 日志调用反过来阻塞 mihomo goroutine"这条链路（旧版的故障路径之一）。

宿主 App 一侧不引入 grpc-swift；gRPC client 也住在 Go 里（`libmihomo/command_client.go`），Swift 只实现一个 `LibmihomoCommandClientDelegateProtocol` 委托接收流帧，并在 `CommandClient` 上暴露 `reload()` / `sendControllerRequest(...)` 包装 Go 的 unary 调用。Swift 端的依赖足迹为零。

`Library/Stores/CommandClient.swift` 是 `@Observable`（iOS 17 Observation 框架），封装重连退避（200ms → 5s 上限），SwiftUI 视图直接通过 `@Environment(CommandClient.self)` 订阅。`Reload` 默认 30 秒超时；扩展卡住时不会让 UI 永远悬挂，错误以 gRPC `status` 返回，由 `SettingsChangeCoordinator.onError` 转给宿主 UI。gRPC 流任一边出错时也会主动取消共享 context，避免另一条流在重连周期内继续向宿主推送过期帧。

宿主端的运行时偏好集中在 `Library/Stores/RuntimeSettings.swift`，写入 `runtime_settings.json` 后由 `Library/Services/Coordinators/SettingsChangeCoordinator.swift` 调用对应的 gRPC RPC 通知扩展。扩展自身没有 `handleAppMessage` 业务逻辑——`runtime_settings.json` 是源文件，gRPC 调用只是 "请重新读盘" 的提示。

`runtime_settings.json` 同时承担当前 active profile 的指针——schema 是 `{ activeProfileID, disableExternalController, logLevel }`，`Library/Stores/ProfileStore.swift` 的 `ProfileStore.setActive` 直接改写 `RuntimeSettings.shared.activeProfileID`，由后者负责持久化；Go 端的 `loadActiveYAML` 从同一个 JSON 里读取 UUID 解析对应的 YAML 文件。`logLevel` 字段是宿主端独占的显示过滤器（Logs 标签页本地用），写进同一份 JSON 只是为了让 iCloud 同步带走它；Go 端 `loadSettings` 不解码这个字段。

mihomo 自身的 REST 控制器（`external-controller`）同时绑定两条监听：

- **HTTP 回环**（`127.0.0.1:9090`，搭配 `metacubexd` 作为 `external-ui`）：面向 Dashboard 上的 "Open Web UI" 内嵌浏览器。用户可以在 Settings → "Disable Web Controller" 关闭它（写入 `runtime_settings.json` 的 `disableExternalController`，下一次 reload 生效）。
- **App Group 内的 Unix 域 socket**（`controller.sock`，路径来自 `Library/Support/FilePath.swift`）：扩展端的 `ControllerRequest` RPC 走这一条，用 Go 标准 `net/http` 调用 `/proxies`、`/group/.../delay`、`/connections` 等。Unix 监听始终开启（与 "Disable Web Controller" 无关），原生的 Proxies / Connections 标签页不再受该开关影响——开关只控制内嵌的 metacubexd 浏览页。

`Library/Services/ControllerTransport.swift` 定义了原生 UI 的轻量请求与响应接口，生产实现是 `CommandClient`。`ProxiesStore` 和 `ConnectionsStore` 通过 `MihomoController` 发送请求并解码 `/proxies`、`/connections`、`/group/.../delay` 等接口的响应。

## 连接监视器

VPN 接通后，轻点仪表盘上的活动连接数即可进入「连接」页。顶部显示活动连接数和累计上传、下载量。列表显示每条连接的目标地址、协议、路由、实时速率和累计流量。

- 搜索支持主机名、IP、端口、协议、规则和代理链。右上角可以按最新连接、累计流量或实时速率排序。
- 点开连接可查看实时流量、源地址、目标地址和命中的规则。连接结束后，详情保留最后一次采样的数据。
- 左滑列表项或从详情关闭单条连接。右上角的「全部关闭」需确认，对所有活动连接生效。

`ConnectionsStore` 在连接页可见、App 处于前台且 VPN 已连接时，通过私有 Unix socket 轮询 `/connections`。临时刷新失败时保留最近一次快照并自动重试。关闭请求失败时会单独提示。

## 日志视图

整体设计：扩展端永远写完整日志到文件（Go 写 `mihomo-*.log`、Swift 写 `proxycat-*.log`），宿主只在用户真的看 Logs 的时候才打开 gRPC 实时流，看完就关。该“可见才订阅”策略是双向的：扩展从未把日志流推给被挂起的宿主（旧版的典型 backpressure 源），宿主也不会在不可见的视图里白浪费 RAM 维护 1500 条 ring buffer。

写盘路径（始终开启，与 UI 无关）：

- `libmihomo/log_persist.go` 在 `startTunnel` 期间订阅 `log.Subscribe()`，把每条事件以 `时间戳 [LEVEL] payload` 行格式写进新开的 `mihomo-YYYYMMDD-HHMMSS±HHMM.log`。会话结束写一条 “session ended” 标记并 `Sync()`。等级标签 `strings.ToUpper`，与 Swift 端的写法一致（`[INFO]/[DEBUG]/…`）。
- `Library/Services/ProxyCatLogPersistence.swift` 同样在 `PacketTunnelProvider.startTunnel` 里开 `proxycat-YYYYMMDD-HHMMSS.log`，承接 Swift 侧 `ProxyCatLogger` 的输出（`os.Logger` 也会照样收到）；行格式为 `时间戳 [LEVEL] [CATEGORY] message`。
- 这两份会话日志放在同一个 `Logs/` 目录里，用 hidden marker 文件（`.active-log-path` / `.active-proxycat-log-path`）标出当前正在写入的路径，宿主据此避免删除/裁剪 LIVE 文件。marker 里保存的是扩展进程视角的绝对路径；App 更新或重装后容器 UUID 可能变化，宿主会再按文件名在当前 `Logs/` 目录里解析一次，避免 LIVE 标记和保留保护失效。

实时流路径（`ApplicationLibrary/Logs/LogView.swift`）：

- 打开 Logs 后，宿主单独订阅日志。Go 回调最多保留最新 1,500 条待显示记录，主线程按到达顺序成批取走。显示列表超过 1,875 条时，保留最新 1,500 条。
- `onDisappear` → `disableLogBuffering()`：关订阅、清缓冲、把 paused 状态归位；下次进入 Logs 是一次全新的订阅。`MainView.scenePhase` 切到非 active 时也会通过 `setAppActive(false)` 关闭日志流（其他状态流不受影响）。
- 等级筛选（`Debug / Info / Warning / Error / Silent`）纯在本地：`recompute` 走 `entry.level.rawValue >= cutoff` 一遍。选择项写回 `RuntimeSettings.logLevel` 持久化（同时被 iCloud 同步带走），但不再触发任何 IPC——扩展永远推全量。
- 搜索框：`.searchable` + 内置去抖；命中部分在 `LogRow` 内联高亮。
- 复制全部：把当前 `stream.visible`（已经按等级 + 搜索过滤）一次写入 `UIPasteboard.general`，alert 报告行数。
- Pause/Resume 冻结一份 `pausedSnapshot`，避免自动滚动；Clear 清空 `client.logs` + 当前 visible。

`SavedLogsView` 按 **会话开始时间** 列出历史 `mihomo-*.log` 和 `proxycat-*.log` 文件——`SavedLogFileInfo.parse` 从文件名 `(mihomo|proxycat)-YYYYMMDD-HHMMSS[-N].log` 里抽出 `startedAt`，行标题用它而不是文件 mtime；写入中的 LIVE 文件 mtime 每行一变，拿来当标题会让用户感觉条目在“跳动”。每行旁边一个浅色的 `mihomo` / `ProxyCat` kind 徽标点出归属；点按后进入内置的 UTF-8 文本查看器（`Library/Models/SavedLogFile.swift`）：在后台线程内存映射文件、剥离 BOM、对非法字节用 `U+FFFD` 替换，再按行号惰性渲染，避免把 MB 级日志一次性塞进 SwiftUI 文本视图。当前会话用红色 `LIVE` 徽标标注（简体中文界面显示「实时」）；行菜单提供 Share File；列表支持下拉刷新和滑动删除。Settings → Logs → Retention 提供 `Forever / 10 / 50 / 100` 四档保留策略（默认 Forever，存于 `host_settings.json`），在设置变更、应用进入前台、以及打开 Saved Logs 列表三处由 `StorageMaintenance.pruneSavedLogs` 按 `startedAt` 排序清理；当前正在写入的会话文件始终保留。

## 每日流量统计

Settings → Statistics 展示最近 7 / 14 / 30 天的上下行用量（Swift Charts 堆叠柱状图 + 列表），数据由 `Library/Stores/DailyUsageStore.swift` 在宿主 App 内聚合：

- 宿主收到扩展状态帧时，按本地接收日期累计两次有效读数之间的字节差。跨午夜恢复采样时，这段增量归入新样本所在的日期。断开时仪表盘显示的零值不会清除统计基线。
- 首次采样建立基线。状态订阅会携带扩展进程标识，宿主恢复采样时若发现扩展已重启，会把新进程的累计字节计入当天。连接旧版扩展时，仍可通过计数回落识别重启。
- 持久化到 App Group 容器的 `daily_usage.json`，写入由 5 秒 Task-based 节流 + `scenePhase` 退出活跃时强制 flush 兜底，避免每秒一写徒增 NAND 写放大。
- 仅保留最近 30 天；UI 列表用本地日历的 `YYYY-MM-DD` key（POSIX locale 防漂移）。"Reset statistics" 会清空 JSON 与基线。
- mihomo 自身的 REST API 不导出 per-day 数据，因此这一份统计完全是宿主 App 计算 + 持有的——扩展进程对它无感知。

## iCloud 备份

Settings → iCloud Backup 把 profiles（含每份 YAML 原文）、active profile 指针、`runtime_settings.json` 和 `host_settings.json` 序列化为一份 schema-versioned 快照写到 iCloud Drive：容器 `iCloud.io.proxycat.Pcat`，路径 `Documents/ProxyCat/profile-settings-backup.json`。**日志、缓存、每日用量、MITM 私钥不会进入备份**——MITM CA 私钥按设计仅留在本机 App Group。Web 编辑器的启用状态与端口同样是设备本地安全设置，不会写入云端备份，也不会被 Restore 覆盖。

- 实现在 `Library/Stores/ICloudBackupStore.swift` 的 `ICloudBackupStore`（`@MainActor @Observable` 单例）。本地侧状态写到 App Group 的 `icloud_sync_state.json`：保存 `deviceID`（首次启动随机生成，用于在快照里区分来源设备）、`lastSyncedAt`、`lastSyncedChecksum`、`lastCloudSnapshotID`。这个文件本身不上传 iCloud。
- `syncNow()` 通过 `reconcile()` 比较 `(localChecksum, cloudChecksum, lastSyncedChecksum)`：完全一致或本地与云端一致时是 no-op；只云端变了（`local == lastSynced`）→ 拉取 cloud；只本地变了（`cloud == lastSynced`）→ 推送 local；两端相对上次都变了 → 进入 `conflict` 状态，由用户在 UI 上手动选择 `Back Up Now` 或 `Restore from iCloud`，不做静默覆盖。
- 读写使用 `NSFileCoordinator`。读取会等待文件提供者准备好云端内容，写入使用 `Data.write(options: .atomic)` 原子替换快照。Checksum 用 SHA-256 over `JSONEncoder(.sortedKeys)`，读 / 写 / 编解码都跑在 detached task 上，主 actor 只更新 `phase / lastBackup / lastError / isSyncing` 等可观察状态。
- 触发点：App 启动以及 `scenePhase == .active` 时 `ICloudBackupStore.startAutoSync`；本机的 `ProfileStore.catalogDidChange / activeContentDidChange` 与 `AppConfiguration.runtimeSettingsDidChange / runtimeLogLevelDidChange / hostSettingsDidChange` 几条 `NotificationCenter` 通知则走 2 秒去抖再调 `syncNow`，避免连续编辑时打爆 iCloud。
- 读取快照时检查版本、配置 ID 和文件名。恢复时逐份校验 YAML，整批通过后才替换本地目录。当前支持快照版本 1。
- 需要在 entitlements 里启用 `com.apple.developer.icloud-container-identifiers`、`com.apple.developer.icloud-services = CloudDocuments`、`com.apple.developer.ubiquity-container-identifiers`（见 `Pcat/Pcat.entitlements`）。开发者需要在 Apple Developer 后台为自己的 team 创建对应的 iCloud Container ID。

## 配置文件

ProxyCat 直接消费 mihomo 标准 YAML。Profiles 标签页支持：

- 通过文档选择器或系统 Share / Open With 导入 `.yaml` / `.yml`；
- 首次安装且尚未生成 `Profiles/index.json` 时，自动创建一个名为“默认”的 profile（内容来自 `BundledAssets/default-profile.yaml`）；用户主动删除所有 profile 后不会自动重建；
- 在内置编辑器中粘贴 / 编辑 YAML，保存时先用 mihomo 校验；新建编辑器会预填同一份默认模板；
- 从订阅 URL 下载远程 profile，并支持下拉刷新逐条重新拉取；
- 右滑配置行打开 MITM 编辑器，可批量编辑域名与端口、设置 ECH 策略并拖动调整规则顺序；
- 分享 profile，或滑动删除。

所有写入路径（导入、编辑器保存、远程下载与刷新）在 `ProfileStore` 中统一调用 `LibmihomoValidate` 校验，畸形 YAML 不会落盘，也不会把原本可用的远程订阅覆盖成解析不出的内容。

YAML 中需保留 `tun.enable: true`。但**不要**自己写 `tun.file-descriptor`：fd 由 Network Extension 在运行时通过 `SetTunFd` 注入。同时 `binding.go` 的 `prepareConfig`（在每次 Start / Reload 时执行）会强制覆盖以下 TUN 字段以适配 iOS NE 沙箱：

| 字段                                    | 强制值                  | 原因                                                         |
|-----------------------------------------|------------------------|--------------------------------------------------------------|
| `tun.stack`                             | `gvisor`               | NE 沙箱禁止 `system` 栈所需的内核 socket 调用                |
| `tun.auto-route` / `auto-detect-interface` | `false`            | iOS 由 `NEPacketTunnelNetworkSettings` 接管路由，自检会回环  |
| `tun.inet4-address` / `inet6-address`   | `198.18.0.1/16` / `fd00:7f::1/64` | 必须与 `PacketTunnelProvider` 配置的虚拟地址一致 |
| `general.interface` / `routing-mark`    | 空 / 0                 | iOS NE 已豁免扩展自身 socket，不要重复绑定                   |

`sample-profile.yaml` 是最小可运行的范本。应用内置的 `BundledAssets/default-profile.yaml` 是同一个可校验模板，用于新建 profile 时的初始内容；两者都不包含真实代理服务器，需要用户自行补充。

### MITM HTTPS 重写

在 **配置（Profiles）** 列表中右滑目标配置，点 **MITM**。页面顶部显示该配置的启用开关和本机根证书的信任状态。

- **流量范围**。域名支持每行一条，端口可用逗号、空格或换行分隔。MITM 默认关闭。启用后，只处理 `mitm.ports` 中的 TCP 目标端口。填写 `mitm.domain` 后还会按 TLS SNI 或 HTTP Host 筛选，留空则匹配这些端口上的所有域名。
- **规则顺序**。点「调整顺序」并拖动规则即可调整优先级。请求和响应各自使用本阶段第一条命中的规则。编辑 URL 或替换匹配正则时，页面会在对应字段旁显示 mihomo 的校验结果。
- **保存**。编辑器只写回改动过的 MITM 字段，并在写入前用 mihomo 校验完整配置。如果同一字段已被其他编辑器修改，重新打开配置即可查看最新值。遇到表单无法保留的规则语法，页面会标出原因和行号，可在 YAML 编辑器中修改。

下面的配置分别演示拒绝请求、重定向和改写响应正文。

```yaml
mitm:
  enable: true
  domain:
    - +.example.com
    - domain.com
  ports: [80, 443]
  encrypted-sni-policy: skip
  rules:
    - url: '^https?://ads\.example\.com/.*'
      action: reject
    - url: '^https?://api\.example\.com/v1/(.*)'
      action: '302'
      new: 'https://api.example.com/v2/$1'
    - url: '^https?://example\.com/score'
      action: response-body
      old: '"score":\d+'
      new: '"score":999'
```

HTTPS 重写前需要先在 Settings → MITM Certificate 中创建并安装本地根证书。iOS 打开证书后，还需要到 Settings → General → VPN & Device Management 安装描述文件，再到 Settings → General → About → Certificate Trust Settings 启用完整信任。证书和私钥保存在 App Group 的 `Working/mitm_ca.crt` 与 `Working/mitm_ca.key`，不要把私钥导出或提交到仓库。

`domain` 的匹配语法与 mihomo 的 `sniffer.force-domain`、`dns.fake-ip-filter` 等域名配置一致：`example.com` 只匹配自身，`+.example.com` 匹配自身和所有子域名，也支持 `*.example.com`、`.example.com`、`geosite:` 和 `rule-set:`。`encrypted-sni-policy` 控制检测到 ECH / Encrypted ClientHello 时的行为，可选 `skip`（默认，跳过 MITM）、`mitm`（仍然 MITM）和 `reject`（关闭连接）。

支持的 `action` 包括 `reject`、`reject-200`、`reject-img`、`reject-dict`、`reject-array`、`302`、`307`、`request-header`、`request-body`、`response-header`、`response-body`。Header / body 重写使用 `old` 正则匹配和 `new` 替换，支持 `$1`、`$2` 等捕获组引用。重写文本请求体需要明确的 `Content-Length`，响应体也支持分块传输或未知长度。正文传输大小和解压后大小的上限均为 1 MiB，超出后原样转发。`sample-profile.yaml` 提供了默认注释掉的 MITM 配置示例。详见 [docs/mitm.md](docs/mitm.md)。

## 网页配置编辑器

ProxyCat 内置一个可选的局域网 Web 编辑器，方便在电脑上粘贴、修改和校验 profile YAML，而不必在手机上操作长文本。它与 Dashboard 的 **Open Web UI**（metacubexd 运行时控制器面板）是两套不同的东西：Web Editor 只编辑本机 `Profiles/` 里的 YAML。

<p align="center">
  <img src="assets/web-editor.png" alt="ProxyCat Web Editor" width="720">
</p>

1. 打开 Settings → Web Editor，启用开关。
2. 默认端口 `8787`，可改为 `1024...65535` 之间的任意端口；修改后会自动生效并重启服务。
3. 将手机和电脑连接到同一网络，在电脑浏览器中打开页面显示的地址；点 **Copy Link** 可复制带令牌的一键登录链接，或点 **Copy Token** 后在网页中输入令牌。页面上只显示不带令牌的地址，完整令牌不会直接展示在屏幕上。
4. 浏览器中可以切换 profile、激活、新建、删除，并编辑 YAML 后保存。

实现要点：

- 服务由宿主 App 的 `WebConfigServer` 提供，使用 Network.framework 监听 TCP；仅在 App 前台且开关开启时运行。运行期间会临时关闭系统自动锁屏，避免浏览器会话因休眠中断。
- 所有 `/api/*` 请求都需要 `Authorization: Bearer <token>`；令牌在每次 App 进程启动时随机生成，不写入磁盘，也不进入 iCloud 备份。
- 保存 / 新建都会先经过 mihomo 解析校验，再写入 `Profiles/`；成功后沿用正常的 `ProfileStore` 通知，让运行中的隧道 hot-reload。
- 页面资源位于 `BundledAssets/web-editor/`（`index.html` / `app.css` / `app.js`），由 Library.framework 直接读取。
- 服务启用时会通过 Bonjour（`_proxycat._tcp`）注册触发 iOS 局域网权限请求；首次使用请在弹窗中允许，或到 iOS 设置 → 隐私与安全性 → 本地网络 中开启 ProxyCat。
- 这是明文 HTTP 的局域网工具：只在可信 Wi-Fi 上开启，并妥善保管页面中的令牌。

## 代理组延迟测试

Proxies 标签页里组头部的秒表按钮调用 mihomo 的 `/group/{name}/delay` 端点。对 URLTest / Fallback 组而言，该端点**会先清空当前的手动选择再跑组内健康检查**（见 `mihomo/hub/route/groups.go` 中的 `ForceSet("")`），属于 mihomo 自身的行为：如果你在 URLTest / Fallback 组里钉了某个节点，再点这颗秒表会把钉子抹掉，组重新回到自动择优。Selector 组不受影响。要只刷新当前选择的延迟而不动钉子,请下拉页面或直接点中那个节点重新选定。

## 构建标识与诊断

`tools/proxycat_build/mihomo.py` 通过 `go build -ldflags -X` 注入构建期信息：

- `mihomo` 版本字符串（沿用 mihomo 自身 `Makefile` 的约定：tag 命中即 `v1.19.24`，Alpha/Beta 通道分别为 `alpha-<short>` / `beta-<short>`，否则回退 `git describe --tags --always`；不读取 `constant/version.go` 里上游从未维护的 `1.10.0` 占位符）
- mihomo 上游 commit 短哈希（来自 `git -C mihomo rev-parse`）
- xcframework 打包时间
- 启用的 build tags

Settings → Diagnostics 页面展示 `Libmihomo.Version()` 返回的 `VersionInfo`，方便附在 issue 报告中。

构建标签当前使用 `with_gvisor with_low_memory`：

- `with_gvisor`：保留 sing-tun 的 gVisor netstack（NE 必需）；
- `with_low_memory`：把 mihomo 每连接中继缓冲减半（TCP 32→16KB，UDP 16→8KB），并打开 `features.WithLowMemory`。100 个并发连接约可省 2.4MB。

构建器最后还会对 xcframework 各 slice 执行 `strip -x`，进一步压缩 NE 进程的二进制体积。

## 故障排查

| 现象 | 可能原因 |
|---|---|
| `No such module 'Libmihomo'` | 忘了跑 `python3 build.py libmihomo` |
| 连上几秒就掉线 | 按掉线时间检查设备的 JetsamEvent 报告，核对系统终止的进程名和原因。也可在 Saved Logs 查看同次启动的 `[OOM]` 记录和最后加载的规则 |
| `could not obtain TUN file descriptor` | 跨版本 iOS 的 KVC 路径变了 — 见 `TunnelFileDescriptor.locate(in:logger:)` |
| 连接成功但所有流量直连 / 全黑 | 检查 YAML 的 `external-controller` 是否可达，并查 Logs 标签页 |
| Dashboard 上 `Memory` 一直为 0 | 扩展尚未起来，`CommandClient` 还在重连退避中 |
