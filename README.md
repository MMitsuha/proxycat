<div align="center">
  <img src="assets/app-icon.png" width="128" alt="ProxyCat">
  <h1>ProxyCat</h1>
  <p>面向 iOS / macOS 的原生 <a href="https://github.com/MetaCubeX/mihomo">mihomo</a> 客户端</p>
  <p>
    <a href="https://testflight.apple.com/join/rC17t4nQ"><img src="https://img.shields.io/badge/TestFlight-公测-0071E3?logo=apple&logoColor=white" alt="TestFlight 公测"></a>
    <a href="https://github.com/MMitsuha/proxycat/releases"><img src="https://img.shields.io/github/v/release/MMitsuha/proxycat?label=Release&color=34C759" alt="GitHub Releases"></a>
    <a href="https://t.me/+DkPSLsB8l6U0ZTU1"><img src="https://img.shields.io/badge/Telegram-群组-26A5E4?logo=telegram&logoColor=white" alt="Telegram 群组"></a>
    <a href="LICENSE"><img src="https://img.shields.io/github/license/MMitsuha/proxycat?label=License" alt="License"></a>
  </p>
  <p><sub>iOS 17+ · macOS 14+ · SwiftUI · Packet Tunnel · 内置 mihomo 内核</sub></p>
  <p>
    <a href="#简介">简介</a> ·
    <a href="#用法">用法</a> ·
    <a href="#运行时配置覆盖">配置覆盖</a> ·
    <a href="#https-改写与模块">MITM 与模块</a> ·
    <a href="#编译">编译</a> ·
    <a href="#截图">截图</a> ·
    <a href="#文档">文档</a>
  </p>
</div>

---

## 简介

ProxyCat 使用 SwiftUI 构建原生界面，通过系统 Packet Tunnel 扩展运行内置的 mihomo 内核。应用直接使用标准 mihomo YAML 格式，常见的订阅链接、规则集与代理协议均可原样导入，配置与节点编辑、诊断排查、流量分析、日志与 HTTPS 改写均在应用内完成。

| 模块 | 能力 |
| --- | --- |
| **配置与订阅** | 文件 / 共享菜单 / 订阅 URL / 粘贴 / 新建 YAML 导入；保存前经 mihomo 校验；当前配置置顶与搜索；订阅用量与到期总览、提醒；前台 24 小时自动更新；多选合并为新本地配置 |
| **节点与代理** | 按配置管理本地节点，支持分享链接粘贴导入（含 Shadowrocket 形式 VLESS）与结构化协议字段编辑；代理组 / 提供者切换、筛选、排序、卡片与列表布局、并发测速（最多 10 路）及**节点质量历史**（延迟走势、中位数、P95、抖动、可用率） |
| **仪表盘与连接** | 连接状态、上下行实时速率、累计流量、活跃连接数、扩展内存预算与网站延迟历史（Bilibili / 抖音 / Google / Cloudflare，最近 12 次结果，可关闭）；连接列表支持搜索、排序、关闭及查看命中规则 |
| **网络诊断中心** | 网站连通性与各阶段耗时检测（可选代理组或直连，分享脱敏报告）；**DNS 工具箱**（多记录查询、TTL、IP 反查、清理缓存）；**规则匹配测试**（离线 GeoSite / GeoIP / ASN 与缓存规则集推演、可选 DNS 复测、匹配轨迹、行号跳转与对比重跑）；**配置体检**（重复/遮挡规则、引用问题与运行时覆盖）；**网络事件时间线**（最近 500 条脱敏记录，汇总近 24 小时中断与恢复） |
| **HTTPS 改写与模块** | 每份配置独立编辑域名、端口、排除域名、ECH 策略、重写规则（含作者、说明与单条停用）和定时任务；**跨配置独立模块**支持原生 YAML 及 Surge / Loon / Quantumult X / Stash 常用语法、参数编辑、权限与影响范围、调试工作台、面板与富通知；内置根证书安装与信任检测 |
| **日志与统计** | 实时日志将「录制门槛」与「显示级别」分离，支持搜索高亮、暂停、非跟随新增条数按钮、复制与分享；**独立 MITM 日志**（本机最近 100 条、改写前后对比、凭据遮蔽）；历史会话与保留策略；7 / 14 / 30 天及自选日期流量统计、小时分布、多维抽样明细（节点 / 代理组 / 规则 / 配置 / 分流方式 / 网络类型 / 默认关闭的域名统计）与 CSV 导出 |
| **同步与局域网编辑** | iCloud 备份（同步配置与通用偏好，不上传日志、缓存、MITM 私钥及本机专用的网页编辑器与自动更新开关，首次冲突先确认）；局域网网页配置编辑器（默认端口 `8787`，令牌保护）；按 Wi-Fi / 蜂窝 / 默认动作自动连接；自定义主题色与触感反馈 |
| **系统集成与多语言** | iOS 18+ 控制中心 VPN 开关与**主屏幕小组件**（小 / 中 / 大）；iOS YAML 隧道路由与 TCP 回环；iOS 状态栏「隐藏 VPN 图标」；macOS 菜单栏（可选实时速率、切换/重载配置、批量更新订阅、搜索与切换节点、最近节点、测速、清理 DNS 缓存）、独立设置窗口与「登录时启动」；支持 English、简体中文、日本語、Русский、العربية（RTL） |

