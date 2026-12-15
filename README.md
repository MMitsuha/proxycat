<p align="center">
  <img src="assets/app-icon.png" width="160" alt="ProxyCat app icon">
</p>

# ProxyCat

[mihomo](https://github.com/MetaCubeX/mihomo) 的原生 iOS / macOS 客户端。应用使用 SwiftUI 编写，通过系统 VPN 扩展运行 mihomo 内核，配置与节点管理、日志、统计和 HTTPS 改写都在应用内完成。

[![TestFlight 公测](https://img.shields.io/badge/TestFlight-公测-0071E3?logo=apple&logoColor=white)](https://testflight.apple.com/join/rC17t4nQ) [![Telegram 群组](https://img.shields.io/badge/Telegram-群组-26A5E4?logo=telegram&logoColor=white)](https://t.me/+DkPSLsB8l6U0ZTU1) [![License](https://img.shields.io/github/license/MMitsuha/proxycat?label=License)](LICENSE)

**iOS 17+ · macOS 14+**

## 目录

- [简介](#简介)
- [用法](#用法)
  - [安装](#安装)
  - [添加配置](#添加配置)
  - [连接](#连接)
  - [App 会覆盖哪些配置项](#app-会覆盖哪些配置项)
  - [日常功能](#日常功能)
  - [HTTPS 改写](#https-改写)
  - [第三方模块实测](#第三方模块实测)
  - [模块性能基准](#模块性能基准)
  - [网页编辑配置](#网页编辑配置)
  - [注意事项](#注意事项)
- [编译](#编译)
  - [环境要求](#环境要求)
  - [准备工具链](#准备工具链)
  - [首次构建](#首次构建)
  - [常用命令](#常用命令)
  - [模拟器、真机与 macOS](#模拟器真机与-macos)
  - [测试](#测试)
  - [版本号](#版本号)
  - [常见问题](#常见问题)
- [截图](#截图)

## 简介

ProxyCat 直接使用 mihomo 的配置格式，常见的订阅链接、规则集和代理协议都可以原样导入。应用本体与系统 VPN 扩展由同一份代码构建，两端共享同一套内核与配置格式。

主要功能：

- **配置管理**：本地 YAML、订阅链接、粘贴导入、分享与重命名，保存前统一由 mihomo 校验。
- **节点管理**：按配置管理本地节点，支持分享链接导入、结构化编辑协议字段与选项，保存前校验后写回 YAML。
- **仪表盘**：连接状态、实时速率、累计流量、活动连接、网站延迟历史与扩展内存预算。
- **代理与连接**：代理组与提供者两个标签，支持筛选、排序、卡片 / 列表布局和批量测速；连接列表支持搜索、排序和关闭，详情显示路由与命中的规则。
- **日志**：实时日志支持录制门槛与显示级别过滤、搜索高亮、暂停、复制与分享；向上翻阅旧日志时新日志不会把列表拉回底部，悬浮按钮显示新增条数；历史会话按时间保存并支持保留策略。
- **HTTPS 改写（MITM）**：每份配置独立编辑域名、端口、ECH 策略与重写规则，支持在请求 / 响应阶段运行 JavaScript，内置根证书安装与信任检测。
- **网页配置**：在同一局域网内用电脑浏览器编辑 YAML，令牌保护，保存即校验。
- **自动化与统计**：按 Wi-Fi、蜂窝网络或默认动作自动连接，7 / 14 / 30 天流量统计，iCloud 备份。
- **多语言**：English、简体中文、日本語、Русский、العربية。
- **系统集成**：iOS 18+ 控制中心 VPN 开关；iOS 支持通过 YAML 配置 TCP 回环和隧道路由；macOS 提供菜单栏控制与独立设置窗口。

## 用法

### 安装

- **TestFlight**：加入[公测](https://testflight.apple.com/join/rC17t4nQ)，按提示安装。
- **自行编译**：参考[编译](#编译)一节，用 Xcode 安装到自己的设备。

### 添加配置

打开「配置」标签页，任选一种方式导入：

1. 通过「文件」或系统共享菜单导入 `.yaml` / `.yml`；
2. 从订阅链接下载，下拉列表可逐条刷新；
3. 粘贴 YAML 内容，或新建后在内置编辑器中编写。

首次安装会自动创建一份「默认」配置，内容取自内置模板。配置即标准 mihomo YAML，可参考 [sample-profile.yaml](sample-profile.yaml)。

### iOS 本机 TCP 回环（SideStore）

**仅使用 SideStore** 时，在「配置」页点「＋ → 新建或粘贴 YAML」，用下面的完整配置替换编辑器内容，保存并选中它，再连接 VPN。iOS 只将 `10.7.0.1/32` 送入隧道，SideStore 可以通过这个地址访问本机配对服务。其他流量和 DNS 继续由系统处理。

```yaml
proxycat-ios-route-mode: profile
tun:
  route-address: [10.7.0.1/32]
  loopback-address: [10.7.0.1]
rules:
  - MATCH,DIRECT
```

**同时使用日常代理和 SideStore** 时，把下面的顶层字段和回环地址合并到日常代理配置中。如果已有 `tun` 段，在其中补上 `loopback-address` 即可。

```yaml
proxycat-ios-route-mode: full
tun:
  loopback-address: [10.7.0.1]
```

`route-address` 选择进入隧道的 IPv4 或 IPv6 网段，`loopback-address` 选择回到本机的 TCP 目标。旧版已启用的回环设置会继续用于未指定模式的配置。要在某份配置中停用旧回环，显式设置 `full` 并移除对应的回环地址。更改路由或回环地址后需重新连接 VPN。

### 连接

在「配置」页选中一份配置，回到「仪表盘」点连接。首次连接时系统会请求添加 VPN 配置，允许即可。连接后，速率、累计流量、活动连接和内存占用会实时刷新。

断开方式：

- 在应用内再次点按连接按钮；
- iOS 18+ 使用控制中心里的「ProxyCat VPN」控件；
- macOS 使用菜单栏图标。

### App 会覆盖哪些配置项

iOS 和 macOS 启动 VPN 或由 App 重载当前配置时，会在内存中覆盖下列字段。编辑器和导出的 YAML 仍保留原值。通过 mihomo Web 控制器直接重载配置是独立的入口。

| 日志、DNS 与配置状态 | App 使用的值 |
|---|---|
| `log-level` | 取「日志」页选择的 `debug`、`info`、`warning`、`error` 或 `silent`。默认 `warning`，即使订阅写了 `debug`，实时日志和会话文件也只记录警告与错误。连接期间调整会立即生效。 |
| `dns.enable`、`dns.enhanced-mode` | 分别固定为 `true` 和 `redir-host`。即使 YAML 写了 `fake-ip`，查询也返回真实 IP。上游仍由 `dns.nameserver` 等字段指定。 |
| `profile.store-selected`、`profile.store-fake-ip` | 均为 `true`。重载后可恢复手选节点。运行时使用 `redir-host`，不会创建 fake-IP 地址池。 |
| `geodata-loader` | 仅将 `standard` 替换为 `memconservative`，按需读取 GeoIP / GeoSite 数据。 |

**Web 控制器。** 「设置 → Web UI → 停用 Web 控制器」默认开启。连接期间切换开关会触发重载。

| 字段 | 停用 Web 控制器（默认） | 允许 Web 控制器 |
|---|---|---|
| `external-controller-unix` | App Group 共享目录下的 `controller.sock`，供原生界面使用 | 同左 |
| `secret` | 空字符串 | 空字符串 |
| `external-controller` | 空字符串 | `127.0.0.1:9090` |
| `external-ui` | 空字符串 | `ui` |
| `external-controller-tls`、`external-controller-pipe` | 空字符串 | 保留 YAML 解析值 |
| `external-controller-cors.allow-origins` | 保留 YAML 解析值 | 仅 `http://127.0.0.1:*`、`http://[::1]:*`、`http://localhost:*` |
| `external-controller-cors.allow-private-network` | 保留 YAML 解析值 | `false` |

**系统隧道与路由。** 扩展取得系统分配的 utun 文件描述符后，使用以下值接管隧道。全隧道模式下，系统安装 IPv4 和 IPv6 默认路由，并使用隧道内的 DNS 地址 `198.18.0.2` 和 `fd00:7f::2`。进入隧道后，`tun.dns-hijack` 仍按 YAML 匹配 DNS 请求，`rules` 仍决定连接的出口。

| 字段 | App 使用的值 |
|---|---|
| `tun.enable`、`tun.file-descriptor`、`tun.device` | 分别为 `true`、本次 VPN 会话的文件描述符、空字符串。 |
| `tun.stack`、`tun.mtu` | 分别为 `gvisor`、`1500` 字节。 |
| `tun.recvmsgx`、`tun.processors-per-channel` | 分别为 `false`、`1`。 |
| `tun.inet4-address`、`tun.inet6-address` | 全隧道使用 `198.18.0.1/16` 和 `fd00:7f::1/64`。iOS 的 `profile` 模式仅配置有路由的地址族，使用 `/32` 或 `/128`。IPv4 地址是内核运行时字段，当前 YAML 只接受 IPv6 隧道地址输入。 |
| `tun.auto-route`、`tun.auto-detect-interface`、`tun.auto-redirect`、`tun.strict-route` | 均为 `false`。 |
| 顶层 `interface-name`、`routing-mark` | 分别为空字符串、`0`。 |
| `tun.route-address`、`tun.route-address-set`、`tun.route-exclude-address`、`tun.route-exclude-address-set` | iOS 的 `profile` 模式使用 `tun.route-address` 安装系统路由，仅支持显式包含的 CIDR。随后清空内核的路由字段。 |
| `tun.inet4-route-address`、`tun.inet6-route-address`、`tun.inet4-route-exclude-address`、`tun.inet6-route-exclude-address` | 全部清空。 |

**导入和保存时的校验。** App 同样将 `geodata-loader: standard` 改作 `memconservative` 解析。校验期间临时使用 `profile.store-fake-ip: false`，让 fake-IP 地址池只占用内存。若 YAML 选择了 `fake-ip`，其参数仍须通过校验，连接时才切换到 `redir-host`。

### 日常功能

- **延迟**：仪表盘底部的延迟测试会定期测量 Bilibili、抖音、Google 与 Cloudflare，并用圆点保留最近 12 次结果；点卡片右上角的按钮可立即重测。
- **代理**：在「代理」页切换代理组与节点。顶部可在「代理组」与「提供者」两个标签间切换，菜单中可调整排序、卡片 / 列表布局、隐藏不可用节点并批量测速；提供者支持一键全部更新。
- **节点**：在「配置」页长按或左滑一份配置，选择「节点管理」（macOS 使用行尾的操作菜单）。列表显示本地节点的协议与服务器。复制分享链接后，点「+」进入添加节点页，再点「粘贴」即可解析并填充表单。也可以选择协议手动新建。编辑节点时可增删 `sni`、`network`、`ws-opts` 等选项，保存后会校验并写回该配置。
- **连接**：轻点仪表盘上的活动连接数进入列表，可搜索、排序、单条关闭或全部关闭；点开单条连接可查看路由和命中的规则。
- **日志**：在「日志」页实时查看并筛选：录制门槛决定内核记录哪些消息，工具栏下方的级别 chips 决定列表显示其中哪些级别，低于门槛的级别自动置灰。向上翻阅旧日志时列表不再被新日志拉回底部，右下角悬浮按钮显示新增条数，点按即回到最新并恢复跟随；操作菜单支持全部复制、分享与清空。历史日志在「已保存日志」中按会话时间列出，正在写入的会话带 LIVE 标记。
- **自动连接**：在设置中按 Wi-Fi（SSID）、蜂窝网络或默认动作配置。
- **统计与备份**：设置中的统计页展示 7 / 14 / 30 天流量；iCloud 备份会同步配置与偏好，日志、缓存和 MITM 私钥不会上传。

### HTTPS 改写

1. 打开 设置 → MITM 证书，生成并安装本地根证书；
2. iOS 依次到 设置 → 通用 → VPN 与设备管理 安装描述文件，再到 设置 → 通用 → 关于本机 → 证书信任设置 开启完全信任；macOS 在钥匙串访问中打开生成的证书，把信任设为「始终信任」；
3. 在配置列表右滑目标配置并进入 MITM，编辑域名、端口、ECH 策略与重写规则，保存后立即生效。

重写规则按 URL 正则匹配，请求和响应阶段各执行第一条命中的规则。除了拒绝、重定向和文本替换，还可以编写内联 JavaScript。请求脚本可改路径、方法、请求头和文本正文。响应脚本可读取已转发请求的信息，修改响应头、状态码和正文。

处理 protobuf 或 `application/octet-stream` 时，在规则编辑器中选择「用 JavaScript 修改二进制响应」（YAML 动作 `response-js-binary`）。在 `rewrite(response)` 中读写 `response.bodyBytes`（`Uint8Array`），通过 `response.request.headers` 读取请求头。相同源码的脚本可通过 `storage` 在本机保存字符串，供后续请求读取。

每条脚本源码最多 **256 KiB**，单次执行限时 250 ms、堆上限 16 MiB。传输、解码和写回的正文各限 1 MiB。

YouTube 示例只处理 `youtubei.googleapis.com` 的 HTTPS 响应。活动配置尚无 `mitm` 时，可复制整个示例。已有 `mitm` 时，启用 MITM，在原有端口中保留或加入 443，并将示例的 `response-js-binary` 规则放在可能匹配同一 URL 的通用响应规则之前。仅当 `mitm.domain` 已限定域名时才需补入该主机。空列表或省略该字段已覆盖所有域名。[YouTube 原生响应示例](docs/examples/youtube-response.yaml) · [脚本接口与验证步骤](docs/mitm.md)

### 第三方模块实测

在「配置 → 模块」中可从文件、文本或 HTTPS 链接导入模块。启用的模块跨配置生效，不改写订阅原文。导入后请先检查解析警告和脚本所需的权限。

2026-12-14，从 11 个公开仓库选取 90 份固定版本的模块。默认权限下，修复兼容问题后，**可加载的模块从 74 份（82.2%）增加到 88 份（97.8%）**。其中 66 份没有解析警告，22 份带有警告，部分规则可能被跳过。

| 格式 | 样本数 | 首轮可加载 | 复测可加载 | 其中有警告 | 请求回放通过 / 总数 |
|---|---:|---:|---:|---:|---:|
| Surge | 18 | 15 | 18 | 6 | 11 / 11 |
| Loon | 21 | 16 | 21 | 7 | 14 / 14 |
| Quantumult X | 32 | 27 | 31 | 4 | 12 / 12 |
| Stash | 19 | 16 | 18 | 5 | 15 / 16 |
| **合计** | **90** | **74** | **88** | **22** | **52 / 53** |

**可加载不代表每条规则都生效。** 从中选取 45 份模块，用模拟请求和响应检查匹配、状态码、跳转地址或正文，53 个用例中有 52 个通过（98.1%）。测试未使用真实账号或真机 VPN 流量，结果只适用于本批样本。

35 份依赖资源中有 34 份下载成功。Quantumult X 的 AdvertisingScript 引用的脚本返回 404；Stash 的 36 氪样本只有主机声明，没有可执行规则。这两份未能加载。唯一未通过的回放来自 KFC 的 Stash 模块，修正副本中的正则转义后通过，统计仍按原样本计算。

[查看逐项结果、样本源码与回放记录](docs/module-compatibility-2026-12-14.md) · [模块参数与脚本接口](docs/mitm.md#independent-modules)

### 模块性能基准

2026-12-15 在 Apple M3 Pro（18 GiB 内存、macOS 27.2.1、Go 1.26.3、arm64）上离线测试。每项使用 `-cpu=1` 跑 5 轮，取各轮单次操作均值的中位数。以下是 Go 内核的处理成本，不含网络、TLS 握手或界面渲染，不能直接当作 iPhone 上的 VPN 延迟。

**模块加载。** 将上次实测可加载的 88 份模块和缓存资源放入同一份清单（2.36 MiB），从读文件到解析清单、编译规则和任务，整批耗时 **428.43 ms**。每批 Go 堆累计分配 396.45 MiB，这是处理过程中分配的总量，不是峰值或常驻内存。

**单模块预览。** 用五种格式分别表示相同的 100 条 URL 拒绝规则，测量从接收模块 JSON 到返回预览结果的耗时。格式指输入语法，均由 ProxyCat 执行。

| 输入格式 | 单次预览 | Go 堆分配 / 次 |
|---|---:|---:|
| ProxyCat | 0.639 ms | 750.9 KiB |
| Surge | 1.160 ms | 1483.9 KiB |
| Loon | 1.116 ms | 1476.9 KiB |
| Quantumult X | 1.204 ms | 1503.3 KiB |
| Stash | 1.201 ms | 1540.6 KiB |

**URL 匹配。** 对已编译的规则按顺序查找，不执行改写。首条命中耗时接近；末条命中或未命中时，规则数从 100 增至 1,000，耗时约增至 10 倍。在不改变匹配优先级的前提下，可将高频规则放在前面。

| 规则数 | 首条命中 | 末条命中 | 未命中 |
|---|---:|---:|---:|
| 100 | 0.59 µs | 10.41 µs | 9.87 µs |
| 1000 | 0.57 µs | 100.00 µs | 101.61 µs |

**响应正文改写。** 对同一份 4 KiB 未压缩 JSON，将 `enabled` 从 `false` 改成 `true`，校验三种方式的输出一致。规则已预编译；JavaScript 包含每次调用时创建和销毁运行环境的开销。

| 改写方式 | 单次耗时 | Go 堆分配 / 次 |
|---|---:|---:|
| 正则替换 | 31.46 µs | 47.3 KiB |
| jq | 27.06 µs | 36.1 KiB |
| JavaScript | 4427.40 µs | 2797.4 KiB |

在仓库根目录运行以下命令复测。默认只跑固定样例；如需测试自有模块清单，先将 `PROXYCAT_BENCH_CATALOG` 设为已缓存依赖的 `modules.json` 绝对路径。[查看五轮原始数据](docs/module-benchmark-2026-12-15.txt)

```bash
go -C libmihomo test -run '^$' -bench '^BenchmarkModule' -benchmem -cpu=1 -benchtime=1s -count=5 .
go -C mihomo test -run '^$' -bench '^BenchmarkModule' -benchmem -cpu=1 -benchtime=1s -count=5 ./rewrite
```

### 网页编辑配置

进入 设置 → 网页配置编辑器，启用开关。默认端口 `8787`，可改为 `1024...65535` 之间的端口。让设备与电脑连接同一网络，在电脑浏览器打开页面显示的地址即可。

- 点 **Copy Link** 复制带令牌的登录链接，或点 **Copy Token** 后手动输入令牌。
- 服务只在应用处于前台时运行，首次使用需允许「本地网络」权限。
- 它与仪表盘的 **Open Web UI**（mihomo 的控制面板）不同，只用于编辑本机配置。

### 注意事项

- MITM 根证书私钥仅保存在本机，请勿导出或提交到仓库。
- 网页配置为局域网明文 HTTP，建议只在可信网络下开启。

## 编译

### 环境要求

| 依赖 | 说明 |
|---|---|
| macOS + Xcode 26 | 编译应用、VPN 扩展与 macOS 版 |
| [XcodeGen](https://github.com/yonaskolb/XcodeGen) | 由 `project.yml` 生成 Xcode 工程 |
| [Go](https://go.dev/) 1.26+ | 编译 mihomo 内核 |
| gomobile / gobind | 将 Go 内核打包为 XCFramework |
| Python 3.10+ | 运行 `build.py`，仅使用标准库 |

### 准备工具链

```bash
brew install xcodegen go
go install golang.org/x/mobile/cmd/gomobile@latest
go install golang.org/x/mobile/cmd/gobind@latest
gomobile init
```

克隆仓库（mihomo 以 submodule 形式存放）：

```bash
git clone --recurse-submodules https://github.com/MMitsuha/proxycat.git
cd proxycat
```

如果克隆时漏掉了 submodule，运行 `python3 build.py mihomo-init` 补齐。

### 首次构建

```bash
export XCODE_DEVELOPMENT_TEAM=ABCDE12345   # 你的 Apple Team ID
python3 build.py assets                    # 下载 GeoIP / GeoSite / 控制面板资源
python3 build.py all                       # 构建内核并生成 Xcode 工程
open ProxyCat.xcodeproj
```

`python3 build.py all` 会自动填入开发团队；没有设置 `XCODE_DEVELOPMENT_TEAM` 时工程不带签名团队，真机调试或 Archive 前需要设置，或在 Xcode 中临时选择 Team。

### 常用命令

| 命令 | 作用 |
|---|---|
| `python3 build.py all` | 初始化 submodule、构建 XCFramework、生成工程 |
| `python3 build.py libmihomo` | 只重建 `Frameworks/Libmihomo.xcframework` |
| `python3 build.py project` | 重新生成 `ProxyCat.xcodeproj` |
| `python3 build.py assets` | 下载 GeoIP / GeoSite / mmdb 与控制面板资源 |
| `python3 build.py sim` | 构建 iOS 模拟器版本（不签名） |
| `python3 build.py build --team <id>` | 构建真机版本（需要签名） |
| `python3 build.py macos --adhoc --run` | 构建并打开 macOS 预览版 |
| `python3 build.py macos --team <id> --run` | 构建并打开 macOS 开发版（VPN 可用） |
| `python3 build.py doctor` | 检查工具链、submodule 与生成产物 |
| `python3 build.py clean` | 清理生成产物 |

### 模拟器、真机与 macOS

- **模拟器**：`python3 build.py sim`，产物位于 `build/`。
- **真机**：`python3 build.py build --team ABCDE12345`。
- **macOS 预览**：`python3 build.py macos --adhoc --run`，只预览界面，VPN 按钮需要签名构建才可用。
- **macOS 开发版**：`python3 build.py macos --team ABCDE12345 --run`，为宿主和扩展配置开发描述文件、启用 Network Extension 与同一 App Group 后即可测试。

### 测试

```bash
python3 -m unittest discover -s tools/tests -t . -v   # 构建脚本测试
xcodebuild test -scheme Library                        # Swift 单元测试
```

### 版本号

版本号写在 `VERSION` 中，构建号由当前提交数自动递增。发布新版只需：

```bash
echo 1.0.0 > VERSION && python3 build.py project
```

### 常见问题

| 现象 | 处理 |
|---|---|
| `No such module 'Libmihomo'` | 先运行 `python3 build.py libmihomo` |
| 不确定缺什么依赖 | 运行 `python3 build.py doctor` 检查 |
| 真机或 Archive 提示没有签名团队 | 设置 `XCODE_DEVELOPMENT_TEAM` 后重新生成工程 |
| 首次运行缺少 GeoIP / 面板资源 | 运行 `python3 build.py assets` |

## 截图

截图使用简体中文界面；连接地址、节点与流量为示例数据。

| 仪表盘 | 配置 | 统计 | 设置 |
|:---:|:---:|:---:|:---:|
| <img src="assets/dashboard.png" width="200" alt="仪表盘"> | <img src="assets/profiles.png" width="200" alt="配置列表"> | <img src="assets/statistics.png" width="200" alt="统计"> | <img src="assets/settings.png" width="200" alt="设置"> |
| 状态 / 速率 / 内存 / 延迟测试 | 配置列表与激活标记 | 7 / 14 / 30 天流量 | 通用 / 外观 / 配置 / Web UI / 数据与存储 / 高级 |

| 导入配置 | 配置操作 | 节点管理 | 添加节点 |
|:---:|:---:|:---:|:---:|
| <img src="assets/profile-import.png" width="200" alt="配置导入菜单"> | <img src="assets/profile-actions.png" width="200" alt="配置操作菜单"> | <img src="assets/profile-nodes.png" width="200" alt="节点管理"> | <img src="assets/profile-node-import.png" width="200" alt="添加节点"> |
| 导入 YAML / 从 URL 下载 / 粘贴 YAML | 长按 / 菜单打开操作 | 本地节点 / 协议 / 服务器 | 分享链接导入 / 手动新建 |

| 编辑节点 | 配置编辑器 | MITM 配置 | 已保存日志 |
|:---:|:---:|:---:|:---:|
| <img src="assets/profile-node-editor.png" width="200" alt="编辑节点"> | <img src="assets/profile-editor.png" width="200" alt="配置编辑器"> | <img src="assets/mitm-config.png" width="200" alt="MITM 配置"> | <img src="assets/saved-logs.png" width="200" alt="已保存日志"> |
| 字段与协议选项 | YAML 编辑与校验 | 域名 / 端口 / 重写规则 | 会话日志 / 保留策略 |

| 模块列表 | 模块编辑 | 模块参数 | 脚本任务 |
|:---:|:---:|:---:|:---:|
| <img src="assets/modules.png" width="200" alt="模块列表"> | <img src="assets/module-editor.png" width="200" alt="模块编辑"> | <img src="assets/module-parameters.png" width="200" alt="模块参数"> | <img src="assets/script-jobs.png" width="200" alt="脚本任务"> |
| 模块启停与排序 | 模块源码与校验 | 参数与联网权限 | 任务列表与通知权限 |

| 自动连接 | MITM 证书 | 诊断 | MITM 日志 |
|:---:|:---:|:---:|:---:|
| <img src="assets/auto-connect.png" width="200" alt="自动连接"> | <img src="assets/mitm-certificate.png" width="200" alt="MITM 证书"> | <img src="assets/diagnostics.png" width="200" alt="诊断"> | <img src="assets/mitm-logs.png" width="200" alt="MITM 日志列表"> |
| SSID / 蜂窝 / 默认动作 | 本地根证书安装与信任 | 内核版本 / 构建标识 / 运行环境 | 改写命中后才有记录、执行结果与耗时 |

<p align="center">
  <img src="assets/web-editor.png" alt="网页配置编辑器" width="720">
</p>

<p align="center">网页配置编辑器（电脑浏览器）</p>

---

[MIT License](LICENSE) © 2026 Miyamizu Mitsuha
