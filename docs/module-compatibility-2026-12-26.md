# 第三方模块兼容性复测 · 2026-12-26

> [!NOTE]
> 本文档为已退役的旧版 mihomo（Go）内核与旧多格式模块导入器的历史复测报告，仅作历史存档保留，数据与结论不代表当前版本的支持范围。当前版本已切换至 meow-rs（Rust）内核并仅支持原生 Surge 子集，针对本批样本的现行复测结果见 [Surge 模块与 HTTPS 改写 · 旧样本复测](mitm.md#旧样本复测)。

本轮从 27 个公开仓库取得 50 份样本，按仓库和文件路径排除了[上一轮的 90 份样本](module-compatibility-2026-12-14.md)。默认权限下，44 份能加载，其中 29 份无警告，15 份有警告。仅在内存中允许分流和 Hosts 后，46 份能加载，其中 34 份无警告。对 27 份模块做了 60 次请求回放，39 次原本就符合预期，另有 11 次在修复后符合预期。

| 格式 | 样本 | 原版加载 | 复测加载 | 其中无警告 | 允许分流后加载 | 原版回放 | 复测回放 |
|---|---:|---:|---:|---:|---:|---:|---:|
| Surge | 14 | 13 | 13 | 8 | 13 | 10/14 | 13/14 |
| Loon | 10 | 9 | 9 | 4 | 9 | 7/11 | 10/11 |
| Quantumult X | 15 | 13 | 13 | 11 | 14 | 10/19 | 14/19 |
| Stash | 11 | 8 | 9 | 6 | 10 | 12/16 | 13/16 |
| 合计 | 50 | 43 | 44 | 29 | 46 | 39/60 | 50/60 |

## 测试方法

- 以 `456497d` 为基线，两次都使用同一批原始文件和依赖缓存。新导入器发现 71 个不同的脚本地址，取得 67 份。每个模块独立预览、补齐可用依赖、重新编译、读取启用的模块清单，再用 mihomo 构建作用域和任务。只有至少生成一条可用规则、任务、面板、分流或 Hosts 映射才算加载成功。
- 两次加载测试都使用临时配置，其中有一个名为 `PROXY` 的本地示例组。第二次开启分流和 Hosts 权限，并解析合并后的规则。未修改系统 VPN、用户配置或主机映射。警告包括权限不足、个别语法不支持、规则被跳过和功能降级。模块可加载仅表明至少有一项功能可用。
- 回放使用模拟请求和响应，按默认权限逐例检查状态码、完整的 `Location`、实际请求 URL、头字段、正文或预期无改写。50 次通过包括 45 次预期改写和 5 次禁用或排除对照。另有 23 份模块只检查加载。未使用真实账号或 VPN 流量，未向样本中的业务服务发请求。
- `DebugModule` 禁用脚本联网、持久化和控制代理。对文本预览无法执行的 8 次非脚本操作，先检查命中，再将该规则与模拟请求和响应交给内核处理器，覆盖 5 次 jq、2 次图片应答和 1 次跨域透明改址。测试通过临时 Go overlay 构造内存会话，未改动 mihomo 子模块。

## 未加载的样本

| 编号 | 结果 | 原因 |
|---|---|---|
| qx-02、stash-08 | 需分流权限 | 仅含分流或 Hosts。允许后分别产生 8 条分流，以及 6 条分流和 6 项 Hosts 映射。 |
| ln07 | 缺少依赖 | 3 个外部脚本下载返回 HTTP 403。 |
| qx-08 | 缺少依赖 | 引用的一份脚本下载返回 HTTP 404。 |
| sg13 | 无可执行项 | 以通用网络设置和默认端口排除为主。固定端口排除不能扩展为跨模块、全端口的绕过规则。 |
| stash-07 | 无可执行项 | 只有依赖 Stash 脚本表达式的全局 QUIC 分流。导入器不会将其改为拦截所有 UDP 443 流量。 |

## 10 次回放未通过

| 编号 | 次数 | 观察结果 |
|---|---:|---|
| qx-01 | 2 | [原始示例](https://raw.githubusercontent.com/crossutility/Quantumult-X/master/sample-import-rewrite.snippet)的两条规则指向明文 HTTP 裸域，声明的主机列表没有授权该明文入口。 |
| qx-04、qx-14 | 2 | 分别测试了未列入模块主机范围的域名和 IPv4 地址。保留原始范围。 |
| ln10 | 1 | 明文端口 8080 在作用域内，原始 URL 正则没有匹配带端口的地址。同路径使用默认端口时返回预期的 404。 |
| stash-10 | 1 | XML 规则把正则中的点、星号和问号转义成了字面量。URL 命中，但测试正文未改变。 |
| sg03、stash-11 | 2 | 脚本在模拟环境执行报错。sg03 先前的请求头改写已成功，整次请求仍计为未通过。 |
| qx-11、stash-05 | 2 | 一个脚本调用了离线禁用的接口，另一个触发了预览的敏感内容检查。保留两项保护。 |

## 已验证的兼容范围

- Surge 和 Loon 的 `Map Local` 支持空格、逗号分隔的选项，保留 JSON 中的引号、空格与注释字符。支持 [Surge 行尾条件](https://manual.nssurge.com/profile/requirement.html)中参数与字符串的相等、不等比较。无法解释的条件会跳过整行并告警。
- Loon 支持[官方参数样例](https://raw.githubusercontent.com/Loon0x00/LoonExampleConfig/master/Plugin/Plugin_Arg.plugin)使用的类型化参数与脚本开关，以及反引号、条件模拟响应和附加头。旧式参数声明可以在模块文本中替换，未验证脚本通过持久化存储读取旧参数的行为。
- Quantumult X 302 和 307 保留未匹配的 URL 片段，头字段位于首行时也能改写。仅为固定 HTTPS 来源支持在请求首行末尾追加简单查询参数。Stash 固定前缀透明改址保留后续路径和查询串，`tiles` 可映射为独立面板。
- [Surge 的扩展匹配](https://manual.nssurge.com/rules/overview.html)仅按当前主机判断，不额外尝试其他 SNI 或 HTTP Host。否定条件下会跳过无法等价处理的规则。分流的 `REJECT-NO-DROP` 映射到 `REJECT` 并提示。Loon 未指定策略的分流要求配置中存在同名 `PROXY` 出口。

## 离线回归

18 个 Go 回归测试覆盖样本中的导入语法与改写结果。另有 7 个端到端测试使用自编脚本、示例域名、临时文件和本机服务，不下载下表中的第三方文件。端到端用例与前面 60 次公开样本回放分开统计。

| 测试入口 | 新增用例 | 验证内容 |
|---|---:|---|
| [HTTPS 代理](../libmihomo/e2e_external_module_proxy_test.go) | 1 | 启动真实内核，通过回环代理发送 14 次 HTTPS 请求。检查四种格式的规则优先级、重定向地址、头字段、正文和上游访问次数。缺少脚本时拒绝重载，原有脚本和重定向继续生效。 |
| [命令通道](../libmihomo/e2e_command_ipc_test.go) | 1 | 通过 Unix Socket 列出并执行共用脚本的两个 Stash 面板，验证旧缓存、编译失败、模块停用及重新启用后的任务 ID。 |
| [Swift 模块工作流](../Tests/LibraryTests/ModuleMitmWorkflowE2ETests.swift) | 3 | 从宿主实际写出的模块清单验证分流授权与配置组、Loon 脚本开关和参数类型、Stash 资源去重与自动更新复核。 |
| [iOS 模块界面](../Tests/PcatUITests/ModulesUITests.swift) | 2 | 从界面粘贴、保存并重启应用，核对 QX 调试结果与域名范围、Stash 面板参数和开关状态。测试结束后删除各自创建的模块。 |

在仓库根目录运行以下命令。Swift 和界面测试需要按[构建说明](build.md)准备工程、内核和模拟器，可按本机设备调整 `--destination`。

```sh
(cd libmihomo && go test -count=1 -run '^TestRealWorld|^TestE2E(ExternalModuleProxyReload|CommandIPCStashPanelReload)$' .)
(cd libmihomo && go test -race -count=3 -run '^(TestMixedPortAccessPolicyReload|TestE2EExternalModuleProxyReload)$' .)
(cd libmihomo && go test -race -count=1 ./...)
(cd libmihomo && go test -race -count=1 -tags='with_gvisor with_low_memory' ./...)
python3 build.py test macos --only ModuleMitmWorkflowE2ETests
python3 build.py test sim --destination 'platform=iOS Simulator,name=iPhone 17,OS=26.5' --ui \
  --only ModulesUITests/testQuantumultXRedirectAfterRelaunchE2E \
  --only ModulesUITests/testStashTilesUseSavedParametersAfterRelaunchE2E
```

在 mihomo `bd34c235` 上，Go 竞态检测曾发现全局 `mixed-port` 接受新连接时与热重载并发读写入站地址列表。修复后，HTTPS 测试直接使用 `127.0.0.1` 上的全局 `mixed-port`，重载前后保持端口不变。另有[入站策略测试](../libmihomo/tunnel_lifecycle_test.go)验证拒绝规则优先于免认证规则、局部更新保留未指定的列表，以及完整重载清除已移除的免认证规则。

## 样本记录

链接指向采集来源，分支内容及依赖可能变化。摘要为本次原始文件的 SHA-256 前 12 位。“有警告”仍计入已加载。回放列为通过次数与用例数，横线表示未回放。

| 编号 | 样本 | 摘要 | 默认权限 | 允许分流 | 回放 |
|---|---|---|---|---|---:|
| sg01 | [kokoryh/bilibili.sgmodule](https://raw.githubusercontent.com/kokoryh/sparkle/master/release/surge/module/bilibili.sgmodule) | `0e75bab39dc7` | 有警告 | 有警告 | 2/2 |
| sg02 | [Maasea/YouTube.Enhance.sgmodule](https://raw.githubusercontent.com/Maasea/sgmodule/master/YouTube.Enhance.sgmodule) | `9c7464733c54` | 无警告 | 无警告 | — |
| sg03 | [Maasea/Bilibili.Helper.sgmodule](https://raw.githubusercontent.com/Maasea/sgmodule/master/Bilibili.Helper.sgmodule) | `b36c490e8363` | 有警告 | 无警告 | 1/2 |
| sg04 | [Sub-Store/Surge.sgmodule](https://raw.githubusercontent.com/sub-store-org/Sub-Store/master/config/Surge.sgmodule) | `cebcf2115a8a` | 无警告 | 无警告 | — |
| sg05 | [flylocus/Tailscale-Panel.sgmodule](https://raw.githubusercontent.com/flylocus/surge-tailscale-panel/main/Tailscale-Panel.sgmodule) | `f6b69f622342` | 无警告 | 无警告 | — |
| sg06 | [HotKids/ip-security-panel.sgmodule](https://raw.githubusercontent.com/HotKids/Rules/master/Surge/Module/Pannel/ip-security-panel.sgmodule) | `a02a03890dd1` | 无警告 | 无警告 | — |
| sg07 | [HotKids/Weibo.sgmodule](https://raw.githubusercontent.com/HotKids/Rules/master/Surge/Module/Weibo.sgmodule) | `a83971c402db` | 有警告 | 无警告 | 3/3 |
| sg08 | [HotKids/BlockAds.sgmodule](https://raw.githubusercontent.com/HotKids/Rules/master/Surge/Module/BlockAds.sgmodule) | `52e24fce408c` | 有警告 | 有警告 | 4/4 |
| sg09 | [VirgilClyne/Cloudflare.1.1.1.1.sgmodule](https://raw.githubusercontent.com/VirgilClyne/Cloudflare/main/modules/Cloudflare.1.1.1.1.sgmodule) | `8f9903fed0a2` | 有警告 | 有警告 | — |
| sg10 | [chavyleung/boxjs.rewrite.surge.sgmodule](https://raw.githubusercontent.com/chavyleung/scripts/master/box/rewrite/boxjs.rewrite.surge.sgmodule) | `dde7ad18fbb5` | 无警告 | 无警告 | — |
| sg11 | [zZPiglet/ChangeUA.sgmodule](https://raw.githubusercontent.com/zZPiglet/Task/master/ChangeUA.sgmodule) | `06b0cd6c24a3` | 无警告 | 无警告 | 3/3 |
| sg12 | [Peng-YM/auto-policy.sgmodule](https://raw.githubusercontent.com/Peng-YM/QuanX/master/Tools/AutoPolicy/auto-policy.sgmodule) | `32ea3613e3c3` | 无警告 | 无警告 | — |
| sg13 | [VirgilClyne/General.sgmodule](https://raw.githubusercontent.com/VirgilClyne/GetSomeFries/main/sgmodule/General.sgmodule) | `dab26ed80dde` | 无可执行项 | 无可执行项 | — |
| sg14 | [githubdulong/Surge_Qx.sgmodule](https://raw.githubusercontent.com/githubdulong/Script/master/Surge/Surge_Qx.sgmodule) | `600e5a53a74a` | 无警告 | 无警告 | — |
| ln01 | [kokoryh/bilibili.lpx](https://raw.githubusercontent.com/kokoryh/sparkle/master/release/loon/plugin/bilibili.lpx) | `1b85881fc246` | 有警告 | 有警告 | 5/5 |
| ln02 | [Sub-Store/Loon.plugin](https://raw.githubusercontent.com/sub-store-org/Sub-Store/master/config/Loon.plugin) | `fe9ed6a258e5` | 有警告 | 有警告 | — |
| ln03 | [Loon0x00/Plugin_Arg.plugin](https://raw.githubusercontent.com/Loon0x00/LoonExampleConfig/master/Plugin/Plugin_Arg.plugin) | `fd563685e171` | 无警告 | 无警告 | — |
| ln04 | [Loon0x00/Plugin_Example2.plugin](https://raw.githubusercontent.com/Loon0x00/LoonExampleConfig/master/Plugin/Plugin_Example2.plugin) | `11c2224fdf35` | 有警告 | 有警告 | — |
| ln05 | [Loon0x00/Plugin_Example4.plugin](https://raw.githubusercontent.com/Loon0x00/LoonExampleConfig/master/Plugin/Plugin_Example4.plugin) | `38223e13e843` | 无警告 | 无警告 | — |
| ln06 | [Tartarus2014/Google.lpx](https://raw.githubusercontent.com/Tartarus2014/Loon-Script/master/Plugin/Google.lpx) | `4162856bdfa3` | 无警告 | 无警告 | 1/1 |
| ln07 | [Tartarus2014/MediaCheck.lpx](https://raw.githubusercontent.com/Tartarus2014/Loon-Script/master/Plugin/MediaCheck.lpx) | `6bf66635c891` | 缺依赖 | 缺依赖 | — |
| ln08 | [Semporia/TikTok.plugin](https://raw.githubusercontent.com/Semporia/TikTok-Unlock/master/Loon/TikTok.plugin) | `d4d968ca0091` | 有警告 | 有警告 | 1/1 |
| ln09 | [DualSubs/Spotify.Transcripts.plugin](https://raw.githubusercontent.com/DualSubs/Spotify/main/modules/DualSubs.Spotify.Transcripts.plugin) | `3fc3cc948926` | 无警告 | 无警告 | — |
| ln10 | [VirgilClyne/HTTPDNS.Block.plugin](https://raw.githubusercontent.com/VirgilClyne/GetSomeFries/main/plugin/HTTPDNS.Block.plugin) | `67a18f34c579` | 有警告 | 无警告 | 3/4 |
| qx-01 | [crossutility/sample-import-rewrite.snippet](https://raw.githubusercontent.com/crossutility/Quantumult-X/master/sample-import-rewrite.snippet) | `2bd238342baa` | 无警告 | 无警告 | 1/3 |
| qx-02 | [crossutility/filter.snippet](https://raw.githubusercontent.com/crossutility/Quantumult-X/master/filter.snippet) | `1e6fc5e4e169` | 需授权 | 有警告 | — |
| qx-03 | [Orz-3/Orz-3.conf](https://raw.githubusercontent.com/Orz-3/QuantumultX/master/Orz-3.conf) | `9f934a4528ba` | 有警告 | 有警告 | 1/1 |
| qx-04 | [NobyDa/Rewrite_lhie1.conf](https://raw.githubusercontent.com/NobyDa/Script/master/QuantumultX/Rewrite_lhie1.conf) | `8c465ea6c225` | 无警告 | 无警告 | 2/3 |
| qx-05 | [NobyDa/TestFlightDownload.conf](https://raw.githubusercontent.com/NobyDa/Script/master/QuantumultX/TestFlightDownload.conf) | `4561f0b240b7` | 无警告 | 无警告 | — |
| qx-06 | [zZPiglet/ChangeUA.conf](https://raw.githubusercontent.com/zZPiglet/Task/master/ChangeUA.conf) | `89abb7f3dbe7` | 无警告 | 无警告 | 1/1 |
| qx-07 | [zZPiglet/noredirect.conf](https://raw.githubusercontent.com/zZPiglet/Task/master/noredirect.conf) | `13a712e6c9a9` | 无警告 | 无警告 | 2/2 |
| qx-08 | [zZPiglet/TaskCookie.conf](https://github.com/zZPiglet/Task) | `0cb2f9f5d3f3` | 缺依赖 | 缺依赖 | — |
| qx-09 | [chxm1023/YouTube_cc.conf](https://raw.githubusercontent.com/chxm1023/Rewrite/main/YouTube_cc.conf) | `b3af51694e34` | 无警告 | 无警告 | 1/1 |
| qx-10 | [Semporia/TikTok-US.conf](https://raw.githubusercontent.com/Semporia/TikTok-Unlock/master/Quantumult-X/TikTok-US.conf) | `f9f6e7dfd5ab` | 无警告 | 无警告 | 2/2 |
| qx-11 | [chavyleung/boxjs.rewrite.quanx.conf](https://raw.githubusercontent.com/chavyleung/scripts/master/box/rewrite/boxjs.rewrite.quanx.conf) | `39bbc0116893` | 无警告 | 无警告 | 0/1 |
| qx-12 | [ddgksf2013/EmbyPlugin.conf](https://github.com/ddgksf2013/Rewrite) | `824574695e2c` | 无警告 | 无警告 | — |
| qx-13 | [ddgksf2013/WeChat.conf](https://raw.githubusercontent.com/ddgksf2013/Rewrite/master/AdBlock/WeChat.conf) | `5da780f3beb9` | 无警告 | 无警告 | 1/1 |
| qx-14 | [VirgilClyne/HTTPDNS.Block.snippet](https://raw.githubusercontent.com/VirgilClyne/GetSomeFries/main/snippet/HTTPDNS.Block.snippet) | `5f50648394e9` | 无警告 | 无警告 | 1/2 |
| qx-15 | [ddgksf2013/WeiboAds.conf](https://raw.githubusercontent.com/ddgksf2013/Rewrite/master/AdBlock/WeiboAds.conf) | `9cc47e68231a` | 有警告 | 有警告 | 2/2 |
| stash-01 | [NSRingo/iRingo.WeatherKit.Rewrite.stoverride](https://raw.githubusercontent.com/NSRingo/WeatherKit/main/modules/iRingo.WeatherKit.Rewrite.stoverride) | `3687921d5de2` | 有警告 | 有警告 | 1/1 |
| stash-02 | [Biliverse/BiliBili.ADBlock.Workers.stoverride](https://raw.githubusercontent.com/Biliverse/ADBlock/main/modules/BiliBili.ADBlock.Workers.stoverride) | `025780ee23c6` | 无警告 | 无警告 | 2/2 |
| stash-03 | [VirgilClyne/HTTPDNS.Block.stoverride](https://raw.githubusercontent.com/VirgilClyne/GetSomeFries/main/stoverride/HTTPDNS.Block.stoverride) | `8c3510bc95f5` | 有警告 | 无警告 | 3/3 |
| stash-04 | [sub-store-org/Stash.stoverride](https://raw.githubusercontent.com/sub-store-org/Sub-Store/master/config/Stash.stoverride) | `c033d75104a3` | 无警告 | 无警告 | — |
| stash-05 | [Script-Hub-Org/script-hub.stash.stoverride](https://raw.githubusercontent.com/Script-Hub-Org/Script-Hub/main/modules/script-hub.stash.stoverride) | `8e1e1436f862` | 无警告 | 无警告 | 0/1 |
| stash-06 | [Z1rconium/media-unlock.stoverride](https://raw.githubusercontent.com/Z1rconium/stash-override/main/media-unlock/media-unlock.stoverride) | `c06da9540eea` | 无警告 | 无警告 | — |
| stash-07 | [kamingchan/reject-quic.stoverride](https://raw.githubusercontent.com/kamingchan/snippet/main/override/reject-quic.stoverride) | `035152aecdfa` | 无可执行项 | 无可执行项 | — |
| stash-08 | [kamingchan/apple-accelerated-download.stoverride](https://raw.githubusercontent.com/kamingchan/snippet/main/override/apple-accelerated-download.stoverride) | `82b9be4ac1a4` | 需授权 | 无警告 | — |
| stash-09 | [Infatuation-Fei/YouTubeAdblock.stoverride](https://raw.githubusercontent.com/Infatuation-Fei/rule/main/Stash/Override/Rewrite/YouTubeAdblock.stoverride) | `402bac9a5a44` | 无警告 | 无警告 | 3/3 |
| stash-10 | [Repcz/Remove_ads_by_keli.stoverride](https://raw.githubusercontent.com/Repcz/Tool/X/Stash/Override/Kelee/Remove_ads_by_keli.stoverride) | `85814db86872` | 有警告 | 有警告 | 4/5 |
| stash-11 | [VirgilClyne/Fries.TikTok.stoverride](https://raw.githubusercontent.com/VirgilClyne/GetSomeFries/main/modules/Fries.TikTok.stoverride) | `c1160b6656c1` | 无警告 | 无警告 | 0/1 |
