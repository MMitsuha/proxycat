---
name: proxycat-config
description: ProxyCat 配置编写完整参考（meow-rs v0.34.1 YAML + 原生 Surge 模块）：最小配置模板、顶层字段、DNS、TUN 与 iOS 局部路由、proxies 16 种协议写法与分享链接、proxy-groups、proxy-providers、rule-providers、rules 全部规则类型与 AND/OR/NOT、hosts、原生 Surge 模块（[Rule] / [MITM] / [Header Rewrite]）、运行时覆盖与校验常见坑。Use when writing, editing, reviewing or debugging ProxyCat / meow-rs YAML profiles or native Surge modules (.sgmodule) — proxies, proxy-groups, rules, DNS, TUN, Surge MITM hostname scoping and header rewrites, subscriptions, validation.
---

# ProxyCat 配置编写（自足 meow-rs YAML 与原生 Surge 模块参考）

本 skill 自足：编写 ProxyCat 配置与原生 Surge 模块所需的全部事实都写在这里。字段清单与约束已对照仓库内固定的 `meow-rs` v0.34.1 子模块（`meow-rs/`，commit `5ace53975cb654b8d26b7359bbe7390cb2c7ef61`）与 Rust 封装层 `libmeow/` 核实。

## 基础事实

- 主配置使用 **YAML**，负责 `proxies`、`proxy-groups`、`proxy-providers`、`rule-providers`、`rules`、`sub-rules`、`dns`、`tun` 与 `hosts`。iOS 与 macOS 共用同一格式。
- **MITM 与模块不写在主配置 YAML 中**：HTTPS 改写和额外分流规则必须作为**原生 Surge 模块（`.sgmodule`）**在「配置 → 模块」或单份配置的「模块」中单独导入，保存在 `Meow/surge.json`，不会改写订阅 YAML。
- **主配置保留字段（明确拒绝）**：`mitm`、`surge-mitm`、`module`、`modules`、`surge-modules`、`script`、`ca-p12`、`ca-passphrase` —— 即使值为 `null`、空列表或关闭状态都会被拒绝（`Import HTTPS rules separately as Surge modules`）。同样拒绝在 YAML 中声明非空 `subscriptions`。
- 保存、导入与合并前统一由 `libmeow/`（`meow-config` 离线校验，严格模式 `strict: true`）校验；外部插件与脚本运行时关闭。
- **App 运行时覆盖**（`libmeow/src/profile.rs` 在启动 VPN 或重载配置时应用，编辑器与导出的 YAML 保留原文）：
  - `log-level` ← 「日志」页所选录制级别（默认 `warning`）。
  - `port`、`socks-port`、`tproxy-port`、`redir-port`、`mixed-port`、`listeners` ← 清空；`allow-lan` ← `false`（Packet Tunnel 扩展不开放订阅指定的入站代理端口）。
  - `interface-name`、`routing-mark` ← 清空（macOS 绑定真实物理出站网卡，iOS 由系统隧道管理）。
  - `external-controller*`、`external-ui*`、`secret` ← 清空。原生界面始终通过 App Group 私有 Unix 套接字 `Meow/m.sock` 通信；可选 Web 控制面板由「设置 → Web UI → 停用 Web 控制器」控制（默认停用），启用时仅监听 `127.0.0.1:9090` 并使用每次会话随机 Bearer Token（CORS 仅限 `http://127.0.0.1:9090`，`allow-private-network: false`）。
  - `ntp`、`logbook`、`traffic-ledger` ← 清空；`geo-auto-update` ← `false`。
  - `strict` ← `true`；`profile.store-selected` ← `true`；`profile.store-fake-ip` ← `false`。
  - `dns.enable` ← `true`；`dns.listen` ← 空；`dns.enhanced-mode` ← `redir-host`；`dns.store-fake-ip` ← `false`；省略 `dns.nameserver` 时默认 `["1.1.1.1", "8.8.8.8"]`。
  - 关闭「设置 → 延迟测试 → 自动测速」时，所有 `proxy-providers.*.health-check.enable` 覆盖为 `false`，所有 `proxy-groups` 的 `interval` 覆盖为 `0`、`lazy` 覆盖为 `true`。
- 写了被覆盖的字段通常无害（保留字段与 `subscriptions` 除外），但**运行时以 App 覆盖为准**；回答「为什么不生效」先对照本清单。

## 最小完整示例

