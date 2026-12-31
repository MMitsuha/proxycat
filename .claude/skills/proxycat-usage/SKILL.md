---
name: proxycat-usage
description: ProxyCat（meow-rs 的原生 iOS / macOS 客户端）的完整使用指南：安装与构建、配置导入与多选合并、连接 VPN、仪表盘、代理组与节点质量历史、节点管理与分享链接、网络诊断中心（配置体检 / 规则匹配测试 / 网络事件时间线）、连接列表、实时日志与已保存日志、原生 Surge 模块与 MITM 证书、MITM 日志与临时 HTTP 抓包、自动连接、统计、iCloud 备份、设置页结构、网页配置编辑器、iOS 控制中心与小组件、macOS 菜单栏。Use when the user asks how to use or operate the ProxyCat app — importing profiles, subscriptions, merging, connecting, dashboard, proxies, nodes, diagnostics, rule test, connections, logs, Surge modules, MITM certificate and capture, web editor, widgets, menu bar, settings.
---

# ProxyCat 程序使用（自足指南）

本 skill 自足：回答「ProxyCat 怎么用」所需的全部事实都写在这里，不依赖仓库其他文件。需要核对实现细节时看文末「代码入口」。

## 概览

- ProxyCat 是 [meow-rs](https://github.com/MMitsuha/meow-rs)（v0.34.1）的原生客户端：SwiftUI 界面 + 系统 Packet Tunnel VPN 扩展 + Rust 静态库 XCFramework（`libmeow/` 编译生成的 `MeowCore.xcframework`）。
- 平台：iOS 17+ / macOS 14+。两端共享同一套内核、YAML 主配置格式、原生 Surge 模块接口与界面代码。
- 界面语言：English、简体中文、日本語、Русский、العربية（阿拉伯语为从右到左排版）。回答用户问题时使用对应语言的界面名称。
- 分发：TestFlight 公测（https://testflight.apple.com/join/rC17t4nQ）、GitHub Releases（https://github.com/MMitsuha/proxycat/releases），或按 `docs/build.md` 从源码构建。
- 数据空间（App Group `group.io.proxycat`）：核心配置、工作目录、模块清单与本机证书身份位于 `Meow/`（`Meow/Profiles/`、`Meow/Working/`、`Meow/Private/identity.json`、`Meow/surge.json`、`Meow/runtime_settings.json`、`Meow/m.sock`），会话日志位于 `Logs/proxycat-*.log`。

## 安装与首次启动

- **TestFlight / Releases**：iOS IPA 需自行签名；macOS 预览版（`--adhoc` / GitHub Releases DMG）可浏览界面与离线诊断，运行系统 VPN 需要带 Network Extension 与 App Group 权限的签名版本。
- **源码构建**：准备 Xcode 26+、Python 3.10+、Git、XcodeGen、CMake 与 rustup：
  - 首次准备：`python3 build.py core init && python3 build.py core tools && python3 build.py setup --assets`
  - 日常构建：`python3 build.py build sim`（iOS 模拟器）、`python3 build.py build device --team <ID>`（iOS 真机）、`python3 build.py build macos --adhoc --run`（macOS 预览）或 `python3 build.py build macos --team <ID> --run`（macOS 签名版）。
- 首次启动自动创建直连示例配置（`BundledAssets/default-profile.yaml`），全部流量走 `DIRECT`，可直接用于验证系统 VPN 授权。

## 配置管理

### 导入方式（「配置」页右上角加号）

1. **从 URL 下载**：粘贴返回标准 YAML 的订阅链接，可选择是否开启自动更新；列表显示订阅用量与到期提醒，支持逐条刷新与补充未提供的额度/到期日。
2. **导入 YAML**：选取本地 `.yaml` / `.yml` 文件，或从 iOS「文件」通过系统共享菜单导入。
3. **新建或粘贴 YAML**：填入名称并编辑或粘贴全文。

导入、编辑保存与合并前统一由 `meow-rs` 校验；主配置如包含 `mitm`、`module`、`modules`、`script`、`ca-p12` 等保留字段会被拒绝，需移除后改由「模块」导入原生 Surge 模块。

### 自动更新与本地修改提醒

- 同时开启「设置 → 配置」中的「自动更新」与该订阅菜单中的「自动更新」后，应用在前台会检查距上次保存已满 24 小时的订阅。
- 通过 YAML 编辑器、节点管理或网页编辑器修改远程订阅前，应用会提示下次更新将覆盖本地修改。

### 多选合并

在「配置」页进入多选模式，勾选两份及以上配置后点「合并」生成新的本地配置，原配置不变。合并保留第一份配置的基础设置，汇总节点、代理组、代理提供者、规则提供者、命名子规则与分流规则（同名节点与提供者沿用首份定义，同名代理组合并成员与提供者列表），**不继承原有配置专属模块或授权**，结果经 `meow-rs` 校验后保存。

## 连接与系统入口

- **连接 / 断开**：在「配置」页选中目标配置，回到「仪表盘」点「连接」。首次连接按系统提示允许添加 VPN 配置。
- **iOS 18+ 控制中心与主屏幕小组件**：控制中心提供 VPN 开关；主屏幕提供小、中、大三种尺寸小组件，展示当前配置、VPN 状态、实时速率、活跃连接数与今日流量，支持一键连接或断开。
- **macOS 菜单栏**：显示状态栏猫脸图标（连接后加粗），可选显示实时上下行速率；支持连接/断开、切换或重载配置、批量更新订阅、搜索和切换节点、查看最近使用的节点、测速、清理 DNS 缓存与打开主窗口/设置。

## 运行时覆盖要点

启动 VPN 或重载配置时，扩展按应用设置覆盖部分 YAML 字段（编辑器与导出的 YAML 保留原值）：

- `log-level` ← 「日志」页选择的录制级别（默认 `warning`）。
- 订阅中的入站代理端口（`mixed-port`、`port`、`socks-port` 等）、`listeners`、`allow-lan`、`interface-name`、`routing-mark`、`ntp`、`geo-auto-update` 均被忽略或重置。
- DNS 默认使用真实地址（`redir-host`）并通过隧道接管（`198.18.0.2:53` / `[fd00:7f::2]:53` + `tun.dns-hijack`）；设置 `tun.dns-mode: disabled` 且移除 `tun.dns-hijack` 可保留系统解析器。
- iOS 可通过 `proxycat-ios-route-mode: profile` 与非空 `tun.route-address` 仅接管指定 CIDR（不替换系统 DNS）；macOS 仅支持全局模式。变更路由设置需重连。
- 原生控制通过 `Meow/m.sock` 通信，不受「停用 Web 控制器」开关影响；可选 Web 控制面板默认停用，启用后监听 `127.0.0.1:9090` 并使用会话令牌。

## 仪表盘、代理与节点管理

- **仪表盘**：查看连接状态、实时上下行速率、累计流量、活跃连接数（点按进入连接列表）与扩展内存状态；底部「网站延迟测试」卡片保留最近 12 次结果，可在「设置 → 延迟测试」调整间隔或关闭。「打开 Web UI」仅在放开 Web 控制器后可用。
- **代理页**：切换「代理组」与「提供者」标签，支持手动切换节点、排序、卡片/列表布局、隐藏不可用节点、批量测速（最多 10 并发交错测试）、查看节点质量历史（延迟走势、中位数、P95、抖动与可用率）以及一键更新提供者。
- **管理节点**：在「配置」页长按或点操作菜单进入「管理节点」，按当前 `meow-rs` 支持的 16 种协议（`direct`、`dns`、`rematch`、`ss`、`snell`、`trojan`、`vless`、`vmess`、`http`、`socks5`、`hysteria2`、`anytls`、`tuic`、`wireguard`、`masque`、`trusttunnel`）增改节点，支持粘贴分享链接（`ss://`、`vmess://`、`vless://` 含 Shadowrocket 格式、`trojan://`、`hysteria2://`/`hy2://`、`tuic://`、`anytls://`、`http://`/`https://`、`socks5://`），重命名节点会同步更新代理组与规则引用。

## 网络诊断中心

从 iOS 仪表盘或 macOS 侧栏进入「网络诊断中心」：

- **网络检测与 DNS 工具箱**：检测网络路径、系统与内核 DNS、HTTPS 耗时，支持指定代理组或直连、反查 IP 映射、清理 DNS 缓存与分享脱敏报告。
- **配置体检（Config Doctor）**：离线按行检查重复/被遮挡规则、缺失目标引用与应用覆盖字段，不切换生效配置。
- **规则匹配测试（Rule Test）**：加载本机 `geosite.dat`、`Country.mmdb`、`ASN.mmdb` 和缓存规则集离线推演，支持模拟目标 IP、嗅探域名、源 IP、端口、进程与 UID，查看完整匹配轨迹与跳过的规则，跳转到 YAML 行号或直接修改单条规则策略，并在编辑/更新后对比匹配变化。
- **网络事件时间线**：查看最近 500 条本机网络状态变化与中断恢复记录（不含网络名、节点名与原始日志）。

## 连接、日志与流量统计

- **连接列表**：搜索、排序、查看单条连接命中的规则与代理链、关闭单条或全部连接。
- **实时日志**：工具栏设置录制门槛（控制内核录制和会话文件），下方芯片筛选列表可见级别（Debug / Info / Warning / Error）；向上翻阅时暂停自动跟随并显示新增条数，支持暂停、搜索、复制与「分享」导出当前可见行。
- **已保存日志**：按会话时间浏览历史 `proxycat-*.log`（当前活跃会话带 `LIVE` 标记），在「设置 → 存储」配置保留策略（永久或最近 10 / 50 / 100 次会话）。
- **统计**：iOS 位于「设置 → 统计」，macOS 位于侧栏。支持按日期、小时、节点、代理组、规则、配置与网络类型查看流量并导出 CSV（域名统计默认关闭）。

## 原生 Surge 模块与 HTTPS 改写

ProxyCat 仅支持内核原生执行的 Surge 模块（`[Rule]`、`[MITM]`、`[Header Rewrite]`），不执行 JavaScript，不支持 `[Script]`、`[URL Rewrite]`、`[Body Rewrite]`、`[Panel]`、`[Host]` 或其他客户端格式转换。

### 添加、授权与复核

1. 全局模块在「配置 → 模块」添加，配置专属模块在对应配置操作菜单的「模块」中添加。支持粘贴、打开 `.sgmodule` 文件、系统「打开方式」导入、下载无凭据 HTTPS 链接或载入内置示例。
2. 先点「校验」检查语法并展开所有 `#!arguments` 参数；纯 `[Rule]` 模块只需开启「允许分流规则」，无需证书。
3. 含 `[MITM]` 或 `[Header Rewrite]` 的模块需先信任本机根证书，再开启「允许 HTTPS 改写」。
4. 启用、重排、修改作用域或停用模块时，应用展示「确认生效规则」复核合并后的最终主机范围、头改写与分流顺序；随时可在「模块权限与影响范围」核对全局先于配置专属的执行顺序。
5. 修改源码、参数、目标配置或在列表/编辑器中停用模块均会清除已授权限。远程模块自动检查发现新版本时，已批准版本继续生效，新内容作为待复核草稿保存。

### 本机 MITM 证书（仅在需要 HTTPS 改写时安装）

1. 打开「设置 → MITM 证书」点「安装证书」生成本机独立身份（私钥保存在 `Meow/Private/identity.json`，不随配置或 iCloud 同步，损坏时不会静默重新生成），核对 SHA-256 指纹并导出公开证书。
2. **iOS**：系统「设置 → 通用 → VPN 与设备管理」安装描述文件，再在「通用 → 关于本机 → 证书信任设置」开启完全信任。
3. **macOS**：在「钥匙串访问」导入「登录」钥匙串，将 SSL 信任设为「始终信任」。
4. 返回应用点「刷新状态」，系统通过隔离的本地 TLS 探测（`verify.proxycat.test`）确认状态为「已信任」后，方可授予 HTTPS 权限。
5. 停用或证书失效时，可在模块列表点「停用所有 HTTPS 模块」一次性撤销全部配置的 HTTPS 授权（保留纯分流模块），再在系统设置中删除根证书。

### MITM 日志与临时 HTTP 抓包

- 连接 VPN 后，在「日志 → MITM 日志」查看内核记录的主机、阶段、结果与耗时。
- HTTP 抓包默认关闭，需手动开启（可选按主机过滤）；默认上限 3 分钟 / 100 个请求，停止后只有点「保存抓包」才会保留，未保存会话会在断开 VPN、切换配置或变更模块授权时自动清除。
- HTTPS 改写仅拦截经 TCP 协商 HTTP/1.1 的连接（不支持强制仅 HTTP/2 或 UDP HTTP/3），调试请用 `curl --http1.1`。

## 自动连接、iCloud 备份与网页编辑器

- **自动连接**（「设置 → 自动连接」）：先手动连接一次完成系统 VPN 授权，再按 Wi-Fi SSID（区分大小写，按首条匹配）、蜂窝网络（iOS）与默认动作配置「连接 / 断开 / 忽略」。
- **iCloud 备份**（「设置 → iCloud 备份」）：使用 `meow-profile-settings-v2.json` 同步配置、当前选中项、运行与宿主偏好、自动连接规则与日志保留策略，上传与恢复前由 `meow-rs` 逐份校验；首次发现两端差异时先展示配置数量供选择方向。日志、缓存、流量历史、Surge 模块与 MITM 私钥不上传。
- **网页配置编辑器**（「设置 → 网页编辑器」）：在同一可信局域网内启用（默认端口 `8787`，明文 HTTP，仅前台运行，需允许「本地网络」权限），复制带会话令牌的链接在电脑浏览器编辑并校验 YAML，用完请关闭。

## 设置页结构

- **通用**：外观（主题色 + iOS「状态栏 → 隐藏 VPN 图标」）、配置（显示配置提示、自动更新）、自动连接、延迟测试（自动测速、网站延迟测试与间隔）、登录时启动（仅 macOS）。
- **Surge 模块**：模块、MITM 证书。
- **Web UI**：网页编辑器、停用 Web 控制器（默认开启）。
- **数据与存储**：iCloud 备份、存储（缓存清理与已保存日志保留策略）、统计（仅 iOS；macOS 在侧栏）。
- **关于**：应用版本、诊断（内核版本与网络诊断中心入口）、ProxyCat / meow-rs GitHub 与 Telegram 链接。

## 注意事项

- MITM 根证书私钥仅保存在本机 `Meow/Private/identity.json`，切勿导出或提交仓库。
- 网页配置编辑器为局域网明文 HTTP，仅在可信网络临时使用。
- iOS 模拟器与 macOS 预览版无法建立系统 VPN 隧道。
- 订阅配置被本地修改后，下次自动更新会覆盖本地改动（编辑前会提醒先导出）。

## 代码入口（核对细节用）

- 配置、模块与路径：`Library/Stores/ProfileStore.swift`、`Library/Stores/ModuleStore.swift`、`Library/Support/FilePath.swift`、`Library/Support/AppConfiguration.swift`
- 设置与模块界面：`ApplicationLibrary/Settings/SettingsView.swift`、`ApplicationLibrary/Profiles/ModuleListView.swift`、`ApplicationLibrary/Profiles/ModuleEditorView.swift`、`ApplicationLibrary/Logs/MitmLogsView.swift`
- 网页编辑器：`Library/Services/WebConfigServer.swift`、`Library/Services/WebConfigRouter.swift`、`ApplicationLibrary/Settings/WebEditorSettingsView.swift`
- Rust 内核封装：`libmeow/src/{profile,session,packet_flow,control,surge,identity,diagnostics}.rs`、`libmeow/src/nodes/`
- 用户文档：`README.md`、`docs/meow-rs.md`、`docs/mitm.md`、`docs/build.md`、`docs/release.md`
