# 切换到 meow-rs

本次更新会在 iOS 和 macOS 上建立独立的配置空间。内核固定为个人 fork [MMitsuha/meow-rs 的 v0.34.1](https://github.com/MMitsuha/meow-rs/tree/5ace53975cb654b8d26b7359bbe7390cb2c7ef61)。代理、代理组、DNS 和分流仍用 YAML。MITM 与模块只接受内核能完整处理的 Surge 文本。

## 升级与回退

1. 在旧版中断开 VPN，关闭自动连接，分别导出需要保留的 YAML。记录需要重加的订阅地址，单独保存自己的模块原文。订阅链接可能含有凭据，避免把它们公开分享。
2. 新版初次启动时创建直连示例。在「配置」重新添加订阅或导入本地 YAML，并手动选择生效配置。导入会生成新 UUID。旧版应用组目录中的配置、运行偏好、模块、签名身份和旧 iCloud 备份不会被导入或转换。
3. 主配置如含 `mitm`、`surge-mitm`、`module`、`modules`、`surge-modules`、`script`、`ca-p12` 或 `ca-passphrase`，需先把这些字段从副本中移除。值为 `null`、空列表或关闭状态仍会被拒绝。其他客户端的模块需自行改写为支持的 [Surge 子集](mitm.md)。
4. 先用配置体检检查目标名称，再用规则匹配测试确认实际分流。提供者缓存、GeoSite、GeoIP 或 ASN 数据不可用时，相关模拟结果不应作为确定结论。运行时仍会检查实际依赖，空规则集也按未就绪处理。
5. 进入「配置 → 模块」或单份配置的「模块」，逐份审核并启用。旧证书和授权不能继续使用。仅需要分流时，无需生成或安装证书。
6. 如需回退，先断开新版 VPN，另行导出新版编辑过的普通 YAML。使用相同签名身份和应用组覆盖安装旧版。旧版只能使用原来的数据空间，不能识别新版模块和备份。卸载应用可能移除本机文件，请提前导出。按需关闭并删除不再使用的根证书。

## 运行时约束

- 系统 Packet Tunnel 扩展负责 IPv4、IPv6、MTU 和 DNS 路由。默认全局接管，使用 `redir-host`，不开放订阅指定的代理监听端口或控制面板。原生界面与扩展通过应用组内的专用套接字通信。可选 Web 面板仅监听本机回环地址。独立网页编辑器受设置和访问令牌控制。
- 默认接管 DNS。使用 `tun.dns-mode: disabled` 时移除 `dns-hijack`，保留系统解析器。不支持 `native` 或冲突的 DNS 指令。iOS 可用 `proxycat-ios-route-mode: profile` 和 `tun.route-address` 指定非空 CIDR 列表，只接管所列地址。局部模式不替换系统 DNS。macOS 仅接受全局模式。修改系统路由后需重连。
- 配置和模块按候选版本校验，失败时不发布不完整的路由。可用内存不足可能需要重连。变更生效的配置或模块时清理旧连接与未保存的采集。已撤销的模块权限不能继续生效，如果无法安全重载，扩展会结束当前会话。
- 内置地理资源使用 `Country.mmdb`、`ASN.mmdb` 和 `geosite.dat`。代理和规则提供者使用工作目录的相对路径。不得写入 `ui/`、`capture/`、地理数据库或应用保留路径。
- 选择状态、订阅和模块授权的作用域独立。离线编辑与合并不会复制配置专属的授权。合并保留第一份配置的基础设置，同名节点和提供者采用首份定义，同名组汇总成员。新增内容重新序列化，后续文档的格式和注释可能不会保留。

## 节点支持范围

当前 Apple 构建通过内核适配器探测的表单类型包括 `direct`、`dns`、`rematch`、`ss`、`snell`、`trojan`、`vless`、`vmess`、`http`、`socks5`、`hysteria2`、`anytls`、`tuic`、`wireguard`、`masque`、`trusttunnel`。协议可被解析不代表任意参数组合或远端服务器均可连接。REALITY 分享链接未提供客户端指纹时使用 Chrome 指纹。

Tailscale 未编入当前构建。EasyTier、GOST Relay、Hysteria 1、Mieru、OpenVPN、ShadowQUIC、SSH、SSR、Sudoku 和 ZeroTier 等不在表单支持范围。内置 `REJECT` 可作分流目标，不能当成自定义节点类型。以 [适配器测试](../libmeow/src/nodes/tests.rs) 和实际配置校验为准。