```yaml
# ProxyCat • meow-rs
# mode: rule（按规则分流）或 global（全部走选定代理组）
mode: rule
log-level: warning        # App 运行时会用「日志」页所选级别覆盖
ipv6: true
allow-lan: false

tun:
  dns-hijack:
    - any:53

dns:
  enable: true
  enhanced-mode: redir-host
  default-nameserver:
    - 1.1.1.1
    - 8.8.8.8
  nameserver:
    - https://1.1.1.1/dns-query
    - https://8.8.8.8/dns-query

# DIRECT 内置；把自己的节点加进 proxies 并列入 proxy-groups
proxy-groups:
  - name: Proxy
    type: select
    proxies: [DIRECT]

rules:
  - DOMAIN-SUFFIX,local,DIRECT
  - MATCH,Proxy           # 兜底规则，必须在最后
```

首次安装时 App 使用内置模板 `BundledAssets/default-profile.yaml` 创建直连示例配置；根目录 `sample-profile.yaml` 提供带注释的示例。

## 顶层字段

| 字段 | 说明 |
|---|---|
| `mode` | `rule` / `global` / `direct` |
| `log-level` | `debug` / `info` / `warning` / `error` / `silent`（运行时被「日志」页级别覆盖） |
| `ipv6` | 是否启用 IPv6 |
| `unified-delay` | 延迟测试去除握手时间 |
| `tcp-concurrent` | TCP 并发拨号 |
| `find-process-mode` | 进程匹配模式（`always` / `strict` / `off`），配合 `PROCESS-*` 规则 |
| `global-client-fingerprint`、`global-ua` | 全局 TLS 客户端指纹 / 全局 User-Agent（`global-ua` 校验合法 HTTP 头值，禁止换行/控制字符） |
| `keep-alive-idle`、`keep-alive-interval`、`disable-keep-alive`、`tcp-idle-timeout` | 出站 TCP 保活与空闲超时 |
| `connection-notes` | 连接备注 |
| `proxycat-ios-route-mode` | 仅 iOS：`full`（默认）或 `profile`（局部路由，见 TUN 一节） |
| `hosts` | 静态域名映射（配合 `dns.use-hosts: true`） |
| `dns`、`tun` | DNS 与隧道路由计划（见下） |
| `proxies`、`proxy-groups`、`proxy-providers`、`rule-providers`、`rules`、`sub-rules` | 核心分流与出站配置 |

**禁止出现在主配置 YAML 中**：`mitm`、`surge-mitm`、`module`、`modules`、`surge-modules`、`script`、`ca-p12`、`ca-passphrase`、`subscriptions`（非空）。

## DNS

```yaml
dns:
  enable: true
  enhanced-mode: redir-host      # 运行时固定为 redir-host（真实地址映射）
  default-nameserver: [223.5.5.5, 114.114.114.114]   # 解析 nameserver 域名本身
  nameserver:                    # 主解析器（支持 UDP/TCP/DoT/DoH）
    - https://1.1.1.1/dns-query
  fallback:                      # fallback-filter 命中时使用的解析器
    - https://8.8.8.8/dns-query
  fallback-filter:
    geoip: true
    geoip-code: CN
    ipcidr: []
    domain: []
  direct-nameserver: []          # DIRECT 连接使用的解析器
  direct-nameserver-follow-policy: false
  proxy-server-nameserver: []    # 解析代理服务器域名
  proxy-server-nameserver-policy: {}
  nameserver-policy:             # 按域名 / 规则集指定解析器
    "+.internal.example": system
    "rule-set:cn": "https://223.5.5.5/dns-query"
  use-hosts: true
  use-system-hosts: false
  respect-rules: false
  ipv6: false
```

ProxyCat 注意：

- 运行时固定 `dns.enable: true`、`dns.enhanced-mode: redir-host`、`dns.listen: None`、`dns.store-fake-ip: false`。
- 全局模式下默认向系统隧道安装 DNS（`198.18.0.2:53` 与 `[fd00:7f::2]:53`）并自动接管这两个地址的 DNS 流量，同时按 `tun.dns-hijack` 匹配其他 DNS 目标。
- 若希望完全保留系统 DNS 解析器，可设置 `tun.dns-mode: disabled` 且移除 `tun.dns-hijack`。

## TUN 与 iOS 局部路由

Packet Tunnel 扩展在 Rust 封装内通过 `lwip` 直接收发 IPv4（`198.18.0.1/16`）、IPv6（`fd00:7f::1/64`）、MTU `1500`、TCP、UDP 与 DNS。不需要（也不应依赖）手写 `tun.file-descriptor`、`tun.stack` 或 `tun.auto-route`。

