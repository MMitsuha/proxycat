---
name: proxycat-config
description: ProxyCat 配置编写完整参考（标准 mihomo YAML）：最小配置模板、顶层字段、DNS、TUN、proxies 各协议写法（ss/vmess/vless/trojan/hysteria2/tuic/snell/wireguard 等）、proxy-groups、proxy-providers、rule-providers、rules 全部规则类型与 AND/OR/NOT、hosts、ntp、MITM 改写规则与 JavaScript、脚本任务、校验行为与常见坑。Use when writing, editing, reviewing or debugging ProxyCat / mihomo YAML configuration — profiles, proxies, proxy-groups, rules, DNS, TUN, MITM rewrite rules and scripts, subscriptions, validation.
---

# ProxyCat 配置编写（自足 mihomo YAML 参考）

本 skill 自足：编写 ProxyCat 配置所需的全部事实都写在这里。字段清单已对照仓库内 mihomo 内核源码核实（`mihomo/` submodule，即 `libmihomo` 打包的同一内核）。

## 基础事实

- 配置即**标准 mihomo YAML**。订阅、规则集、常见代理协议原样可用；两端（iOS / macOS）共享同一格式。
- 保存与导入前统一由 mihomo 校验（`libmihomo/binding.go` 的 `Validate`）。校验的特殊处理：`geodata-loader: standard` 按 `memconservative` 解析；校验期间临时 `profile.store-fake-ip: false`。YAML 选 `fake-ip` 时参数仍须通过校验，连接时才切到 `redir-host`。
- **App 运行时覆盖**（启动 VPN 或重载配置时在内存中覆盖，编辑器与导出的 YAML 保留原值）：
  - `log-level` ← 「日志」页所选级别（默认 `warning`）。
  - `dns.enable` ← `true`；`dns.enhanced-mode` ← `redir-host`（YAML 写 `fake-ip` 也只用于参数校验）。
  - `profile.store-selected`、`profile.store-fake-ip` ← `true`。
  - `geodata-loader`：`standard` → `memconservative`。
  - `tun.enable` ← `true`；`tun.file-descriptor` ← 本次会话 fd（**不要手写**）；`tun.device` ← 空；`tun.stack` ← `gvisor`；`tun.mtu` ← `1500`；`tun.recvmsgx` ← `false`；`tun.processors-per-channel` ← `1`；`tun.inet4-address` ← `198.18.0.1/16`（运行时字段，YAML 只接受 `tun.inet6-address` 输入）；`tun.inet6-address` ← `fd00:7f::1/64`；`tun.auto-route` / `auto-detect-interface` / `auto-redirect` / `strict-route` ← `false`；顶层 `interface-name` ← 空、`routing-mark` ← `0`；各 `route-address` / `route-exclude-address`（含 inet4/inet6 变体与 set 变体）← 清空。
  - Web 控制器字段（`external-controller*`、`external-ui`、`secret`、CORS）由「设置 → Web UI → 停用 Web 控制器」决定，默认停用。
- 写了上述字段无害，但**行为以 App 覆盖为准**；回答「为什么不生效」先对照本清单。
- 进入隧道后 `tun.dns-hijack` 仍按 YAML 匹配 DNS 请求，`rules` 仍决定连接出口。
- mihomo Web 控制器直接重载配置是独立入口，不经过 App 覆盖。

## 最小完整示例

```yaml
# mode: rule（按规则分流）或 global（全部走选定代理组）
mode: rule
log-level: warning        # App 会用「日志」页所选级别覆盖
ipv6: true
allow-lan: false
mixed-port: 7890          # 本机混合代理端口（HTTP + SOCKS5）
external-controller: 127.0.0.1:9090   # 默认被 App 停用，见设置

tun:
  enable: true            # 保持 true；file-descriptor 由扩展填写
  stack: gvisor
  dns-hijack:
    - any:53
  auto-route: true        # App 运行时覆盖为 false（系统装默认路由）
  auto-detect-interface: true
  mtu: 1500

dns:
  enable: true
  enhanced-mode: fake-ip  # App 运行时覆盖为 redir-host
  fake-ip-range: 198.18.0.1/16
  default-nameserver:
    - 1.1.1.1
    - 8.8.8.8
  nameserver:
    - https://1.1.1.1/dns-query
    - https://8.8.8.8/dns-query

# DIRECT 内置；把自己的节点加进 proxies 并列入 proxy-groups
proxy-groups:
  - name: "Proxy"
    type: select
    proxies:
      - DIRECT

rules:
  - DOMAIN-SUFFIX,local,DIRECT
  - MATCH,Proxy           # 兜底规则，必须在最后
```

