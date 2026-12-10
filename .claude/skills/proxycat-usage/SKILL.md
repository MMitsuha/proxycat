---
name: proxycat-usage
description: ProxyCat（mihomo 的原生 iOS / macOS 客户端）的完整使用指南：添加配置、订阅与自动更新、多选合并、连接 VPN、仪表盘、代理组与提供者、节点管理与分享链接、连接列表、实时日志与 MITM 日志、已保存日志、自动连接、统计、iCloud 备份、设置页结构、MITM 证书与改写、脚本任务、网页配置编辑器、iOS 控制中心 / 小组件 / 回环、macOS 菜单栏。Use when the user asks how to use or operate the ProxyCat app — importing profiles, subscriptions, merging, connecting, dashboard, proxies, nodes, connections, logs, MITM, script jobs, web editor, widgets, menu bar, settings.
---

# ProxyCat 程序使用（自足指南）

本 skill 自足：回答「ProxyCat 怎么用」所需的全部事实都写在这里，不依赖仓库其他文件。需要核对实现细节时看文末「代码入口」。

## 概览

- ProxyCat 是 [mihomo](https://github.com/MetaCubeX/mihomo) 的原生客户端：SwiftUI 界面 + 系统 Packet Tunnel VPN 扩展 + 内置 mihomo 内核（gomobile 打包的 XCFramework）。
- 平台：iOS 17+ / macOS 14+。两端共享同一套内核、配置格式与界面代码。
- 界面语言：English、简体中文、日本語、Русский、العربية（阿拉伯语为从右到左排版）。用户可能用任一语言提问，回答时用应用内对应的界面名称。
- 分发：TestFlight 公测（https://testflight.apple.com/join/rC17t4nQ），或自行编译（README「编译」一节）。

## 安装与首次启动

- TestFlight：加入公测后按提示安装。
- 自行编译：`python3 build.py sim`（iOS 模拟器）、`python3 build.py macos --adhoc --run`（macOS 预览）、`python3 build.py build --team <id>`（真机）。
- 首次安装自动创建一份「默认」配置，内容来自内置模板（`BundledAssets/default-profile.yaml`）：`mode: rule`、`mixed-port: 7890`、tun/dns 段、一个只含 `DIRECT` 的 select 代理组、两条规则。没有远程节点时全部流量走 DIRECT，但配置仍然有效可连接。

## 配置管理

### 导入方式（「配置」标签页，四种）

1. 「文件」或系统共享菜单导入 `.yaml` / `.yml` 文件。
2. 订阅链接下载；下拉列表可对每条订阅逐条刷新。
3. 粘贴 YAML 内容导入。
4. 新建空白配置，用内置编辑器编写。

导入和保存前统一由 mihomo 校验（见「校验与覆盖」）。

### 订阅与自动更新

- 通过 URL 导入 YAML 时可选择是否允许自动更新；之后也可在配置菜单中调整或立即更新。
- 设置中开启后，应用处于前台时会更新「距上次保存已满 24 小时」的订阅。
- 通过 YAML 编辑器、节点管理、MITM 编辑器或网页编辑器修改过远程（订阅）配置后，下次更新会覆盖本地修改——应用会提前提醒。

### 多选合并

配置页点「选择」进入多选模式，勾选两个及以上配置后点「合并」，生成一个新的本地配置，原有配置不变。合并内容：节点、代理分组、代理提供者、MITM（域名、端口、重写规则与拦截开关）和分流规则。同名条目保留先出现者；同名代理分组的成员列表取并集；任一所选配置启用 MITM 拦截时，合并结果保持启用。合并结果同样先经 mihomo 校验再保存，校验失败不写入。

### 其他操作

- 分享：把配置（YAML 文件）通过系统分享面板导出。
- 重命名、删除：配置菜单中操作；删除当前激活配置后回退到剩余配置。
- 配置即标准 mihomo YAML，可参考仓库根目录 `sample-profile.yaml` 的逐行注释。

## 连接

### 连接

在「配置」页选中一份配置，回到「仪表盘」点连接。首次连接时系统请求添加 VPN 配置，允许即可。连接后仪表盘实时刷新速率、累计流量、活动连接与内存占用。

### 断开

- 应用内再次点按连接按钮。
- iOS 18+：控制中心的「ProxyCat VPN」控件。
- macOS：菜单栏图标。

### iOS 主屏幕小组件（iOS 18+）

小、中、大三种尺寸，显示当前配置、VPN 状态、上下行实时速率、活跃连接数与今日流量，可一键连接或断开。点按后小组件立即进入对应的连接中状态，失败时回滚到真实状态。VPN 状态跟随隧道实际运行状态，应用被挂起或终止后依然准确；速率与连接数是应用最近发布的数值，长时间未刷新自动置灰。

### macOS 菜单栏

标准状态栏尺寸；连接后图标变为加粗猫脸。点开可查看当前配置、VPN 状态、上下行速率、虚拟 IPv4 地址和活跃连接数，也可直接连接或断开、打开主窗口与设置、退出应用。

## App 运行时覆盖的配置项（重要）

iOS 和 macOS 启动 VPN 或由 App 重载当前配置时，会在内存中覆盖下列字段。**编辑器和导出的 YAML 仍保留原值**；mihomo Web 控制器直接重载配置是独立入口，不受这些覆盖影响。用户问「YAML 写了 X 为什么不生效」时先对照本表。

| 字段 | App 使用的值 |
|---|---|
| `log-level` | 取「日志」页选择的级别（`debug` / `info` / `warning` / `error` / `silent`），默认 `warning`。订阅写 `debug` 也只记录警告与错误。连接期间调整立即生效。 |
| `dns.enable`、`dns.enhanced-mode` | 固定为 `true` 和 `redir-host`。YAML 写 `fake-ip` 时查询仍返回真实 IP；上游仍由 `dns.nameserver` 等字段指定。 |
| `profile.store-selected`、`profile.store-fake-ip` | 均为 `true`，重载后可恢复手选节点。 |
| `geodata-loader` | `standard` 被替换为 `memconservative`，按需读取 GeoIP / GeoSite 数据。 |
| `tun.enable`、`tun.file-descriptor`、`tun.device` | `true`、本次 VPN 会话的 fd、空字符串。不要手写 `file-descriptor`。 |
| `tun.stack`、`tun.mtu` | `gvisor`、`1500`。 |
| `tun.recvmsgx`、`tun.processors-per-channel` | `false`、`1`。 |
| `tun.inet4-address`、`tun.inet6-address` | `198.18.0.1/16`、`fd00:7f::1/64`。IPv4 地址是内核运行时字段，YAML 只接受 IPv6 隧道地址输入。 |
| `tun.auto-route`、`tun.auto-detect-interface`、`tun.auto-redirect`、`tun.strict-route` | 均为 `false`（系统安装 IPv4/IPv6 默认路由，使用隧道内 DNS `198.18.0.2` / `fd00:7f::2`）。 |
| 顶层 `interface-name`、`routing-mark` | 空字符串、`0`。 |
| `tun.route-address`、`route-address-set`、`route-exclude-address`、`route-exclude-address-set` 及 inet4/inet6 变体 | 全部清空。 |

进入隧道后，`tun.dns-hijack` 仍按 YAML 匹配 DNS 请求，`rules` 仍决定连接出口。

**Web 控制器。**「设置 → Web UI → 停用 Web 控制器」默认开启。连接期间切换开关会触发重载。停用（默认）时：`external-controller-unix` 为 App Group 共享目录下的 `controller.sock`（供原生界面使用），`secret` 与 `external-controller`、`external-ui` 均为空。允许时：`external-controller` 为 `127.0.0.1:9090`、`external-ui` 为 `ui`、CORS 仅限 `http://127.0.0.1:*` 等本机来源、`allow-private-network: false`；`external-controller-tls` / `-pipe` 保留 YAML 解析值。

**校验时的特殊处理。** App 将 `geodata-loader: standard` 改作 `memconservative` 解析；校验期间临时使用 `profile.store-fake-ip: false`，让 fake-IP 地址池只占内存。YAML 选择 `fake-ip` 时其参数仍须通过校验，连接时才切换到 `redir-host`。

## 仪表盘

- 连接状态、实时速率、累计流量、活动连接数、扩展内存预算。
- 底部延迟测试卡片：定期测量 Bilibili、抖音、Google 与 Cloudflare，圆点保留最近 12 次结果；点卡片右上角按钮立即重测。「设置 → 通用 → 网站延迟测试」开关（默认开启）控制卡片显示与测量。
- 活动连接数可点按进入连接列表。
- 「Open Web UI」按钮打开 mihomo 控制面板，需先在设置中放开 Web 控制器（默认停用）。

## 代理页

- 顶部在「代理组」与「提供者」两个标签间切换。
- 菜单中可调整排序、卡片 / 列表布局、隐藏不可用节点、批量测速。
- 「设置 → 通用 → 自动测速」开关（默认开启）：开启时 mihomo 在启动后及配置设定的间隔自动测试节点延迟；关闭后只在「代理」页手动测速，节点连接失败后的恢复测速不受影响。已连接时切换立即生效。
- 提供者标签支持一键全部更新（触发 provider 重新下载）。

## 节点管理

- 入口：「配置」页长按或左滑一份配置，选择「节点管理」（macOS 使用行尾的操作菜单）。
- 列表显示本地节点的协议与服务器。
- 添加节点：复制分享链接（`ss://`、`vmess://`、`vless://`、`trojan://` 等）后点「+」进入添加节点页，再点「粘贴」即可解析并填充表单。支持 Shadowrocket 形式的 VLESS 分享链接（authority 为 `base64([cipher:]UUID@host:port)`，兼容 `vless\://` 写法，`remarks`、`peer`、`tls`、`xtls` 归一化为标准 VLESS 字段）。也可选择协议手动新建。
- 添加节点页分「节点」与「连接参数」两段：节点名与加入分组在上，协议与选项在下，粘贴按钮在区块内。
- 编辑节点可增删 `sni`、`network`、`ws-opts` 等选项；保存时校验并写回该配置的 YAML。
- 内核支持的协议（节点编辑器 schema 来自 `libmihomo/proxy_schema.go`）：anytls、direct、dns、easytier、gost-relay、http、hysteria、hysteria2、masque、mieru、openvpn、reject、rematch、shadowquic、snell、socks5、ss、ssh、ssr、sudoku、tailscale、trojan、trusttunnel、tuic、vless、vmess、wireguard、zerotier。

## 连接列表

轻点仪表盘上的活动连接数进入。支持搜索、排序、单条关闭或全部关闭；点开单条连接可查看路由和命中的规则。

## 日志

### 实时日志

- 「录制门槛」决定内核记录哪些消息；工具栏下方的级别 chips（Debug / Info / Warning / Error）决定列表显示其中哪些级别，低于门槛的级别自动置灰。全部隐藏时可一键恢复显示。
- 所选级别同时控制实时日志和会话文件，默认只记录警告与错误。
- 向上翻阅旧日志时列表不被新日志拉回底部；右下角悬浮按钮显示新增条数，点按即回到最新并恢复跟随；清空日志后自动恢复跟随。
- 支持搜索高亮、暂停、复制与分享：操作菜单的「分享」把当前可见行按与「全部复制」相同的格式导出为临时文件。
- 搜索 `[MITM]` 查看连接与规则事件；搜索动作名（如 `response-js-binary`）跟踪脚本执行。

### MITM 日志

「日志 → MITM Logs」独立页面：查看命中规则、执行结果、耗时，以及改写前后的 HTTP 头部与正文预览。本机保留最近 100 条，断开 VPN 后仍可搜索和清空（垃圾桶按钮）。单条详情：每侧最多显示 16 KiB 解码文本或 256 字节十六进制（二进制正文）；常见凭据头部与敏感 URL 查询参数被遮蔽；reject / redirect 条目显示进入的请求与本地生成的响应。突发时队列写满保留较新记录。

### 已保存日志

「已保存日志」按会话时间列出历史会话（`mihomo-*.log`），正在写入的会话带 LIVE 标记。保留策略在「设置 → 数据与存储」中配置。

## 自动连接

设置中按 Wi-Fi（SSID）、蜂窝网络或默认动作配置连接行为。属于「设置 → 通用」段。

## 统计与备份

- 统计页（iOS）展示 7 / 14 / 30 天流量，在「设置 → 数据与存储」段。
- iCloud 备份同步配置与偏好；日志、缓存和 MITM 私钥不上传。

## 设置页结构

按用途分组（各设置项默认取值见对应条目）：

- **通用**：自动连接、网站延迟测试、自动测速、显示配置提示（配置页随机提示，19 条中随机一条，涵盖 YAML 配置、节点与订阅管理、代理测速、连接排查、自动连接、日志筛选和流量统计，示例可复制）、外观（系统调色盘自定义主题色，或恢复默认；选择即时生效，重启保留）。
- **Web UI**：网页配置编辑器开关、停用 Web 控制器（默认开启）。
- **数据与存储**：iCloud 备份、存储、日志保留策略、统计（iOS）。
- **高级**：MITM 证书、脚本任务、iOS TCP 回环（`10.7.0.1`，默认关闭，VPN 重连后生效）、iOS「仅回环模式」（隧道只转发 `10.7.0.1`，默认路由・IPv6・DNS 留给系统，开启时一并启用上一项，VPN 重连后生效）、iOS 状态栏「隐藏 VPN 图标」（把 `0.0.0.0/31` 与 `::/127` 排除在隧道路由外；依赖系统特性，个别 iOS 版本可能不生效，默认关闭）、高级诊断。

## HTTPS 改写（MITM）

MITM 默认停用，只对活动配置生效，且需要同时满足：`mitm.enable: true`，且被拦截的 TCP 目标端口列在 `mitm.ports` 中。配置了 `mitm.domain` 时还会先按 TLS SNI 或 HTTP Host 预过滤；`domain` 为空则只按端口匹配。UDP、MITM 上游内层连接、未列出端口的流量绕过 MITM。

### 证书安装

iOS：
1. ProxyCat「设置 → MITM 证书」，点「Install Certificate」生成并下载 `mitm_ca.crt`。
2. iOS「设置 → 通用 → VPN 与设备管理」安装描述文件。
3. iOS「设置 → 通用 → 关于本机 → 证书信任设置」开启完全信任。
4. 回到 ProxyCat 点「Refresh Status」确认信任状态。

macOS：
1. 「设置 → MITM 证书」点「Install Certificate」，`mitm_ca.crt` 在钥匙串访问中打开。
2. 把证书信任设为「始终信任」。
3. 回到 ProxyCat 点「Refresh Status」。

证书文件在 App Group 工作目录：`Working/mitm_ca.crt` 与 `Working/mitm_ca.key`。私钥仅保存在本机，勿导出或提交。删除证书或私钥后，下次「Install Certificate」会生成新的本地根 CA，应把设备上旧的根 CA 移除。

### 配置编辑（iOS 为例）

配置列表右滑目标配置点 **MITM**。第一段显示配置开关与本地证书信任状态。「Domain Filter」每行粘贴一个域名表达式；「Ports」粘贴逗号、空格或换行分隔的列表。「Reorder」拖动规则调整其在请求或响应阶段内的优先级。点规则可编辑作者、说明或停用；停用的规则保留在列表原位，重新启用后按原顺序匹配。规则编辑器用 mihomo 检查 URL 与替换匹配模式；保存时更新字段并校验完整配置。使用额外规则字段、共享 YAML 锚点等表单无法安全改写的语法时，改用该配置的 YAML 编辑器。macOS 从配置行尾操作菜单进入。保存后立即生效。

### 规则模型

- 规则按 URL 正则匹配（域名分隔点写成 `\.`）。**请求和响应阶段各执行第一条命中的启用规则**——专用规则放在通用规则之前。
- `enabled` 省略即启用；`enabled: false` 跳过但保留原位。
- `author`、`description` 为可选备注，显示在规则列表和编辑器中。
- 动作分请求侧（`reject`、`reject-200`、`reject-img`、`reject-dict`、`reject-array`、`302`、`307`、`request-header`、`request-body`、`request-js`、`request-js-binary`）与响应侧（`response-header`、`response-body`、`response-js`、`response-js-binary`）。细节与 YAML 写法见 `proxycat-config` skill。

### 脚本任务

「设置 → 脚本任务」列出活动配置中已启用的任务（`mitm.jobs`）。选择任务、可输入标签（`event.input`），点「运行脚本」查看结果。同页可允许系统通知。任务通过 `run(event, done)` 接收输入，直接返回字符串或调用一次 `done(text)`。五个字段的 `cron` 以设备本地时间触发；只有活动隧道运行时执行调度，新连接从下一个计划时间开始。详细 API 见 `proxycat-config` skill。

## 网页配置编辑器

「设置 → Web UI → 网页配置编辑器」启用开关。默认端口 `8787`，可改为 `1024...65535`。设备与电脑连接同一网络，电脑浏览器打开页面显示的地址。

- 点 **Copy Link** 复制带令牌的登录链接，或点 **Copy Token** 后手动输入令牌。
- 服务只在应用处于前台时运行；首次使用需允许「本地网络」权限。
- 与仪表盘的 **Open Web UI**（mihomo 控制面板）不同，只用于编辑本机配置。
- 局域网明文 HTTP，建议只在可信网络下开启。

## 触感反馈

在支持触感的设备上，点按 VPN、手动测速、切换配置或代理节点，以及导入和保存配置时提供系统触感反馈。

## 注意事项

- MITM 根证书私钥仅保存在本机，请勿导出或提交到仓库。
- 网页配置编辑器为局域网明文 HTTP。
- iOS 模拟器环境无法建立 VPN 隧道（演示/截图时呈现断连状态）。
- 订阅配置被本地编辑后，下次自动更新会覆盖本地修改（应用会提醒）。

## 代码入口（核对细节用）

- 配置存储与默认模板：`Library/Stores/ProfileStore.swift`、`BundledAssets/default-profile.yaml`、`sample-profile.yaml`。
- 网页编辑器：`Library/Services/WebConfigServer.swift`、`Library/Services/WebConfigRouter.swift`、`ApplicationLibrary/Settings/WebEditorSettingsView.swift`。
- 节点编辑器与分享链接：`ApplicationLibrary/Profiles/ProxyNodeEditorView.swift`、`libmihomo/proxy_editor.go`、`libmihomo/proxy_schema.go`。
- MITM 编辑与校验：`libmihomo/mitm_editor.go`、`libmihomo/mitm_pattern.go`、`docs/mitm.md`。
- 脚本任务：`libmihomo/command_script_jobs.go`、`docs/examples/javascript.md`、`docs/examples/js-jobs.yaml`。
- 配置合并：`libmihomo/merge_profiles.go`。
- 校验：`libmihomo/binding.go` 的 `Validate`。
- 面向用户的英文文档：`docs/mitm.md`、`README.md`「用法」一节。