- `tun.dns-mode`：支持 `hijack`（默认）或 `disabled`。设为 `disabled` 时必须移除 `tun.dns-hijack`，否则校验报错；不支持 `native`。
- `tun.dns-hijack`：格式为 `any:53`、`tcp://any:53`、`udp://1.1.1.1:53` 等（端口不可为 0）。
- `tun.loopback-address`：可选 IP 列表（如 `[10.7.0.1]`，禁止未指定地址与组播地址），为隧道内到这些地址的 TCP 连接建立本机回环转发。
- `proxycat-ios-route-mode`（仅 iOS）：
  - `full`（默认）：接管双栈默认路由（`0.0.0.0/0`、`::/0`）与可选 `loopback-address` 主机路由，默认接管 DNS。
  - `profile`：仅接管 `tun.route-address` 明确列出的非空 IPv4/IPv6 CIDR 列表，禁止使用任何 `route-exclude-*` 排除项，且**不替换系统 DNS**。macOS 拒绝 `profile` 模式。

iOS 局部路由示例（如仅转发回环地址）：

```yaml
proxycat-ios-route-mode: profile
tun:
  route-address: [10.7.0.1/32]
  loopback-address: [10.7.0.1]
rules:
  - MATCH,DIRECT
```

更改路由模式、`route-address`、`loopback-address` 或 `tun.dns-mode` 后需重连 VPN（热重载返回 `ROUTES_RECONNECT` 并保留原会话）。

## proxies

每个节点是 `proxies` 列表的一项，必含 `name` 与 `type`。当前 Apple 构建通过内核适配器探测并支持表单编辑的 **16 种协议**：

`direct`、`dns`、`rematch`、`ss`、`snell`、`trojan`、`vless`、`vmess`、`http`、`socks5`、`hysteria2`、`anytls`、`tuic`、`wireguard`、`masque`、`trusttunnel`。

- `REJECT` / `REJECT-DROP` / `PASS` / `PASS-RULE` / `GLOBAL` / `COMPATIBLE` / `DIRECT` 是内置分流目标，不能写成 `type: reject` 自定义节点。
- Tailscale 未编入当前构建；EasyTier、GOST Relay、Hysteria 1、Mieru、OpenVPN、ShadowQUIC、SSH、SSR、Sudoku、ZeroTier 等不在当前支持范围。
- 通用字段：`name`（配置内唯一）、`type`、`server`（`direct`/`dns`/`rematch` 除外）、`port`（`hysteria2` 可用 `ports` 替代）、`udp`、`ip-version`、`dialer-proxy`、`smux`。

### 常用协议示例

```yaml
proxies:
  # Shadowsocks
  - name: ss-node
    type: ss
    server: 1.2.3.4
    port: 8388
    cipher: aes-256-gcm
    password: password
    # 可选：plugin、plugin-opts、udp-over-tcp、udp-over-tcp-version、client-fingerprint

  # VMess（network 可选 tcp / ws / http / h2 / grpc / kcp 等）
  - name: vmess-ws
    type: vmess
    server: 1.2.3.4
    port: 443
    uuid: b0f9...
    alterId: 0
    cipher: auto
    network: ws
    tls: true
    servername: cdn.example.com
    ws-opts:
      path: /websocket
      headers: {Host: cdn.example.com}

  # VLESS + REALITY
  - name: vless-reality
    type: vless
    server: 1.2.3.4
    port: 443
    uuid: b0f9...
    flow: xtls-rprx-vision
    network: tcp
    tls: true
    servername: www.microsoft.com
    client-fingerprint: chrome
    reality-opts:
      public-key: xxx
      short-id: "abc123"
    # 可选：encryption、xhttp-opts、ws-opts、grpc-opts、http-opts、h2-opts

  # Trojan
  - name: trojan-ws
    type: trojan
    server: 1.2.3.4
    port: 443
    password: password
    network: ws
    sni: cdn.example.com
    ws-opts: {path: /ts}

  # Hysteria2
  - name: hy2
    type: hysteria2
    server: 1.2.3.4
    port: 443
    password: password
    # 可选：ports、hop-interval、up、down、obfs、obfs-password、sni、skip-cert-verify、alpn、ech-opts

  # TUIC v5
  - name: tuic
    type: tuic
    server: 1.2.3.4
    port: 443
    uuid: xxx
    password: xxx
    # 可选：alpn、congestion-controller、udp-relay-mode、reduce-rtt、sni、ech-opts

  # AnyTLS
  - name: anytls-node
    type: anytls
    server: 1.2.3.4
    port: 443
    password: password
    # 可选：sni、alpn、client-fingerprint、skip-cert-verify、idle-session-check-interval

  # Snell
  - name: snell
    type: snell
    server: 1.2.3.4
    port: 6000
    psk: my-psk
    version: 4

  # WireGuard
  - name: wg
    type: wireguard
    server: 1.2.3.4
    port: 51820
    ip: 10.6.0.2
    ipv6: fd01:db8::2
    private-key: xxx
    public-key: yyy
    allowed-ips: [0.0.0.0/0, ::/0]

  # HTTP / SOCKS5
  - name: http-proxy
    type: http
    server: 1.2.3.4
    port: 8080
    username: user
    password: pass
    tls: false
  - name: socks
    type: socks5
    server: 1.2.3.4
    port: 1080
```