首次安装时 App 用内置模板（与上近似，另含 `mitm` 段）创建「默认」配置。

## 顶层字段

常用（其余见「代码入口」的 `RawConfig`）：

| 字段 | 说明 |
|---|---|
| `mode` | `rule` / `global` |
| `log-level` | `debug` / `info` / `warning` / `error` / `silent`（被 App 覆盖） |
| `ipv6` | 是否处理 IPv6 |
| `allow-lan`、`bind-address` | 是否允许局域网设备使用、绑定地址 |
| `mixed-port` / `port` / `socks-port` / `redir-port` / `tproxy-port` | 各类入站监听端口 |
| `authentication` | 入站认证 `["user:pass", ...]` |
| `unified-delay` | 延迟测试去除握手时间 |
| `tcp-concurrent` | TCP 并发拨号 |
| `find-process-mode` | 进程匹配模式（`always` / `strict` / `off`），配合 ProcessName 类规则 |
| `global-client-fingerprint`、`global-ua` | 全局 TLS 指纹 / User-Agent |
| `geo-auto-update`、`geo-update-interval`、`geodata-mode`、`geodata-loader` | Geo 数据更新与加载（`standard` 被 App 改为 `memconservative`） |
| `external-controller`、`external-ui`、`secret`、`external-controller-unix` / `-tls` / `-pipe`、`external-controller-cors` | 控制接口（默认被 App 接管） |
| `interface-name`、`routing-mark` | 出口网卡与路由标记（被 App 覆盖为空 / 0） |
| `keep-alive-idle`、`keep-alive-interval`、`disable-keep-alive`、`etag-support` | 连接保活与 ETag |
| `hosts` | 静态域名映射（见下） |
| `ntp` | 时间同步（见下） |
| `proxies`、`proxy-groups`、`proxy-providers`、`rule-providers`、`rules`、`sub-rules` | 核心五段 + 命名子规则 |
| `tunnels`、`listeners`、`experimental`、`tuic-server`、`iptables` | 扩展段 |

## DNS

```yaml
dns:
  enable: true
  enhanced-mode: redir-host      # redir-host / fake-ip（App 运行时固定 redir-host）
  fake-ip-range: 198.18.0.1/16   # fake-ip 模式地址池
  fake-ip-range6: fd00:7f::1/64
  fake-ip-filter:                # 不走 fake-ip 的域名（语法同域名列表）
    - "*.lan"
  fake-ip-filter-mode: blacklist # blacklist / whitelist
  fake-ip-ttl: 1
  default-nameserver: [223.5.5.5, 114.114.114.114]   # 解析 nameserver 域名本身
  nameserver:                    # 主解析器（支持 https:// DoH）
    - https://1.1.1.1/dns-query
  fallback:                      # fallback-filter 命中时使用的解析器
    - https://8.8.8.8/dns-query
  fallback-filter:
    geoip: true
    geoip-code: CN
    ipcidr: []
    domain: []
  fallback-lazy-query: false
  direct-nameserver: []          # DIRECT 连接使用的解析器
  direct-nameserver-follow-policy: false
  proxy-server-nameserver: []    # 解析代理服务器域名
  proxy-server-nameserver-policy: {}
  nameserver-policy:             # 按域名/规则集指定解析器
    "+.internal.example": system
    "rule-set:cn": "https://223.5.5.5/dns-query"
  use-hosts: true                # hosts 段是否生效
  use-system-hosts: false
  respect-rules: false
  prefer-h3: false
  ipv6: false
  ipv6-timeout: 0
  listen: "127.0.0.1:1053"       # 独立 DNS 监听（一般不用）
```

ProxyCat 注意：`enhanced-mode` 运行时被固定为 `redir-host`，上游仍由 `nameserver` 等决定；fake-ip 相关字段只在校验时使用。

## TUN

iOS 的顶层 `proxycat-ios-route-mode` 可设为 `full` 或 `profile`。`full` 接管双栈默认路由与 DNS，并为 `tun.loopback-address` 安装主机路由。`profile` 只接管 `tun.route-address` 明列的 IPv4/IPv6 CIDR，DNS 由系统处理，仅为有路由的地址族配置接口。`profile` 需要至少一个 CIDR，仅支持显式包含路由。省略此项时，旧配置继续按全隧道运行。更改会话路由后需重连 VPN。