> [!NOTE]
> iOS 与 macOS 共享同一套内核与配置格式，仅在导航结构上按平台习惯区分：iOS 底部为「仪表盘 / 配置 / 日志 / 设置」（诊断入口在仪表盘右上角，统计位于「设置 → 数据与存储」）；macOS 侧栏为「仪表盘 / 配置 / 日志 / 统计 / 网络诊断中心」，设置位于独立窗口。

## 用法

### 安装

| 渠道 | 说明 |
| --- | --- |
| **TestFlight** | 加入 [TestFlight 公测](https://testflight.apple.com/join/rC17t4nQ)，按提示安装 |
| **GitHub Releases** | 正式版本附注标签推送后自动发布至 [Releases](https://github.com/MMitsuha/proxycat/releases)（附 SHA-256 校验值）：提供未签名 iOS 真机包（需自行配置匹配权限后签名，普通侧载可能无法启用 VPN）与 macOS 预览版 DMG（无 VPN 功能、未公证） |
| **自行编译** | 见[编译](#编译)一节，使用 Xcode 安装到自己的设备 |

### 添加配置与连接

1. 打开「配置」，任选一种方式添加标准 mihomo YAML（参考 [sample-profile.yaml](sample-profile.yaml)）：
   - 通过「文件」或系统共享菜单导入 `.yaml` / `.yml`；
   - 从订阅链接下载（下拉列表可刷新，也可在「订阅」总览中查看额度、到期时间与提醒）；
   - 新建空白配置或粘贴 YAML 内容，在内置编辑器中编写。
2. 首次安装会自动创建一份「默认」配置。通过 URL 导入时可选择是否允许自动更新（应用前台、距上次保存满 24 小时触发）；本地修改订阅配置前会提示下次更新将覆盖修改。
3. 在「配置」中点「选择」勾选两份及以上配置，可「合并」为新的本地配置而不改动原配置。
4. 选中配置后回到「仪表盘」点「连接」，首次使用按系统提示允许添加 VPN 配置。

断开方式：在应用内再次点按连接按钮；iOS 18+ 可用控制中心开关或主屏幕小组件；macOS 可用菜单栏图标。

### 日常功能

- **代理与质量**：从「仪表盘」进入「代理」（已连接时可用），在「代理组」与「提供者」间切换。手动测速最多并发 10 路，并按生效配置记录节点质量历史，支持按可用率或抖动排序；提供者支持一键全部更新。
- **节点管理**：在「配置」页长按或左滑配置选择「节点管理」（macOS 用行尾操作菜单）。点「＋」进入添加节点页后可「粘贴」分享链接自动解析，或手动选择协议编辑选项，保存前自动校验并写回 YAML。
- **连接详情**：点按仪表盘上的活跃连接数进入列表，可搜索、排序、单条关闭或全部关闭，点开条目查看路由与命中规则。
- **日志**：在「日志」页顶部设置「录制门槛」（同时作用于实时日志与会话文件，默认 `warning`），下方 chips 控制当前列表显示级别。向上翻阅旧日志时不会被新日志拉回底部，右下角悬浮按钮显示新增条数；操作菜单支持复制、分享与清空。历史会话位于「已保存日志」，正在写入的会话带 `LIVE` 标记；独立「MITM 日志」在断开 VPN 后仍可搜索和清空。
- **网络诊断与规则测试**：从「网络诊断中心」进入「DNS 工具箱」「规则匹配测试」「配置体检」「网络事件时间线」以及「模块权限与影响范围」。「规则匹配测试」支持点击规则跳转到 YAML 编辑器对应行并高亮，保存配置或更新订阅后自动离线重跑已保存用例并记录对比结果。
- **流量统计**：提供 7 / 14 / 30 天与自选日期范围、小时分布、按维度抽样明细与 CSV 导出。服务商订阅用量与设备本地流量分开展示；域名统计默认关闭，关闭后会清除该维度历史。
- **自动连接与外观**：在「设置 → 通用」中配置按 Wi-Fi（SSID）/ 蜂窝网络 / 默认动作自动连接、网站延迟测试与自动测速开关、自定义主题色及配置提示开关；iOS 状态栏「隐藏 VPN 图标」位于「设置 → 通用 → 外观」（排除 `0.0.0.0/31` 与 `::/127`，依赖系统特性，重连后生效）；macOS「登录时启动」位于「设置 → 通用」。

### iOS 本机 TCP 回环（SideStore）

**仅使用 SideStore** 时，在「配置」页点「＋ → 新建或粘贴 YAML」，填入以下完整配置，保存并选中后连接 VPN。iOS 仅将 `10.7.0.1/32` 送入隧道用于访问本机配对服务，其余流量和 DNS 仍由系统处理。

```yaml
proxycat-ios-route-mode: profile
tun:
  route-address: [10.7.0.1/32]
  loopback-address: [10.7.0.1]
rules:
  - MATCH,DIRECT
```

**同时使用日常代理和 SideStore** 时，将以下字段合并进日常代理配置（已有 `tun` 段时补上 `loopback-address` 即可）：

```yaml
proxycat-ios-route-mode: full
tun:
  loopback-address: [10.7.0.1]
```

> [!IMPORTANT]
> `profile` 模式仅支持显式 `tun.route-address` CIDR，不支持排除项或 `rule-set`，且**仅用于 iOS**（macOS 会拒绝加载该模式的配置）。旧版回环开关仅兼容未指定 `proxycat-ios-route-mode` 的配置；更改路由或回环地址后需重新连接 VPN。

### 网页配置编辑器

进入「设置 → Web UI → 网页编辑器」开启开关（默认端口 `8787`，可设 `1024–65535`）。在同一局域网内用电脑浏览器访问页面显示的地址即可编辑本机配置：

- 点「复制链接」获取带令牌的直达地址，或点「复制令牌」后手动输入；令牌每次启动生成，不落盘。
- iOS 仅在应用处于前台时运行（打开「本地网络」权限）；macOS 在应用运行期间可用。
- 该服务使用明文 HTTP，请仅在可信网络中开启；它只负责编辑 YAML，与仪表盘「打开 Web UI」（mihomo 控制面板）不同。
- 若配置在原生端被修改、重命名或更新订阅，编辑器会保留草稿并提示冲突，避免误覆盖。

## 运行时配置覆盖

启动 VPN 或由 App 重载配置时，下列字段会在内存中被覆盖，**编辑器与导出的 YAML 仍保留原值**。可在「网络诊断中心 → 配置体检」中按行检查当前配置受影响的字段。通过 mihomo Web 控制器直接重载配置是独立入口。

| 日志、DNS 与状态 | App 运行时取值 |
| --- | --- |
| `log-level` | 取「日志」页选择的 `debug`、`info`、`warning`、`error` 或 `silent`（默认 `warning`）。连接期间调整立即生效 |
| `dns.enable`、`dns.enhanced-mode` | 固定为 `true` 与 `redir-host`（YAML 写 `fake-ip` 时查询仍返回真实 IP；上游仍由 `dns.nameserver` 等决定） |
| `dns.cache-max-size` | iOS 扩展在未显式指定（为 `0`）时设为 `1024`，减少长期驻留内存；显式非零值保持不变 |
| `profile.store-selected`、`profile.store-fake-ip` | 均为 `true`（重载后恢复手选节点；运行时使用 `redir-host`，不会建立 fake-IP 地址池） |
| `geodata-loader` | 仅将 `standard` 替换为 `memconservative` |

**Web 控制器。** 「设置 → Web UI → 停用 Web 控制器」默认开启，连接期间切换会触发重载。

| 字段 | 停用（默认） | 允许 |
| --- | --- | --- |
| `external-controller-unix` | App Group 共享目录下的 `controller.sock`（供原生界面通信） | 同左 |
| `external-ui-name`、`external-ui-url` | 空字符串（避免内核同步下载外部面板） | 同左 |
| `secret` | 空字符串 | 空字符串 |
| `external-controller` | 空字符串 | `127.0.0.1:9090` |
| `external-ui` | 空字符串 | `ui` |
| `external-controller-tls`、`external-controller-pipe` | 空字符串 | 保留 YAML 解析值 |
| `external-controller-cors.allow-origins` | 保留 YAML 解析值 | 仅 `http://127.0.0.1:*`、`http://[::1]:*`、`http://localhost:*` |
| `external-controller-cors.allow-private-network` | 保留 YAML 解析值 | `false` |

**系统隧道与路由。** 扩展接管系统分配的 utun 文件描述符后覆盖以下字段。全隧道模式下系统安装 IPv4 / IPv6 默认路由，DNS 地址为 `198.18.0.2` 与 `fd00:7f::2`；入隧道后 `tun.dns-hijack` 与 `rules` 仍按配置生效。

| 字段 | App 运行时取值 |
| --- | --- |
| `tun.enable`、`tun.file-descriptor`、`tun.device` | `true`、会话 utun fd、空字符串（请勿手写 `file-descriptor`） |
| `tun.stack`、`tun.mtu` | `gvisor`、`1500` |
| `tun.recvmsgx`、`tun.processors-per-channel` | `false`、`1` |
| `tun.inet4-address`、`tun.inet6-address` | 全隧道为 `198.18.0.1/16` 与 `fd00:7f::1/64`；iOS `profile` 模式仅配置含路由的地址族（`/32` 或 `/128`） |
| `tun.auto-route`、`tun.auto-detect-interface`、`tun.auto-redirect`、`tun.strict-route` | 均为 `false` |
| `interface-name`、`routing-mark` | 空字符串、`0` |
| `tun.route-address`、`route-address-set`、`route-exclude-address`、`route-exclude-address-set` 及 `inet4-`/`inet6-` 变体 | iOS `profile` 模式先按 `tun.route-address` 安装系统路由，随后全部清空内核路由字段 |

**导入与保存校验。** 校验阶段同样将 `geodata-loader: standard` 改作 `memconservative`，并临时使用 `profile.store-fake-ip: false` 让 fake-IP 地址池只驻留内存；同时校验 `proxycat-ios-route-mode`、`tun.dns-mode` 与 `tun.dns-hijack`。

## HTTPS 改写与模块

### 证书安装与规则编辑

1. 在「设置 → 模块与脚本 → MITM 证书」生成并安装本地根证书（`Working/mitm_ca.crt` 与 `Working/mitm_ca.key`）。
2. **iOS**：到系统「设置 → 通用 → VPN 与设备管理」安装描述文件，再到「设置 → 通用 → 关于本机 → 证书信任设置」开启完全信任；**macOS**：在「钥匙串访问」中将生成的证书设为「始终信任」。
3. 回到 ProxyCat 点「Refresh Status」确认信任状态。
4. 在「配置」页右滑目标配置进入 **MITM**（macOS 用行尾操作菜单），配置域名、排除域名、端口、ECH 策略与重写规则；或进入「配置 → 模块」添加**跨配置生效**的独立模块（支持原生 MITM YAML 与 Surge / Loon / Quantumult X / Stash 常用模块，不改写订阅原文）。

> [!WARNING]
> `mitm_ca.key` 私钥仅保存在本机，请勿导出或提交到仓库。如删去证书或私钥，下次安装会生成新的根 CA，需手动移除旧证书。

### 脚本与资源限制

重写规则按 URL 正则匹配，请求与响应阶段各执行第一条命中的启用规则（模块按列表顺序优先于当前配置自身的规则）。除拒绝、重定向、头/体正则替换与 jq 外，还支持内联 JavaScript 与二进制正文改写（`response-js-binary`，读写 `Uint8Array` 格式的 `bodyBytes`）。

| 项目 | 限制 |
| --- | --- |
| 配置内联脚本源码 | 最多 **256 KiB** |
| 模块单份脚本 / 源文本 | 各最多 **2 MiB**（最多 64 份脚本、64 份 × 1 MiB 资源文件；整个模块清单上限 8 MiB；单模块导入展开预算 4 MiB；相同脚本共享缓存与编译结果） |
| 单次执行时限与堆 | 限时 **250 ms**（声明允许联网主机时 **5 s**），堆上限 **16 MiB** |
| 并发与正文 | 改写与脚本任务共享 **3** 个并发槽位；传输、解码与写回正文各限 **1 MiB** |

相关示例与完整说明：[MITM 配置与脚本接口](docs/mitm.md) · [YouTube 原生二进制规则](docs/examples/youtube-response.yaml) · [独立模块示例](docs/examples/mitm-module.yaml) · [面板示例](docs/examples/module-panel.yaml) · [富通知示例](docs/examples/module-notification.yaml) · [JavaScript 示例指南](docs/examples/javascript.md)

### 第三方模块兼容性实测

以下两轮均为离线测试，未使用真实账号或真机 VPN 流量；「可加载」仅表示至少生成一条可执行规则、任务、面板、分流或 Hosts 映射，不代表全部规则语义等价。

| 批次 | 样本来源 | 默认权限可加载 | 允许分流后可加载 | 请求回放通过 | 报告 |
| --- | --- | ---: | ---: | ---: | --- |
| **2026-12-14** | 11 个仓库，90 份样本 | 74 → **88 / 90**（97.8%，66 无警告 / 22 有警告） | — | **52 / 53**（98.1%，45 份模块） | [逐项结果](docs/module-compatibility-2026-12-14.md) |
| **2026-12-26** | 27 个仓库，50 份新样本 | 43 → **44 / 50**（88.0%，29 无警告 / 15 有警告） | **46 / 50**（92.0%，34 无警告） | 39 → **50 / 60**（83.3%，27 份模块） | [复测报告](docs/module-compatibility-2026-12-26.md) |

2026-12-26 批次另附 18 个 Go 回归测试与 7 个离线端到端用例（覆盖四种格式的本地 HTTPS 代理请求、热重载失败回退、Stash 面板任务、分流授权与重启后状态）。

### 模块性能基准

2026-12-15 在 Apple M3 Pro（18 GiB、macOS 27.2.1、Go 1.26.3、arm64）离线测得：`-cpu=1 -benchtime=1s -count=5`，取 5 轮中位数。均为 Go 内核成本（堆分配为累计值，非峰值 RSS），不含网络、TLS 握手与界面渲染。

| 项目 | 测试口径 | 中位耗时 | Go 堆分配 / 次 |
| --- | --- | ---: | ---: |
| **批量加载** | 88 份模块与缓存资源清单（2.36 MiB） | 428.43 ms | 396.45 MiB |
| **单模块预览** | 相同 100 条 URL 拒绝规则（ProxyCat / Surge / Loon / QX / Stash） | 0.639 / 1.160 / 1.116 / 1.204 / 1.201 ms | 750.9 / 1483.9 / 1476.9 / 1503.3 / 1540.6 KiB |
| **URL 匹配（100 条）** | 首条命中 / 末条命中 / 未命中 | 0.59 / 10.41 / 9.87 µs | — |
| **URL 匹配（1000 条）** | 首条命中 / 末条命中 / 未命中 | 0.57 / 100.00 / 101.61 µs | — |
| **正文改写（4 KiB JSON）** | 正则 / jq / JavaScript（含每次新建与销毁运行环境） | 31.46 / 27.06 / 4427.40 µs | 47.3 / 36.1 / 2797.4 KiB |

复测命令（完整原始数据见 [module-benchmark-2026-12-15.txt](docs/module-benchmark-2026-12-15.txt)；自定义清单可设置 `PROXYCAT_BENCH_CATALOG` 为 `modules.json` 绝对路径）：

```bash
go -C libmihomo test -run '^$' -bench '^BenchmarkModule' -benchmem -cpu=1 -benchtime=1s -count=5 .
go -C mihomo test -run '^$' -bench '^BenchmarkModule' -benchmem -cpu=1 -benchtime=1s -count=5 ./rewrite
```

## 编译

### 环境要求

| 依赖 | 说明 |
| --- | --- |
| macOS + Xcode 26+ | 构建 iOS / macOS 应用与 Packet Tunnel 扩展 |
| [XcodeGen](https://github.com/yonaskolb/XcodeGen) | 根据 `project.yml` 生成 `ProxyCat.xcodeproj` |
| [Go](https://go.dev/) 1.26+ | 编译内置 mihomo 内核（`libmihomo/go.mod` 要求 `1.26.0`） |
| gomobile / gobind | 通过 `python3 build.py core tools` 按 `go.mod` 版本自动安装 |
| Python 3.10+ | 运行 `build.py`（仅依赖标准库） |

### 首次构建

```bash
git clone --recurse-submodules https://github.com/MMitsuha/proxycat.git
cd proxycat

export XCODE_DEVELOPMENT_TEAM=ABCDE12345   # 可选：真机或 macOS VPN 签名团队
python3 build.py core init                 # 补齐 mihomo 子模块（克隆时若已拉取可跳过）
python3 build.py core tools                # 安装与 libmihomo/go.mod 匹配的 gomobile / gobind
python3 build.py setup --assets            # 下载资源、构建 Libmihomo.xcframework 并生成工程
python3 build.py doctor                    # 检查工具链、子模块、切片与资源
```

若 `doctor` 找不到 `gomobile` / `gobind`，请将 `GOBIN`（或 `$(go env GOPATH)/bin`）加入 `PATH`。

### 常用命令

所有命令均支持 `--dry-run`、`--json`、`--verbose` 与 `--quiet`；完整说明见 [docs/build.md](docs/build.md)。

| 命令 | 作用 |
| --- | --- |
| `python3 build.py setup --assets` | 初始化子模块、下载 Geo / Web UI 资源、构建内核并生成工程（可选 `--target sim\|device\|macos\|release`） |
| `python3 build.py core build` | 仅重建 `Frameworks/Libmihomo.xcframework`（默认全平台；指定 `--target` 会替换整个 XCFramework） |
| `python3 build.py project` | 重新生成 `ProxyCat.xcodeproj` |
| `python3 build.py assets fetch` | 下载 GeoIP / GeoSite / MMDB 与控制面板资源（可追加 `geo` 或 `ui`） |
| `python3 build.py build sim` | 构建 iOS 模拟器版本（不签名） |
| `python3 build.py build device --team <id>` | 构建 iOS 真机版本（需要签名） |
| `python3 build.py build macos --adhoc --run` | 构建并打开 macOS 界面预览版（VPN 不可用） |
| `python3 build.py build macos --team <id> --run` | 构建并打开 macOS 签名开发版（VPN 可用） |
| `python3 build.py build macos --adhoc --install` | 构建 Release 预览版并安装至 `/Applications/ProxyCat Preview.app`（签名版为 `ProxyCat.app`） |
| `python3 build.py run sim --device 'iPhone 17 Pro'` | 构建、安装并启动模拟器应用 |
| `python3 build.py logs macos --follow` | 查看本机实时日志（也支持 `sim`、`device` 与 `--target app\|extension\|all`） |
| `python3 build.py release package` | 在本机打包未签名 iOS IPA 与 macOS 预览版 DMG（配合 `setup --target release --assets`） |
| `python3 build.py clean` | 清理 `build/`、`ProxyCat.xcodeproj` 与 `Frameworks/Libmihomo.xcframework`（仅加 `--go-cache` 才清共享 Go 缓存） |

<details>
<summary>旧版命令别名对照</summary>

原有写法仍保持兼容，常用映射：`all` → `setup`，`libmihomo` → `core build`，`mihomo-init` → `core init`，`sim` / `build --team ID` / `macos` → `build sim` / `build device --team ID` / `build macos`，`assets` → `assets fetch`，`clean-assets` → `assets clean`，`app-icon` → `assets icon`。

</details>

### 测试

```bash
python3 build.py test go          # Go 内核封装测试（等效于 cd libmihomo && go test ./...）
python3 build.py test python      # 构建脚本单元测试
python3 build.py test macos       # macOS Library 单元测试（加 --ui 运行 PcatUITests）
python3 build.py test sim         # iOS 模拟器 Library 单元测试（加 --ui 运行 PcatUITests）
python3 build.py test snapshots   # 五语言黄金图片快照测试
python3 build.py ci               # 检查变更、VERSION / CHANGELOG 并运行完整测试（可加 --lint）
```

可用 `--only SUITE/TEST` 精选单个测试套件或方法，用 `--destination` 或 `SIMULATOR_UDID` 指定模拟器设备。

### 版本号

版本号保存在 [VERSION](VERSION) 中，构建号由当前 Git 提交数自动递增。发布流程详见 [docs/release.md](docs/release.md) 与 [AGENTS.md](AGENTS.md)：

```bash
python3 build.py version                # 查看应用版本、构建号与签名团队
python3 build.py release prepare 1.2.0  # 归档 CHANGELOG「未发布」、更新 VERSION 并重建工程
python3 build.py release tag 1.2.0      # 创建附注标签 1.2.0（不加 v 前缀）
python3 build.py release verify-tag 1.2.0
```

推送正式附注标签（如 `git push origin refs/tags/1.2.0`）会触发 [.github/workflows/release.yml](.github/workflows/release.yml)，在完整 CI 通过后自动发布 GitHub Release。

### 常见问题

| 现象 | 处理 |
| --- | --- |
| `No such module 'Libmihomo'` | 先运行 `python3 build.py core build` |
| 不确定缺少什么工具或资源 | 运行 `python3 build.py doctor` 检查 |
| 真机或 Archive 提示缺少签名团队 | 设置 `XCODE_DEVELOPMENT_TEAM` 后运行 `python3 build.py project` |
| 首次运行缺少 GeoIP / 面板资源 | 运行 `python3 build.py assets fetch` |
| 指定 `--target` 后另一平台编译失败 | 重新运行 `python3 build.py core build` 恢复全部切片 |

## 截图

截图使用简体中文界面；连接地址、节点与流量为示例数据。

| 仪表盘 | 配置 | 统计 | 设置 |
| :---: | :---: | :---: | :---: |
| <img src="assets/dashboard.png" width="200" alt="仪表盘"> | <img src="assets/profiles.png" width="200" alt="配置列表"> | <img src="assets/statistics.png" width="200" alt="统计"> | <img src="assets/settings.png" width="200" alt="设置"> |
| 状态 / 速率 / 内存 / 延迟测试 | 配置列表 / 模块入口 / 提示 | 7 / 14 / 30 天流量 | 通用 / Web UI / 数据与存储 |

| 导入配置 | 配置操作 | 节点管理 | 添加节点 |
| :---: | :---: | :---: | :---: |
| <img src="assets/profile-import.png" width="200" alt="配置导入菜单"> | <img src="assets/profile-actions.png" width="200" alt="配置操作菜单"> | <img src="assets/profile-nodes.png" width="200" alt="节点管理"> | <img src="assets/profile-node-import.png" width="200" alt="添加节点"> |
| 导入 YAML / 订阅链接 / 粘贴 | 长按 / 菜单打开操作 | 本地节点 / 协议 / 服务器 | 分享链接导入 / 手动新建 |

| 编辑节点 | 配置编辑器 | MITM 配置 | 已保存日志 |
| :---: | :---: | :---: | :---: |
| <img src="assets/profile-node-editor.png" width="200" alt="编辑节点"> | <img src="assets/profile-editor.png" width="200" alt="配置编辑器"> | <img src="assets/mitm-config.png" width="200" alt="MITM 配置"> | <img src="assets/saved-logs.png" width="200" alt="已保存日志"> |
| 字段与协议选项 | YAML 编辑与校验 | 域名 / 端口 / 重写规则 | 会话日志 / 保留策略 |

| 模块列表 | 模块编辑 | 模块参数 | 脚本任务 |
| :---: | :---: | :---: | :---: |
| <img src="assets/modules.png" width="200" alt="模块列表"> | <img src="assets/module-editor.png" width="200" alt="模块编辑"> | <img src="assets/module-parameters.png" width="200" alt="模块参数"> | <img src="assets/script-jobs.png" width="200" alt="脚本任务"> |
| 模块启停与排序 | 模块源码与校验 | 参数与联网权限 | 任务列表与通知权限 |

| 自动连接 | MITM 证书 | 诊断 | MITM 日志 |
| :---: | :---: | :---: | :---: |
| <img src="assets/auto-connect.png" width="200" alt="自动连接"> | <img src="assets/mitm-certificate.png" width="200" alt="MITM 证书"> | <img src="assets/diagnostics.png" width="200" alt="诊断"> | <img src="assets/mitm-logs.png" width="200" alt="MITM 日志列表"> |
| SSID / 蜂窝 / 默认动作 | 本地根证书安装与信任 | App Group / 内核版本 / Go 运行时 | 改写命中记录、结果与耗时 |

<p align="center">
  <img src="assets/web-editor.png" alt="网页配置编辑器" width="720">
  <br>
  <sub>网页配置编辑器（电脑浏览器）</sub>
</p>

## 文档

| 文档 | 内容 |
| --- | --- |
| [docs/build.md](docs/build.md) | 完整构建、运行、日志、测试、检查与依赖管理命令 |
| [docs/release.md](docs/release.md) | 签名、归档、TestFlight、App Store Connect、公证与 GitHub Release |
| [docs/mitm.md](docs/mitm.md) | MITM YAML 语法、独立模块、JavaScript 接口、限制与日志排查 |
| [docs/examples/](docs/examples/) | YouTube、知乎、模块面板、富通知与 JavaScript 回显验证示例 |
| [sample-profile.yaml](sample-profile.yaml) | 带逐行注释的最小可用 mihomo 配置 |
| [CHANGELOG.md](CHANGELOG.md) | 版本变更记录与「未发布」草稿 |
| [site/DEPLOY.md](site/DEPLOY.md) | 静态文档站本地预览与 GitHub Pages 部署 |
| [AGENTS.md](AGENTS.md) | 仓库协作约定与提交前检查 |

---

<div align="center">
  <sub><a href="LICENSE">MIT License</a> © 2026 Miyamizu Mitsuha · <a href="https://github.com/MMitsuha/proxycat/issues">反馈问题</a></sub>
</div>