### 分享链接导入

「管理节点 → + → 粘贴」支持解析：`ss://`、`vmess://`、`vless://`（含 Shadowrocket `base64([cipher:]UUID@host:port)` 与 `vless\://`，自动归一化 `remarks`/`peer`/`tls`/`xtls`，REALITY 未指定客户端指纹时默认 `chrome`）、`trojan://`、`hysteria2://` / `hy2://`、`tuic://`、`anytls://`、`http://` / `https://`、`socks5://` / `socks://` / `socks5h://`。

## proxy-groups

```yaml
proxy-groups:
  # 手动选择
  - name: Proxy
    type: select
    proxies: [节点名或组名, DIRECT]
    # 可选：use、include-all、include-all-proxies、include-all-providers、
    # filter、exclude-filter、exclude-type、hidden、icon、dialer-proxy

  # 测速自动选择（延迟最低）
  - name: Auto
    type: url-test
    use: [my-provider]
    url: http://cp.cloudflare.com/generate_204
    interval: 300
    tolerance: 50
    timeout: 5000
    expected-status: "204"

  # 故障转移
  - name: Failover
    type: fallback
    use: [my-provider]
    url: http://cp.cloudflare.com/generate_204
    interval: 300
    timeout: 5000

  # 负载均衡
  - name: Balance
    type: load-balance
    use: [my-provider]
    strategy: consistent-hashing   # consistent-hashing / round-robin / sticky-sessions

  # 链式代理
  - name: Chain
    type: relay
    proxies: [入口节点, 出口节点]
```

## proxy-providers 与 rule-providers

```yaml
proxy-providers:
  my-provider:
    type: http                  # http / file / inline
    url: "https://example.com/sub?token=xxx"
    interval: 86400
    path: ./providers/my.yaml   # 相对 Working/ 目录，可选
    proxy: Proxy
    header:
      User-Agent: "ProxyCat"
    filter: "HK|SG"
    exclude-filter: "Expire"
    health-check:
      enable: true
      url: http://cp.cloudflare.com/generate_204
      interval: 300
      timeout: 5000

rule-providers:
  my-rules:
    type: http                  # http / file / inline
    url: "https://example.com/rules.yaml"
    behavior: classical         # classical / domain / ipcidr
    format: yaml                # yaml / text / mrs
    interval: 86400
    path: ./rulesets/my.yaml
```

**提供者路径与就绪约束（`libmeow/src/profile.rs`）**：

- `path` 必须是相对 `Meow/Working/` 的相对路径，不能包含 `..` 或以 `.` 开头的段，也不能指向保留路径：`ui`、`capture`、`cache.db`、`selector-cache.json`、`Country.mmdb`、`ASN.mmdb`、`geosite.dat`、`GeoIP.dat`、`geoip.metadb`、`GeoLite2-ASN.mmdb`。
- 启动与重载时，缺失或空规则集按未就绪处理并拒绝发布；离线规则测试遇到未就绪的 Geo 数据或规则集缓存时，会将对应结果标为不确定。
- 内置地理数据库文件位于 `Working/`：`Country.mmdb`、`ASN.mmdb`、`geosite.dat`。

## rules 与 sub-rules

语法：`规则类型,值,目标[,no-resolve]`。自上而下匹配，首个命中生效；`MATCH` 兜底放最后。按目标 IP 匹配的规则（`IP-CIDR`、`GEOIP`、`IP-ASN` 等）可附 `no-resolve` 避免触发 DNS 查询。

内核支持的规则类型（`meow-rs/crates/meow-common/src/rule.rs`）：