可写字段（App 覆盖项见「基础事实」）：`enable`、`device`、`stack`（`gvisor` / `system`）、`dns-mode`、`dns-hijack`（如 `any:53`、`tcp://any:53`）、`auto-route`、`auto-detect-interface`、`mtu`、`gso`、`gso-max-size`、`inet6-address`、`iproute2-table-index`、`iproute2-rule-index`、`auto-redirect` 及其 mark 变体、`loopback-address`、`strict-route`、`route-address` / `route-address-set` / `route-exclude-address` / `route-exclude-address-set`、`include-interface` / `exclude-interface`、`include-uid` / `exclude-uid`（及 range 变体）、`exclude-src-port` / `exclude-dst-port`（及 range 变体）、`include-package` / `exclude-package`、`include-mac-address` / `exclude-mac-address`、`endpoint-independent-nat`、`udp-timeout`、`icmp-timeout`、`disable-icmp-forwarding`、`congestion-controller`、`recvmsgx`、`sendmsgx`、`processors-per-channel`。

iOS / macOS 的 ProxyCat 配置：保持 `tun.enable: true`，**不要**手写 `tun.file-descriptor`（Network Extension 运行时接管 fd 与路由）。

## proxies

每个节点是 `proxies` 列表的一项，必含 `name` 与 `type`。内核支持的协议（节点编辑器 schema）：

`ss`、`ssr`、`vmess`、`vless`、`trojan`、`hysteria`、`hysteria2`、`tuic`、`snell`、`shadowquic`、`anytls`、`wireguard`、`http`、`socks5`、`direct`、`dns`、`reject`、`openvpn`、`mieru`、`masque`、`sudoku`、`easytier`、`gost-relay`、`rematch`、`ssh`、`tailscale`、`trusttunnel`、`zerotier`。

通用字段：`name`（组内唯一）、`type`、`server`（域名或 IP）、`port`、`udp`、`ip-version`（`dual` / `ipv4` / `ipv6` / `ipv4-prefer` / `ipv6-prefer`）、`dialer-proxy`（链式代理）、`smux`（多路复用，见下）。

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

  # VMess（network 可选 tcp / ws / http / h2 / grpc / mkcp / kcp / mekya）
  - name: vmess-ws
    type: vmess
    server: 1.2.3.4
    port: 443
    uuid: b0f9...
    alterId: 0
    cipher: auto
    network: ws
    tls: true
    servername: cdn.example.com     # SNI
    ws-opts:
      path: /websocket
      headers: {Host: cdn.example.com}
    # TLS 相关可选：alpn、skip-cert-verify、fingerprint、servername、
    # ech-opts、shadow-tls-opts、restls-opts、jls-opts、reality-opts、client-fingerprint

  # VLESS（network 可选 tcp / ws / http / h2 / grpc / xhttp）
  - name: vless-reality
    type: vless
    server: 1.2.3.4
    port: 443
    uuid: b0f9...
    flow: xtls-rprx-vision
    network: tcp
    tls: true
    servername: www.microsoft.com
    reality-opts:
      public-key: xxx
      short-id: "abc123"
    # 可选：encryption、xhttp-opts、ws-opts、grpc-opts、http-opts、ws-headers

  # Trojan（network 可选 tcp / ws / grpc）
  - name: trojan-ws
    type: trojan
    server: 1.2.3.4
    port: 443
    password: password
    network: ws
    sni: cdn.example.com
    ws-opts: {path: /ts}
    # 可选：alpn、skip-cert-verify、fingerprint、ss-opts（trojan 内嵌 SS）、reality-opts

  # Hysteria2
  - name: hy2
    type: hysteria2
    server: 1.2.3.4
    port: 443
    # ports / hop-interval 可替代 port
    password: password
    # 可选：up、down、obfs（salamander）、obfs-password、sni、skip-cert-verify、
    # alpn、cwnd、bbr-profile、udp-mtu、handshake-timeout、ech-opts

  # TUIC v5
  - name: tuic
    type: tuic
    server: 1.2.3.4
    port: 443
    uuid: xxx
    password: xxx
    # 可选：token、heartbeat-interval、alpn、reduce-rtt、udp-relay-mode、
    # congestion-controller、disable-sni、max-open-streams、fast-open、sni、ech-opts

  # Snell
  - name: snell
    type: snell
    server: 1.2.3.4
    port: 6000
    psk: my-psk
    version: 4
    # 可选：udp、reuse、obfs-opts

  # WireGuard
  - name: wg
    type: wireguard
    server: 1.2.3.4
    port: 51820
    ip: 10.6.0.2
    ipv6: fd01:db8::2
    private-key: xxx
    public-key: yyy          # 服务器公钥
    allowed-ips: [0.0.0.0/0, ::/0]
    # 可选：workers、mtu、persistent-keepalive、dns、remote-dns-resolve、
    # amnezia-wg-option（jc/jmin/jmax/s1-s4/h1/h2）

  # HTTP / SOCKS5 代理
  - name: http-proxy
    type: http
    server: 1.2.3.4
    port: 8080
    username: user            # 可选
    password: pass            # 可选
    tls: false
    # 可选：headers
  - name: socks
    type: socks5
    server: 1.2.3.4
    port: 1080
    # 可选：username、password、tls、udp、skip-cert-verify

  # 内置
  - name: direct-node
    type: direct              # udp 字段在磁盘上合法，但内核总是对 direct 启用 UDP