| 类型 | 值 | 说明 |
|---|---|---|
| `DOMAIN` / `DOMAIN-SUFFIX` / `DOMAIN-KEYWORD` / `DOMAIN-REGEX` / `DOMAIN-WILDCARD` | 域名 / 模式 | 精确、后缀、关键词、正则、通配符 |
| `GEOSITE` | 分类名 | 依赖 `geosite.dat` |
| `GEOIP` / `SRC-GEOIP` | 国家码 | 依赖 `Country.mmdb`，可加 `no-resolve` |
| `IP-ASN` / `SRC-IP-ASN` | ASN 号 | 依赖 `ASN.mmdb` |
| `IP-CIDR` / `SRC-IP-CIDR` / `IP-SUFFIX` / `SRC-IP-SUFFIX` | CIDR / 后缀 | 目标或源 IP 匹配 |
| `SRC-PORT` / `DST-PORT` / `IN-PORT` | 端口或范围 | 如 `DST-PORT,443` |
| `DSCP` / `NETWORK` / `UID` | 整数 / `tcp` / `udp` | 协议与标记 |
| `IN-USER` / `IN-NAME` / `IN-TYPE` | 入站标识 | 隧道流量 `in_name` 为 `tun` |
| `PROCESS-NAME` / `PROCESS-PATH`（及 `-REGEX` / `-WILDCARD`） | 进程名 / 路径 | 需 `find-process-mode` 配合，macOS 可用 |
| `RULE-SET` | provider 名 | 引用 `rule-providers` |
| `SUB-RULES` / `REMATCH-NAME` | 子规则块名 | 引用 `sub-rules` 或重匹配 |
| `AND` / `OR` / `NOT` | 嵌套条件 | 逻辑组合 |
| `MATCH` | 无 | 兜底，放最后 |

逻辑组合与子规则示例：

```yaml
sub-rules:
  my-logic:
    - AND,((DOMAIN-SUFFIX,example.com),(NETWORK,tcp)),Proxy
rules:
  - AND,((NETWORK,udp),(DST-PORT,443)),REJECT
  - OR,((DOMAIN-SUFFIX,google.com),(DOMAIN-KEYWORD,gmail)),Proxy
  - NOT,((GEOIP,CN)),Proxy
  - SUB-RULES,my-logic,Proxy
  - MATCH,DIRECT
```

## hosts

```yaml
hosts:
  probe.example.test: 127.0.0.1
  "domain.com": [1.2.3.4, 5.6.7.8]
```

配合 `dns.use-hosts: true` 生效。

## 原生 Surge 模块（`.sgmodule`）

ProxyCat 通过 `meow-rs` 原生 `meow-module` + `meow-http` 执行 Surge 模块。模块单独在「配置 → 模块」（全局）或单份配置的「模块」（配置专属）中管理，保存在 `Meow/surge.json`，**不能写入主配置 YAML**。

- **严格整份准入**：只有全部段与指令都能被当前内核原生执行时才允许启用；遇到语法错误、平台不符、策略编译失败、含脚本或含内核忽略段时整份拒绝，不静默降级或部分启用。
- **容量上限**：单份源码 ≤ 2 MiB，清单 ≤ 128 份、总计 ≤ 8 MiB，合并展开后策略 ≤ 8 MiB 且分流规则 ≤ 4096 条。
- **支持的元数据**：`#!name`、`#!desc`、多行 `#!arguments=键:默认值`（用 `{{{键}}}` 引用）、`#!system` / `#!requirement`。
- **仅支持三个段**：
  1. **`[Rule]`**：内核支持的 Surge 分流语法，排在主配置 `rules` 之前执行；需单独开启「允许分流规则」授权，目标策略必须在受影响的配置中存在。仅含 `[Rule]` 的模块不需要生成或安装 MITM 证书。
  2. **`[MITM]`**：仅支持 `hostname` 指令（默认端口 `443`，`:0` 表示任意端口，前置 `-` 排除，首个匹配生效，IP 字面量不匹配）。
     - `hostname = a.example.test` **替换**此前已累积的主机列表；
     - `hostname = %APPEND% a.example.test` 追加到末尾；
     - `hostname = %INSERT% a.example.test` 前插到开头（可覆盖前面的排除项）。
  3. **`[Header Rewrite]`**：支持 `http-request` 与 `http-response` 阶段的 `header-add`、`header-replace`（仅当原报文已含该头时替换）与 `header-del`。禁止修改 `Host`、`Content-Length`、`Transfer-Encoding`、`Connection` 等受保护头。