```

### 传输与 TLS 选项块

- `ws-opts`：`path`、`headers`（map）、`max-early-data`、`early-data-header-name`、`v2ray-http-upgrade`、`v2ray-http-upgrade-fast-open`。
- `grpc-opts`：`grpc-service-name`、`grpc-user-agent`、`ping-interval`、`max-connections`、`min-streams`、`max-streams`。
- `http-opts`：`method`、`path`（列表）、`headers`（map of list）。
- `h2-opts`：`host`（列表）、`path`。
- `xhttp-opts`（vless）：`path`、`host`、`mode`、`headers`、`x-padding-*` 系列、`uplink-*` 系列、`session-*`、`seq-*`、`sc-max-each-post-bytes`、`sc-min-posts-interval-ms`、`reuse-settings`、`download-settings`。
- `reality-opts`：`public-key`（必填）、`short-id`、`support-x25519mlkem768`。
- `smux`（所有协议通用）：`enabled`、`protocol`（`h2mux` / `smux` / `yamux`）、`max-connections`、`min-streams`、`max-streams`、`padding`、`statistic`、`only-tcp`、`brutal-opts`（`enabled`、`up`、`down`）。
- `plugin-opts` / `obfs-opts`（ss / snell 插件）：`mode`、`host`、`password`、`path`、`protocol`、`param` 等自由键值；SS 插件另支持 `tls`、`mux`、`v2ray-http-upgrade`、`nocomp`、`ec` 等。
- TLS 通用：`tls`、`sni` / `servername`、`skip-cert-verify`、`fingerprint`（浏览器指纹）、`alpn`、`ech-opts`、`client-fingerprint`。

### 分享链接导入

`ss://`、`vmess://`、`vless://`、`trojan://`、`hysteria2://`、`tuic://`、`snell://` 等分享链接可在「节点管理 → + → 粘贴」解析填充。VLESS 支持 Shadowrocket 形式（authority 为 `base64([cipher:]UUID@host:port)`，兼容 `vless\://`，`remarks` / `peer` / `tls` / `xtls` 归一化为标准字段）。

## proxy-groups

```yaml
proxy-groups:
  # 手动选择
  - name: Proxy
    type: select
    proxies: [节点名或组名, DIRECT]
    # use: [provider 名]        # 引用 proxy-providers
    # include-all: true          # 包含所有节点
    # include-all-proxies / include-all-providers
    # filter / exclude-filter    # 正则筛选节点名
    # exclude-type               # 排除协议类型
    # hidden: true               # 在界面隐藏
    # icon: xxx                  # 界面图标
    # dialer-proxy / interface-name / routing-mark   # 链式与出口
    # default-selected           # 初始选中

  # 测速自动选择（延迟最低）
  - name: Auto
    type: url-test
    use: [my-provider]
    url: http://cp.cloudflare.com/generate_204   # 测速地址
    interval: 300        # 测速间隔（秒）
    tolerance: 50        # 切换阈值（毫秒）
    timeout: 5000        # 单次测速超时（毫秒，键名 timeout）
    disable-udp: false
    expected-status: "204"

  # 故障转移（按顺序取第一个可用）
  - name: Failover
    type: fallback
    use: [my-provider]
    url: http://cp.cloudflare.com/generate_204
    interval: 300
    timeout: 5000
    empty-fallback: ""    # 全部不可用时的兜底

  # 负载均衡
  - name: Balance
    type: load-balance
    use: [my-provider]
    strategy: consistent-hashing   # consistent-hashing（默认）/ round-robin / sticky-sessions
    hash-key: ""                   # 仅 consistent-hashing / sticky-sessions
    disable-udp: false

  # 链式代理（relay：proxies 列表即跳转链）
  - name: Chain
    type: relay
    proxies: [入口节点, 出口节点]
```

其他可用键：`lazy`、`max-failed-times`、`only-gradual`（旧字段，以解析器为准）。`select` 组的 `proxies` 可引用其他组实现嵌套。

## proxy-providers

```yaml
proxy-providers:
  my-provider:
    type: http                  # http / file / inline
    url: "https://example.com/sub?token=xxx"
    interval: 86400             # 更新间隔（秒）
    path: ./providers/my.yaml   # 缓存路径（http 类型可省略）
    proxy: Proxy                # 下载订阅时使用的代理（可选）
    header:                     # 自定义请求头（可选）
      User-Agent: "clash-verge"
    filter: "🇭🇰|HK"            # 只保留匹配正则的节点（可选）
    exclude-filter: "IEPL|专线"  # 排除（可选）
    override:                   # 覆写节点字段（可选）
      # 例：{udp: true, smux: {...}}
    health-check:
      enable: true
      url: http://cp.cloudflare.com/generate_204
      interval: 300
      timeout: 5000
      lazy: false
      expected-status: "204"
    # size-limit、age-secret-key、payload（inline 类型）、dialer-proxy
```

`file` 类型用 `path` 读本地文件；`inline` 类型把节点直接写在 `payload` 里。App 的「提供者」标签可一键全部更新。

## rule-providers

```yaml
rule-providers:
  my-rules:
    type: http                  # http / file
    url: "https://example.com/rules.yaml"
    behavior: classical         # classical / domain / ipcidr
    format: yaml                # yaml / text
    interval: 86400
    path: ./rulesets/my.yaml
    # payload（inline 内容）、header、proxy
```

`behavior` 决定规则语义：`domain`（域名类，可用于 `DOMAIN` 系规则与 fake-ip-filter）、`classical`（任意规则）、`ipcidr`（IP 段）。引用：`rules` 中写 `RULE-SET,my-rules,Proxy`。

## rules

语法：`规则类型,值,目标[,no-resolve]`。自上而下匹配，第一条命中即生效；`MATCH` 兜底放最后。`IP-CIDR`、`GEOIP` 等按目标 IP 匹配的规则可加 `no-resolve`，避免为这条规则触发 DNS 查询。例如 `IP-CIDR,192.168.0.0/16,DIRECT,no-resolve` 仅在目标 IP 已知时匹配。

支持的规则类型（对照内核 `constant/rule.go`）：

| 类型 | 值 | 说明 |
|---|---|---|
| `DOMAIN` | 精确域名 | 完全匹配 |
| `DOMAIN-SUFFIX` | 后缀 | `google.com` 匹配 `www.google.com` |
| `DOMAIN-KEYWORD` | 关键词 | 包含即匹配 |
| `DOMAIN-REGEX` | 正则 | |
| `DOMAIN-WILDCARD` | 通配符 | `*.google.com` |
| `GEOSITE` | `category` | 如 `geosite:cn`、`category-ads-all`（也可写 `rule-set:`） |
| `GEOIP` | 国家码 | 如 `GEOIP,CN`；可加 `no-resolve` |
| `SRC-GEOIP` | 国家码 | 源 IP |
| `IP-ASN` / `SRC-IP-ASN` | ASN 号 | |
| `IP-CIDR` / `SRC-IP-CIDR` | CIDR | 如 `IP-CIDR,192.168.0.0/16,DIRECT,no-resolve` |
| `IP-SUFFIX` / `SRC-IP-SUFFIX` | 后缀 | |
| `SRC-PORT` / `DST-PORT` / `IN-PORT` | 端口或端口段 | 如 `DST-PORT,80,443` |
| `DSCP` | DSCP 值 | |
| `IN-USER` / `IN-NAME` / `IN-TYPE` | 入站用户 / 名称 / 类型 | |
| `PROCESS-NAME` / `PROCESS-PATH` | 进程名 / 路径 | 需 `find-process-mode` 配合；macOS 上可用 |
| `PROCESS-NAME-REGEX` / `PROCESS-PATH-REGEX` | 正则变体 | |
| `PROCESS-NAME-WILDCARD` / `PROCESS-PATH-WILDCARD` | 通配符变体 | |
| `REMATCH-NAME` | 重匹配 | |
| `RULE-SET` | provider 名 | 引用 rule-providers |
| `NETWORK` | `tcp` / `udp` | |
| `UID` | uid | |
| `MATCH` | 无 | 兜底，放最后 |

逻辑组合（`rules/parser.go` 已核实）：

```yaml
rules:
  # AND：括号内子规则全命中；子规则写法与独立规则相同
  - AND,((NETWORK,udp),(DST-PORT,443),(RULE-SET,youtube-mitm-hosts)),REJECT
  # OR：任一子规则命中
  - OR,((DOMAIN-SUFFIX,google.com),(DOMAIN-KEYWORD,gmail)),Proxy
  # NOT：单个子规则取反
  - NOT,(GEOIP,CN),Proxy
```