- **明确拒绝**：`[Script]`（含空段）、JavaScript 执行、`[URL Rewrite]`、`[Body Rewrite]`、`[Panel]`、`[Host]`、任何内核忽略段、`[MITM]` 中的 `skip-server-cert-verify` 或 `ca-p12`，以及旧版自有 MITM YAML、Loon、Quantumult X、Stash 格式。
- **协议与验证**：`meow-http` 仅在 TCP HTTPS 上协商 ALPN `http/1.1`（TLS 1.2+），不支持强制仅 HTTP/2 的客户端或 UDP HTTP/3。调试测试端点时请使用 `curl --http1.1`。
- **顺序与授权**：全局模块按清单顺序先执行，随后执行当前配置专属模块；`[Header Rewrite]` 会作用于合并后主机列表选中的全部主机。修改源码、参数、作用域或停用模块都会清除已授权限，重新启用需再次确认并复核生效规则。

纯分流示例（无需证书）：

```ini
#!name=示例分流
#!arguments=host:static.example.test, policy:DIRECT

[Rule]
DOMAIN,{{{host}}},{{{policy}}}
```

请求/响应头改写示例（仓库自带 `docs/examples/header.sgmodule`）：

```ini
#!name=Header Rewrite Example
#!desc=Demonstrate native Surge MITM hostname scoping and header rewrites on reserved test hosts.

[MITM]
hostname = %APPEND% -skip.example.test, probe.example.test

[Header Rewrite]
http-request ^https://probe\.example\.test/health$ header-add X-ProxyCat-Preview enabled
http-response ^https://probe\.example\.test/health$ header-replace X-Demo rewritten
http-response ^https://probe\.example\.test/health$ header-del X-Debug-Origin
```

## 校验与常见坑

1. **主配置含保留字段**：删除 YAML 中任何 `mitm`、`module`、`modules`、`script`、`ca-p12` 等键（包括空值或 `enable: false`），改用原生 Surge 模块导入。
2. **规则顺序**：Surge `[Rule]` 优先于主配置 `rules`；每段从上到下首个命中生效，`MATCH` 放最后。
3. **`dns.enhanced-mode`**：运行时固定 `redir-host`，返回真实 IP 是预期行为。
4. **`log-level`**：实时日志与会话文件只受「日志」页录制级别控制，YAML 中的值会被覆盖。
5. **监听端口不生效**：`mixed-port` / `port` / `socks-port` / `listeners` 在 Packet Tunnel 扩展中被清空，流量经由系统 TUN 进入内核。
6. **MITM 未命中**：检查最终合并后的 `hostname` 是否被前置 `-` 排除、端口是否为 443、是否使用经 TCP 协商 HTTP/1.1 的 HTTPS 连接（非强制 HTTP/2 或 UDP HTTP/3）；`header-replace` 要求源报文原本含该头字段。
7. **校验失败不写入**：保存、合并与热重载均采用事务校验，失败时保留原配置或原路由表；可用「网络诊断中心 → 配置体检 / 规则匹配测试」先离线排查。
8. **远程订阅与模块覆盖**：订阅自动更新会覆盖本地 YAML 编辑；远程 Surge 模块检测到更新时，原已批准版本继续生效，新版本作为未启用草稿等待复核。

## 代码入口（核对细节用）

- 配置解析、保留字段、运行时覆盖与提供者校验：`libmeow/src/profile.rs`
- 隧道会话准备、事务重载与权限撤销：`libmeow/src/session.rs`、`libmeow/src/packet_flow.rs`、`libmeow/src/control.rs`
- 原生 Surge 模块校验、授权摘要与本机签名身份：`libmeow/src/surge.rs`、`libmeow/src/identity.rs`、`libmeow/tests/surge.rs`
- 节点协议 schema、分享链接解析与配置合并：`libmeow/src/nodes/schema.rs`、`libmeow/src/nodes/links.rs`、`libmeow/src/nodes/merge.rs`、`libmeow/src/nodes/tests.rs`
- 离线配置体检与规则匹配推演：`libmeow/src/diagnostics.rs`
- 内核源码：`meow-rs/crates/meow-config/`、`meow-rs/crates/meow-rules/`、`meow-rs/crates/meow-module/`、`meow-rs/crates/meow-http/`
- 模板与文档：`BundledAssets/default-profile.yaml`、`sample-profile.yaml`、`docs/examples/header.sgmodule`、`docs/meow-rs.md`、`docs/mitm.md`