命名子规则块（可被 `SUB-RULES` 引用）：

```yaml
sub-rules:
  my-logic:
    - AND,((DOMAIN-SUFFIX,example.com),(NETWORK,tcp)),Proxy
rules:
  - SUB-RULES,my-logic,Proxy
```

ProxyCat 注意：`rules` 决定连接出口，与 MITM 改写互相独立；MITM 只处理匹配 `mitm` 块的流量，普通路由、代理选择仍按 `rules`。

## hosts 与 ntp

```yaml
hosts:
  echo.example.test: 127.0.0.1
  "domain.com": [1.2.3.4, 5.6.7.8]

ntp:
  enable: true
  server: "ntp.aliyun.com"    # 或 time.cloudflare.com 等
  port: 123
  interval: 30
  write-to-system: false       # macOS 可写系统时间
  dialer-proxy: ""
```

`dns.use-hosts: true` 时 `hosts` 对 DNS 生效；测试 MITM 回显服务时常配合使用（见 `proxycat-usage`）。

## mitm（HTTPS 改写）

```yaml
mitm:
  enable: true
  domain:                      # 可选；省略即覆盖所有域名（仅按端口匹配）
    - +.example.com            # example.com 及其所有子域
    - domain.com               # 仅自身
    # 支持 mihomo 域名列表语法：*.example.com、.example.com、geosite:、rule-set:
  ports: [80, 443]             # 被拦截的 TCP 目标端口
  encrypted-sni-policy: skip   # ECH/EncryptedClientHello 预检命中时：skip（默认）/ mitm / reject
  rules:
    - url: '^https?://ads\.example\.com/.*'   # 正则（匹配 MITM 处理后的请求 URL）
      action: reject
      enabled: true            # 省略即启用；false 停用但保留原位
      author: 备注             # 可选，显示在列表与编辑器
      description: 说明        # 可选
      network-hosts: []        # 可选，脚本可访问的主机名/IP 列表
    - url: '^https://api\.example\.com/v1/(.*)'
      action: '302'
      new: 'https://api.example.com/v2/$1'    # 可引用捕获组
    - url: '^https://example\.com/.*'
      action: request-header
      old: 'User-Agent: .*'    # 正则；省略 old 则替换每行头部或整个正文
      new: 'User-Agent: mihomo-mitm'
    - url: '^https://example\.com/score'
      action: response-body
      old: '"score":\d+'
      new: '"score":999'
    - url: '^https://example\.com/preview$'
      action: request-js
      script: |                # YAML | 保留换行；入口函数名 rewrite
        function rewrite(request) {
          request.headers["X-Preview"] = ["on"]
          return request
        }
  jobs:                        # 脚本任务（见下）
    - name: Endpoint status
      cron: "0 9 * * *"
      network-hosts: [status.example.test]
      script: |
        function run(event, done) {
          proxycat.http({url: "https://status.example.test/health"}, (error, reply) => {
            done(error || ("HTTP " + reply.status))
          })
        }
```

生效条件：`mitm.enable: true` 且 TCP 目标端口在 `ports` 中；配置了 `domain` 时再按 TLS SNI / HTTP Host 预过滤。UDP、上游内层连接、未列出端口、域名过滤外的流量绕过 MITM。

### 动作一览（14 种）

请求侧：`reject`（404）、`reject-200`（空 200 HTML）、`reject-img`（1x1 PNG）、`reject-dict`（`{}`）、`reject-array`（`[]`）、`302`、`307`（`new` 为 Location，支持 `$1` 捕获组）、`request-header`、`request-body`（`old` / `new`）、`request-js`、`request-js-binary`。

响应侧：`response-header`、`response-body`、`response-js`、`response-js-binary`。

**每个阶段只执行第一条命中的启用规则**——专用规则必须放在会匹配同一 URL 的通用规则之前。

### body 适用条件

- 文本类动作：UTF-8 文本、JSON、XML、Atom、XHTML、表单编码。请求 body 需已知正长度且 identity 编码；响应可为未知长度或 gzip（改动后以新长度未压缩发送；仅改头部时保留原编码）。
- 二进制动作（`*-js-binary`）：protobuf 媒体类型（`application/x-protobuf`、`application/protobuf`、`application/vnd.google.protobuf` 及 `+protobuf` 子类型）与 `application/octet-stream`；支持 identity 与 gzip；未改动的字节保留原编码，改动的以新长度未压缩发送。
- 每个 body 传输与解码各限 1 MiB；事件流、部分响应（206 / `Content-Range`）、不支持的编码跳过脚本；带 trailers 的消息返回改动会被拒绝。空 body 仍可运行脚本改头部；二进制动作即使空 body 也要求可识别的二进制媒体类型。

### JavaScript 接口

入口函数：改写规则用 `function rewrite(message)`，任务用 `function run(event, done)`。返回完整消息或调用一次 `done(message)`；异步工作可在 HTTP 回调中完成，入口函数不带值返回。异常、超时或非法结果丢弃该消息的全部改动。每次调用从全新环境开始；无 `fetch`、无 Node `require`，可用内建 `JSON` 等。

消息字段（`message`）：

| 字段 | 请求 | 响应 |
|---|---|---|
| `url` | 绝对 URL 字符串；改路径/查询时保留原 scheme、host、port；不带凭据与 fragment | 只读，被转发请求的 URL |
| `method` | `GET` / `HEAD` / `POST` / `PUT` / `PATCH` / `DELETE` / `OPTIONS`；改写须保持 HEAD 性质 | 无 |
| `status` | 无 | 200–599 整数（不含 206）；HEAD 或 204 / 205 / 304 须空 body |
| `headers` | 每键一个字符串数组（规范拼写如 `Content-Type`）；单值 `h["X"] = ["v"]`，删除 `delete h["X"]`，读取 `(h["X"] || [])[0]`；重复字段保持数组 | 同左 |
| `body` | UTF-8 文本视图（空为 `""`，非法 UTF-8 显示替换符） | 同左（解压后） |
| `bodyBytes` | 解码字节 `Uint8Array`，可原地改或赋新数组 | 同左（文本规则上也可用） |
| `request` | 无 | 被转发请求的 `url` / `method` / `headers` 快照，如 `response.request.headers["User-Agent"]?.[0]` |

`body` 与 `bodyBytes` 来自同一输入；只改一个视图，或让两者表示完全相同的字节，冲突的改动会丢弃整个改写。传输头部（`Host`、`Connection`、`Content-Encoding`、`Content-Length`）保持原样，引擎在 body 变化时更新帧信息。两个仅大小写不同的键会使结果无效。

**跨调用存储**：`storage.setItem(key, value)` / `storage.getItem(key)`（缺失返回 `null`）/ `storage.removeItem(key)`。相同脚本源码共享命名空间（本机 mihomo 缓存），重载或重启后仍可取回；编辑源码即换命名空间。每键 1–256 UTF-8 字节；每命名空间最多 64 键、键值合计 256 KiB；每次调用最多 16 次写入或删除。写入立即生效（即使随后 HTTP 消息校验失败）。

**HTTP 请求**：规则或任务的 `network-hosts` 列出精确主机名/IP；`proxycat.http(options, callback)`，回调收 `(null, response)`（含非 2xx）或 `(errorString, null)`；`response` 含 `status`、`headers`（字符串数组）、文本 `body`。请求头与字符串 body 需显式提供。连接走内核直连拨号；重定向按同一主机列表检查。调用在入口函数返回后按队列执行；每次调用最多 8 个请求，每个方向最多 1 MiB 文本。在回调里提交结果时入口函数直接结束。

**通知**：`notify(title, body)`，返回 `true` 表示平台已接受排队（投递由系统通知设置决定）。title 1–256 UTF-8 字节，body 至多 4096 字节，每次调用最多 4 次。通知与已完成的 HTTP 调用即使脚本随后失败也已生效。

### 脚本任务（jobs）

字段：`name`（配置内唯一）、`script`、`cron`（五字段：分 时 日 月 周，设备本地时间；省略则仅手动）、`enabled`（`false` 停用）、`network-hosts`。`run(event, done)` 收 `event.trigger`（`"manual"` / `"cron"`）与 `event.input`（字符串，定时运行为空）；直接返回文本或 `done(text)`。输入与输出各限 64 KiB。同一任务最多并发一次；只有活动隧道运行调度，新连接从下一个计划时间开始。在「设置 → 脚本任务」手动运行、查看结果、开启系统通知。

### 执行限制

- 脚本源码 ≤ 256 KiB（UTF-8）。
- 每次调用：16 MiB 堆、250 ms 墙钟时限；声明了 `network-hosts` 的脚本延长到 5 s。等待 storage 打开/锁也计入时限。超时后 HTTP 消息原样通过；已开始的 storage 提交可后台完成。
- 改写规则与脚本任务共享 **3 个执行槽**；250 ms 内拿不到槽的消息原样通过。
- 成功改写的请求到达源站后，响应脚本才运行。

### 现成示例

- YouTube 去广告（二进制响应）：`docs/examples/youtube-response.yaml`。接入：活动配置无 `mitm` 时复制整个示例块；已有 `mitm` 时启用、在 `ports` 保留或加入 443、`mitm.domain` 限定了域名时补入 `youtubei.googleapis.com`（空列表/省略已覆盖）、把示例的单条 `response-js-binary` 规则放在更宽的响应规则之前。该规则覆盖 `browse`、`next`、`player`、`search`、`reel/reel_watch_sequence`、`guide`、`account/get_setting`、`get_watch`。QUIC（UDP）连接绕过 MITM，需客户端走 TCP。
- 知乎文本改写（11 条响应规则）：`docs/examples/zhihu-response.yaml`，`mitm.domain` 列出五个知乎主机。
- 脚本示例与回显服务：`docs/examples/javascript.md`、`js-rewrite.yaml`、`js-jobs.yaml`、`js-echo.py`。
- 完整 MITM 文档（含逐例验证步骤）：`docs/mitm.md`。

## 校验与常见坑

1. **规则顺序**：每阶段第一条命中即生效；专用在前、通配在后；`MATCH` 最后。
2. **`enabled`**：省略即启用；`false` 保留原位停用。
3. **fake-ip 疑惑**：App 固定 `redir-host`，YAML 的 `fake-ip` 只影响校验参数；查询返回真实 IP 是预期行为。
4. **log-level 疑惑**：实时日志与会话文件只记录「日志」页所选级别（默认 warning），YAML 值被覆盖。
5. **`geodata-loader: standard`**：导入时按 `memconservative` 解析，属正常处理。
6. **正则转义**：MITM 规则 `url` 与替换 `old` 是正则，域名中的点写 `\.`；`^...$` 锚点会使带查询串或尾斜杠的 URL 不匹配。
7. **订阅覆盖**：本地编辑订阅配置后，下次自动更新（前台、距上次保存满 24 小时）覆盖本地修改，应用会提醒。
8. **校验失败不写入**：保存与合并结果都先过 mihomo 校验；报错时按提示修正字段。
9. **tun**：保持 `enable: true`，不写 `file-descriptor`；隧道地址只有 `inet6-address` 可写，IPv4 是运行时字段。
10. **脚本校验**：MITM 编辑器对 `url` / `old` 模式与脚本源码做语法检查（`libmihomo/mitm_pattern.go`）；YAML 直接编辑时以保存时校验为准。

## 编辑工作流

- **应用内**：配置页内置 YAML 编辑器；节点管理（结构化表单）；MITM 编辑器（表单 + 规则重排）；保存即校验。
- **网页编辑器**：设置 → Web UI → 网页配置编辑器（默认端口 8787，令牌保护，仅前台运行，局域网明文 HTTP）；电脑浏览器打开编辑，保存即校验。
- **订阅合并**：配置页多选合并（见 `proxycat-usage`）。
- **验证改写**：配合 `docs/examples/js-echo.py` 回显服务与 curl（走本机 `mixed-port`，默认 `7890`）；`curl --http1.1 -i` 强制 TCP 以经过 MITM。脚本任务在「设置 → 脚本任务」运行。MITM 执行详情在「日志 → MITM Logs」。

## 代码入口（核对细节用）

- 配置结构权威定义：`mihomo/config/config.go`（`RawConfig`、`RawDNS`、`RawTun`、`RawMitm`、`RawNTP`）。
- 规则类型：`mihomo/constant/rule.go`；规则解析：`mihomo/rules/parser.go`；AND/OR/NOT：`mihomo/rules/logic/`。
- 改写类型与规则字段：`mihomo/constant/rewrite.go`、`mihomo/rewrite/rewrite.go`（`RawMitmRule`）、脚本任务 `scriptjob.RawDefinition`。
- 节点协议与选项 schema：`libmihomo/proxy_schema.go`、`libmihomo/proxy_editor.go`；各协议字段见 `mihomo/adapter/outbound/*.go` 的 `proxy:` 标签。
- 组选项：`mihomo/adapter/outboundgroup/`（`group:` 标签）；provider 解析：`mihomo/adapter/provider/parser.go`。
- 校验与合并：`libmihomo/binding.go`（`Validate`）、`libmihomo/merge_profiles.go`、`libmihomo/mitm_pattern.go`。
- 模板与示例：`BundledAssets/default-profile.yaml`、`sample-profile.yaml`、`docs/examples/`（含 `youtube-ads-direct.yaml` 和 `youtube-ads-qx.yaml`）。
