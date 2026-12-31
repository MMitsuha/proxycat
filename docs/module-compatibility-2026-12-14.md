# ProxyCat 第三方模块实测 · 2026-12-14

> [!NOTE]
> 本文档为已退役的旧版 mihomo（Go）内核与旧多格式模块导入器的历史实测报告，仅作历史存档保留，数据与结论不代表当前版本的支持范围。当前版本已切换至 meow-rs（Rust）内核并仅支持原生 Surge 子集，针对本批样本的现行复测结果见 [Surge 模块与 HTTPS 改写 · 旧样本复测](mitm.md#旧样本复测)。

从 11 个公开仓库下载 90 份固定版本的模块和 35 份依赖资源，其中 34 份资源下载成功。使用工作区的 libmihomo 编译器、模块清单加载器与 mihomo 改写处理器。每份独立加载，未使用真实账号或 VPN 流量，也未向目标业务服务发送请求。下载的脚本仅选取部分在无联网授权的环境用模拟数据执行。

- 默认权限：首轮 74 份可加载；修复后 88 份，其中 66 份无解析警告，22 份带警告。45 份模块做了 53 个请求回放，52 个通过。没有请求用例的样本不计入行为通过数。
- 仅在内存构造配置时打开分流和 Hosts 授权：77 份无警告，11 份有警告。没有向系统安装分流。该组用于区分权限导致的跳过和语法问题。
- m017 引用的[脚本](https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/script/smzdm/smzdm_remove_ads.js)下载返回 HTTP 404；m077 仅含主机列表，没有可执行规则。m075 第 1 个回放 URL 未命中；把原始模式中 `com.\cn` 仅在独立副本改为 `com\.cn` 后，两个请求均通过。对照未计入原始成绩。
- 可加载指离线预览、补齐资源、编译、读取模块清单、构建作用域后至少有规则、任务、有效分流或面板。并非判定全部规则正确。回放使用内存请求及模拟响应，检查主机、端口、HTTP 状态码、重定向地址或正文。另有独立的明文 HTTP 作用域与 TLS 隔离回归测试。

| 格式 | 数量 | 首轮可加载 | 复测无警告 | 复测有警告 | 回放通过/总数 |
|---|---:|---:|---:|---:|---:|
| Surge | 18 | 15 | 12 | 6 | 11/11 |
| Loon | 21 | 16 | 14 | 7 | 14/14 |
| Quantumult X | 32 | 27 | 27 | 4 | 12/12 |
| Stash | 19 | 16 | 13 | 5 | 15/16 |

## 固定来源和结果

| 编号 | 样本（点开源码） | 格式 | 首轮 | 复测 | 授权分流复测 | 回放通过/总数 |
|---|---|---|---|---|---|---|
| m001 | [blackmatrix7/Advertising.sgmodule](https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/0b6897dc17e0c513d25449c935a9694818e32f0c/rewrite/Surge/Advertising/Advertising.sgmodule) | Surge | 有警告 | 有警告 | 有警告 | 未回放 |
| m002 | [blackmatrix7/AdvertisingLite.sgmodule](https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/0b6897dc17e0c513d25449c935a9694818e32f0c/rewrite/Surge/AdvertisingLite/AdvertisingLite.sgmodule) | Surge | 未加载 | 无警告 | 无警告 | 1/1 |
| m003 | [blackmatrix7/AdvertisingScript.sgmodule](https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/0b6897dc17e0c513d25449c935a9694818e32f0c/rewrite/Surge/AdvertisingScript/AdvertisingScript.sgmodule) | Surge | 未加载 | 有警告 | 无警告 | 1/1 |
| m004 | [blackmatrix7/BlockHTTPDNS.sgmodule](https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/0b6897dc17e0c513d25449c935a9694818e32f0c/rewrite/Surge/BlockHTTPDNS/BlockHTTPDNS.sgmodule) | Surge | 有警告 | 有警告 | 无警告 | 未回放 |
| m005 | [blackmatrix7/Redirect.sgmodule](https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/0b6897dc17e0c513d25449c935a9694818e32f0c/rewrite/Surge/Redirect/Redirect.sgmodule) | Surge | 无警告 | 无警告 | 无警告 | 1/1 |
| m006 | [blackmatrix7/SafeRedirect.sgmodule](https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/0b6897dc17e0c513d25449c935a9694818e32f0c/rewrite/Surge/SafeRedirect/SafeRedirect.sgmodule) | Surge | 无警告 | 无警告 | 无警告 | 1/1 |
| m007 | [blackmatrix7/Upgrade.sgmodule](https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/0b6897dc17e0c513d25449c935a9694818e32f0c/rewrite/Surge/Upgrade/Upgrade.sgmodule) | Surge | 有警告 | 无警告 | 无警告 | 2/2 |
| m008 | [blackmatrix7/Advertising.plugin](https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/0b6897dc17e0c513d25449c935a9694818e32f0c/rewrite/Loon/Advertising/Advertising.plugin) | Loon | 有警告 | 有警告 | 有警告 | 未回放 |
| m009 | [blackmatrix7/AdvertisingLite.plugin](https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/0b6897dc17e0c513d25449c935a9694818e32f0c/rewrite/Loon/AdvertisingLite/AdvertisingLite.plugin) | Loon | 未加载 | 无警告 | 无警告 | 1/1 |
| m010 | [blackmatrix7/AdvertisingScript.plugin](https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/0b6897dc17e0c513d25449c935a9694818e32f0c/rewrite/Loon/AdvertisingScript/AdvertisingScript.plugin) | Loon | 未加载 | 有警告 | 无警告 | 1/1 |
| m011 | [blackmatrix7/BlockHTTPDNS.plugin](https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/0b6897dc17e0c513d25449c935a9694818e32f0c/rewrite/Loon/BlockHTTPDNS/BlockHTTPDNS.plugin) | Loon | 有警告 | 有警告 | 无警告 | 未回放 |
| m012 | [blackmatrix7/Redirect.plugin](https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/0b6897dc17e0c513d25449c935a9694818e32f0c/rewrite/Loon/Redirect/Redirect.plugin) | Loon | 无警告 | 无警告 | 无警告 | 1/1 |
| m013 | [blackmatrix7/SafeRedirect.plugin](https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/0b6897dc17e0c513d25449c935a9694818e32f0c/rewrite/Loon/SafeRedirect/SafeRedirect.plugin) | Loon | 无警告 | 无警告 | 无警告 | 1/1 |
| m014 | [blackmatrix7/Upgrade.plugin](https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/0b6897dc17e0c513d25449c935a9694818e32f0c/rewrite/Loon/Upgrade/Upgrade.plugin) | Loon | 有警告 | 无警告 | 无警告 | 2/2 |
| m015 | [blackmatrix7/Advertising.conf](https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/0b6897dc17e0c513d25449c935a9694818e32f0c/rewrite/QuantumultX/Advertising/Advertising.conf) | Quantumult X | 有警告 | 无警告 | 无警告 | 未回放 |
| m016 | [blackmatrix7/AdvertisingLite.conf](https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/0b6897dc17e0c513d25449c935a9694818e32f0c/rewrite/QuantumultX/AdvertisingLite/AdvertisingLite.conf) | Quantumult X | 未加载 | 无警告 | 无警告 | 1/1 |
| m017 | [blackmatrix7/AdvertisingScript.conf](https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/0b6897dc17e0c513d25449c935a9694818e32f0c/rewrite/QuantumultX/AdvertisingScript/AdvertisingScript.conf) | Quantumult X | 缺依赖 | 缺依赖 | 缺依赖 | 未回放 |
| m018 | [blackmatrix7/BlockHTTPDNS.conf](https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/0b6897dc17e0c513d25449c935a9694818e32f0c/rewrite/QuantumultX/BlockHTTPDNS/BlockHTTPDNS.conf) | Quantumult X | 无警告 | 无警告 | 无警告 | 未回放 |
| m019 | [blackmatrix7/Redirect.conf](https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/0b6897dc17e0c513d25449c935a9694818e32f0c/rewrite/QuantumultX/Redirect/Redirect.conf) | Quantumult X | 无警告 | 无警告 | 无警告 | 1/1 |
| m020 | [blackmatrix7/SafeRedirect.conf](https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/0b6897dc17e0c513d25449c935a9694818e32f0c/rewrite/QuantumultX/SafeRedirect/SafeRedirect.conf) | Quantumult X | 无警告 | 无警告 | 无警告 | 1/1 |
| m021 | [blackmatrix7/Upgrade.conf](https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/0b6897dc17e0c513d25449c935a9694818e32f0c/rewrite/QuantumultX/Upgrade/Upgrade.conf) | Quantumult X | 有警告 | 无警告 | 无警告 | 2/2 |
| m022 | [blackmatrix7/Advertising.stoverride](https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/0b6897dc17e0c513d25449c935a9694818e32f0c/rewrite/Stash/Advertising/Advertising.stoverride) | Stash | 有警告 | 有警告 | 有警告 | 未回放 |
| m023 | [blackmatrix7/AdvertisingLite.stoverride](https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/0b6897dc17e0c513d25449c935a9694818e32f0c/rewrite/Stash/AdvertisingLite/AdvertisingLite.stoverride) | Stash | 未加载 | 无警告 | 无警告 | 1/1 |
| m024 | [blackmatrix7/AdvertisingScript.stoverride](https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/0b6897dc17e0c513d25449c935a9694818e32f0c/rewrite/Stash/AdvertisingScript/AdvertisingScript.stoverride) | Stash | 未加载 | 有警告 | 无警告 | 1/1 |
| m025 | [blackmatrix7/BlockHTTPDNS.stoverride](https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/0b6897dc17e0c513d25449c935a9694818e32f0c/rewrite/Stash/BlockHTTPDNS/BlockHTTPDNS.stoverride) | Stash | 有警告 | 有警告 | 无警告 | 未回放 |
| m026 | [blackmatrix7/Redirect.stoverride](https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/0b6897dc17e0c513d25449c935a9694818e32f0c/rewrite/Stash/Redirect/Redirect.stoverride) | Stash | 无警告 | 无警告 | 无警告 | 1/1 |
| m027 | [blackmatrix7/SafeRedirect.stoverride](https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/0b6897dc17e0c513d25449c935a9694818e32f0c/rewrite/Stash/SafeRedirect/SafeRedirect.stoverride) | Stash | 无警告 | 无警告 | 无警告 | 1/1 |
| m028 | [blackmatrix7/Upgrade.stoverride](https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/0b6897dc17e0c513d25449c935a9694818e32f0c/rewrite/Stash/Upgrade/Upgrade.stoverride) | Stash | 有警告 | 无警告 | 无警告 | 2/2 |
| m029 | [app2smile/adsense.sgmodule](https://raw.githubusercontent.com/app2smile/rules/df6366a7024e0b3f0aa3510c5b791eea6f3cba89/module/adsense.sgmodule) | Surge | 无警告 | 无警告 | 无警告 | 1/1 |
| m030 | [app2smile/adsense.plugin](https://raw.githubusercontent.com/app2smile/rules/df6366a7024e0b3f0aa3510c5b791eea6f3cba89/plugin/adsense.plugin) | Loon | 无警告 | 无警告 | 无警告 | 1/1 |
| m031 | [app2smile/baidu-no-redirect.sgmodule](https://raw.githubusercontent.com/app2smile/rules/df6366a7024e0b3f0aa3510c5b791eea6f3cba89/module/baidu-no-redirect.sgmodule) | Surge | 无警告 | 无警告 | 无警告 | 1/1 |
| m032 | [app2smile/baidu-no-redirect.plugin](https://raw.githubusercontent.com/app2smile/rules/df6366a7024e0b3f0aa3510c5b791eea6f3cba89/plugin/baidu-no-redirect.plugin) | Loon | 无警告 | 无警告 | 无警告 | 1/1 |
| m033 | [app2smile/bilibili.sgmodule](https://raw.githubusercontent.com/app2smile/rules/df6366a7024e0b3f0aa3510c5b791eea6f3cba89/module/bilibili.sgmodule) | Surge | 无警告 | 无警告 | 无警告 | 未回放 |
| m034 | [app2smile/bilibili.plugin](https://raw.githubusercontent.com/app2smile/rules/df6366a7024e0b3f0aa3510c5b791eea6f3cba89/plugin/bilibili.plugin) | Loon | 无警告 | 无警告 | 无警告 | 未回放 |
| m035 | [app2smile/qidian.sgmodule](https://raw.githubusercontent.com/app2smile/rules/df6366a7024e0b3f0aa3510c5b791eea6f3cba89/module/qidian.sgmodule) | Surge | 无警告 | 无警告 | 无警告 | 未回放 |
| m036 | [app2smile/qidian.plugin](https://raw.githubusercontent.com/app2smile/rules/df6366a7024e0b3f0aa3510c5b791eea6f3cba89/plugin/qidian.plugin) | Loon | 无警告 | 无警告 | 无警告 | 未回放 |
| m037 | [app2smile/qqnews.sgmodule](https://raw.githubusercontent.com/app2smile/rules/df6366a7024e0b3f0aa3510c5b791eea6f3cba89/module/qqnews.sgmodule) | Surge | 无警告 | 无警告 | 无警告 | 未回放 |
| m038 | [app2smile/qqnews.plugin](https://raw.githubusercontent.com/app2smile/rules/df6366a7024e0b3f0aa3510c5b791eea6f3cba89/plugin/qqnews.plugin) | Loon | 无警告 | 无警告 | 无警告 | 未回放 |
| m039 | [app2smile/tieba.sgmodule](https://raw.githubusercontent.com/app2smile/rules/df6366a7024e0b3f0aa3510c5b791eea6f3cba89/module/tieba.sgmodule) | Surge | 有警告 | 有警告 | 有警告 | 未回放 |
| m040 | [app2smile/tieba.plugin](https://raw.githubusercontent.com/app2smile/rules/df6366a7024e0b3f0aa3510c5b791eea6f3cba89/plugin/tieba.plugin) | Loon | 有警告 | 有警告 | 有警告 | 未回放 |
| m041 | [app2smile/vgtime.sgmodule](https://raw.githubusercontent.com/app2smile/rules/df6366a7024e0b3f0aa3510c5b791eea6f3cba89/module/vgtime.sgmodule) | Surge | 未加载 | 无警告 | 无警告 | 1/1 |
| m042 | [app2smile/vgtime.plugin](https://raw.githubusercontent.com/app2smile/rules/df6366a7024e0b3f0aa3510c5b791eea6f3cba89/plugin/vgtime.plugin) | Loon | 未加载 | 无警告 | 无警告 | 1/1 |
| m043 | [app2smile/zhihu.sgmodule](https://raw.githubusercontent.com/app2smile/rules/df6366a7024e0b3f0aa3510c5b791eea6f3cba89/module/zhihu.sgmodule) | Surge | 有警告 | 有警告 | 有警告 | 未回放 |
| m044 | [app2smile/zhihu.plugin](https://raw.githubusercontent.com/app2smile/rules/df6366a7024e0b3f0aa3510c5b791eea6f3cba89/plugin/zhihu.plugin) | Loon | 有警告 | 有警告 | 有警告 | 未回放 |
| m045 | [app2smile/adsense.conf](https://raw.githubusercontent.com/app2smile/rules/df6366a7024e0b3f0aa3510c5b791eea6f3cba89/module/adsense.conf) | Quantumult X | 无警告 | 无警告 | 无警告 | 1/1 |
| m046 | [app2smile/bilibili-qx.conf](https://raw.githubusercontent.com/app2smile/rules/df6366a7024e0b3f0aa3510c5b791eea6f3cba89/module/bilibili-qx.conf) | Quantumult X | 无警告 | 无警告 | 无警告 | 未回放 |
| m047 | [app2smile/bilibili.stoverride](https://raw.githubusercontent.com/app2smile/rules/df6366a7024e0b3f0aa3510c5b791eea6f3cba89/module/bilibili.stoverride) | Stash | 无警告 | 无警告 | 无警告 | 未回放 |
| m048 | [app2smile/qidian.conf](https://raw.githubusercontent.com/app2smile/rules/df6366a7024e0b3f0aa3510c5b791eea6f3cba89/module/qidian.conf) | Quantumult X | 无警告 | 无警告 | 无警告 | 未回放 |
| m049 | [app2smile/qqnews.conf](https://raw.githubusercontent.com/app2smile/rules/df6366a7024e0b3f0aa3510c5b791eea6f3cba89/module/qqnews.conf) | Quantumult X | 无警告 | 无警告 | 无警告 | 未回放 |
| m050 | [app2smile/tieba-qx.conf](https://raw.githubusercontent.com/app2smile/rules/df6366a7024e0b3f0aa3510c5b791eea6f3cba89/module/tieba-qx.conf) | Quantumult X | 无警告 | 无警告 | 无警告 | 未回放 |
| m051 | [app2smile/tieba.stoverride](https://raw.githubusercontent.com/app2smile/rules/df6366a7024e0b3f0aa3510c5b791eea6f3cba89/module/tieba.stoverride) | Stash | 无警告 | 无警告 | 无警告 | 未回放 |
| m052 | [app2smile/vgtime.conf](https://raw.githubusercontent.com/app2smile/rules/df6366a7024e0b3f0aa3510c5b791eea6f3cba89/module/vgtime.conf) | Quantumult X | 未加载 | 无警告 | 无警告 | 1/1 |
| m053 | [app2smile/zhihu.conf](https://raw.githubusercontent.com/app2smile/rules/df6366a7024e0b3f0aa3510c5b791eea6f3cba89/module/zhihu.conf) | Quantumult X | 无警告 | 无警告 | 无警告 | 未回放 |
| m054 | [ddgksf2013/AmapAds.conf](https://raw.githubusercontent.com/ddgksf2013/Rewrite/dc3ea2c1fb2db870676b26da24006083eb1d44d3/AdBlock/AmapAds.conf) | Quantumult X | 有警告 | 有警告 | 无警告 | 未回放 |
| m055 | [ddgksf2013/BingSimplify.conf](https://raw.githubusercontent.com/ddgksf2013/Rewrite/dc3ea2c1fb2db870676b26da24006083eb1d44d3/AdBlock/BingSimplify.conf) | Quantumult X | 无警告 | 无警告 | 无警告 | 1/1 |
| m056 | [ddgksf2013/CaiYunAds.conf](https://raw.githubusercontent.com/ddgksf2013/Rewrite/dc3ea2c1fb2db870676b26da24006083eb1d44d3/AdBlock/CaiYunAds.conf) | Quantumult X | 无警告 | 无警告 | 无警告 | 未回放 |
| m057 | [ddgksf2013/CainiaoAds.conf](https://raw.githubusercontent.com/ddgksf2013/Rewrite/dc3ea2c1fb2db870676b26da24006083eb1d44d3/AdBlock/CainiaoAds.conf) | Quantumult X | 无警告 | 无警告 | 无警告 | 未回放 |
| m058 | [ddgksf2013/CheLaiLeAds.conf](https://raw.githubusercontent.com/ddgksf2013/Rewrite/dc3ea2c1fb2db870676b26da24006083eb1d44d3/AdBlock/CheLaiLeAds.conf) | Quantumult X | 无警告 | 无警告 | 无警告 | 未回放 |
| m059 | [ddgksf2013/GoofishAds.conf](https://raw.githubusercontent.com/ddgksf2013/Rewrite/dc3ea2c1fb2db870676b26da24006083eb1d44d3/AdBlock/GoofishAds.conf) | Quantumult X | 有警告 | 有警告 | 无警告 | 未回放 |
| m060 | [ddgksf2013/KeepAds.conf](https://raw.githubusercontent.com/ddgksf2013/Rewrite/dc3ea2c1fb2db870676b26da24006083eb1d44d3/AdBlock/KeepAds.conf) | Quantumult X | 无警告 | 无警告 | 无警告 | 未回放 |
| m061 | [ddgksf2013/MoJiWeatherAds.conf](https://raw.githubusercontent.com/ddgksf2013/Rewrite/dc3ea2c1fb2db870676b26da24006083eb1d44d3/AdBlock/MoJiWeatherAds.conf) | Quantumult X | 有警告 | 有警告 | 有警告 | 未回放 |
| m062 | [ddgksf2013/NeteaseMailAds.conf](https://raw.githubusercontent.com/ddgksf2013/Rewrite/dc3ea2c1fb2db870676b26da24006083eb1d44d3/AdBlock/NeteaseMailAds.conf) | Quantumult X | 无警告 | 无警告 | 无警告 | 2/2 |
| m063 | [ddgksf2013/RedditAds.conf](https://raw.githubusercontent.com/ddgksf2013/Rewrite/dc3ea2c1fb2db870676b26da24006083eb1d44d3/AdBlock/RedditAds.conf) | Quantumult X | 无警告 | 无警告 | 无警告 | 未回放 |
| m064 | [ddgksf2013/SmzdmAds.conf](https://raw.githubusercontent.com/ddgksf2013/Rewrite/dc3ea2c1fb2db870676b26da24006083eb1d44d3/AdBlock/SmzdmAds.conf) | Quantumult X | 无警告 | 无警告 | 无警告 | 未回放 |
| m065 | [ddgksf2013/TieBaAds.conf](https://raw.githubusercontent.com/ddgksf2013/Rewrite/dc3ea2c1fb2db870676b26da24006083eb1d44d3/AdBlock/TieBaAds.conf) | Quantumult X | 有警告 | 有警告 | 无警告 | 2/2 |
| m066 | [ddgksf2013/XiaoYuZhouAds.conf](https://raw.githubusercontent.com/ddgksf2013/Rewrite/dc3ea2c1fb2db870676b26da24006083eb1d44d3/AdBlock/XiaoYuZhouAds.conf) | Quantumult X | 无警告 | 无警告 | 无警告 | 未回放 |
| m067 | [ddgksf2013/YoutubeAds.conf](https://raw.githubusercontent.com/ddgksf2013/Rewrite/dc3ea2c1fb2db870676b26da24006083eb1d44d3/AdBlock/YoutubeAds.conf) | Quantumult X | 未加载 | 无警告 | 无警告 | 未回放 |
| m068 | [ddgksf2013/Douban.conf](https://raw.githubusercontent.com/ddgksf2013/Rewrite/dc3ea2c1fb2db870676b26da24006083eb1d44d3/Html/Douban.conf) | Quantumult X | 无警告 | 无警告 | 无警告 | 未回放 |
| m069 | [ddgksf2013/EndlessGoogle.conf](https://raw.githubusercontent.com/ddgksf2013/Rewrite/dc3ea2c1fb2db870676b26da24006083eb1d44d3/Html/EndlessGoogle.conf) | Quantumult X | 未加载 | 无警告 | 无警告 | 未回放 |
| m070 | [ddgksf2013/General.conf](https://raw.githubusercontent.com/ddgksf2013/Rewrite/dc3ea2c1fb2db870676b26da24006083eb1d44d3/Html/General.conf) | Quantumult X | 无警告 | 无警告 | 无警告 | 未回放 |
| m071 | [ddgksf2013/Q-Search.conf](https://raw.githubusercontent.com/ddgksf2013/Rewrite/dc3ea2c1fb2db870676b26da24006083eb1d44d3/Html/Q-Search.conf) | Quantumult X | 无警告 | 无警告 | 无警告 | 未回放 |
| m072 | [Maasea/KeepAds.sgmodule](https://raw.githubusercontent.com/Maasea/sgmodule/65075cdb388fc5e3094afd7e7314c67b243f3525/KeepAds.sgmodule) | Surge | 有警告 | 有警告 | 有警告 | 1/1 |
| m073 | [Maasea/URLRewrite.sgmodule](https://raw.githubusercontent.com/Maasea/sgmodule/65075cdb388fc5e3094afd7e7314c67b243f3525/URLRewrite.sgmodule) | Surge | 无警告 | 无警告 | 无警告 | 1/1 |
| m074 | [Maasea/WeRead.sgmodule](https://raw.githubusercontent.com/Maasea/sgmodule/65075cdb388fc5e3094afd7e7314c67b243f3525/WeRead.sgmodule) | Surge | 无警告 | 无警告 | 无警告 | 未回放 |
| m075 | [fmz200/KFC.stoverride](https://raw.githubusercontent.com/fmz200/wool_scripts/ba0c19e22f5217f010d1e75f15ba74b95970f8ed/Stash/override/split/partK/KFC.stoverride) | Stash | 有警告 | 无警告 | 无警告 | 1/2 |
| m076 | [fmz200/ZOL.stoverride](https://raw.githubusercontent.com/fmz200/wool_scripts/ba0c19e22f5217f010d1e75f15ba74b95970f8ed/Stash/override/split/partZ/ZOL.stoverride) | Stash | 有警告 | 无警告 | 无警告 | 1/1 |
| m077 | [fmz200/36kr.stoverride](https://raw.githubusercontent.com/fmz200/wool_scripts/ba0c19e22f5217f010d1e75f15ba74b95970f8ed/Stash/override/split/part3/36kr.stoverride) | Stash | 未加载 | 未加载 | 未加载 | 未回放 |
| m078 | [fmz200/Douban.stoverride](https://raw.githubusercontent.com/fmz200/wool_scripts/ba0c19e22f5217f010d1e75f15ba74b95970f8ed/Stash/override/split/partD/Douban.stoverride) | Stash | 有警告 | 有警告 | 无警告 | 1/1 |
| m079 | [fmz200/MaoYan.stoverride](https://raw.githubusercontent.com/fmz200/wool_scripts/ba0c19e22f5217f010d1e75f15ba74b95970f8ed/Stash/override/split/partM/MaoYan.stoverride) | Stash | 有警告 | 无警告 | 无警告 | 1/1 |
| m080 | [fmz200/Lenovo.stoverride](https://raw.githubusercontent.com/fmz200/wool_scripts/ba0c19e22f5217f010d1e75f15ba74b95970f8ed/Stash/override/split/partL/Lenovo.stoverride) | Stash | 有警告 | 有警告 | 无警告 | 1/1 |
| m081 | [fmz200/XWebAds.stoverride](https://raw.githubusercontent.com/fmz200/wool_scripts/ba0c19e22f5217f010d1e75f15ba74b95970f8ed/Stash/override/split/partX/XWebAds.stoverride) | Stash | 有警告 | 无警告 | 无警告 | 未回放 |
| m082 | [fmz200/QiuMiBao.stoverride](https://raw.githubusercontent.com/fmz200/wool_scripts/ba0c19e22f5217f010d1e75f15ba74b95970f8ed/Stash/override/split/partQ/QiuMiBao.stoverride) | Stash | 有警告 | 无警告 | 无警告 | 1/1 |
| m083 | [toulanboy/ithome_loon.plugin](https://raw.githubusercontent.com/toulanboy/scripts/bcae04f080fbfe9dc4193ccc4ce29f133fe7361a/ithome_ad/ithome_loon.plugin) | Loon | 无警告 | 无警告 | 无警告 | 未回放 |
| m084 | [zqzess/SevenCat.plugin](https://raw.githubusercontent.com/zqzess/rule_for_quantumultX/97d9aa430ccd8e2c012ad2f12119b61d4afff72a/Loon/Plugin/SevenCat.plugin) | Loon | 无有效条目 | 有警告 | 有警告 | 1/1 |
| m085 | [lige47/keep_remove_ads.plugin](https://raw.githubusercontent.com/lige47/lige_icon/9f75b6e5ade6777dd4f6173fa8e429c13afe7af8/Plugin/keep_remove_ads.plugin) | Loon | 无警告 | 无警告 | 无警告 | 1/1 |
| m086 | [BlackSpacee/Meituan.plugin](https://raw.githubusercontent.com/BlackSpacee/Loon/29686f82c8fce944f972d73dae9e99d71dbd617c/Plugin/AdBlock/Meituan.plugin) | Loon | 未加载 | 无警告 | 无警告 | 1/1 |
| m087 | [Moli-X/XFuse_remove_ads.plugin](https://raw.githubusercontent.com/Moli-X/Tool/9b0e8e3916e89a954acee7bfd816812694fcd9d9/Loon/Plugin/Kelee/XFuse_remove_ads.plugin) | Loon | 无警告 | 无警告 | 无警告 | 1/1 |
| m088 | [Moli-X/TubeMax_remove_ads.plugin](https://raw.githubusercontent.com/Moli-X/Tool/9b0e8e3916e89a954acee7bfd816812694fcd9d9/Loon/Plugin/Kelee/TubeMax_remove_ads.plugin) | Loon | 有警告 | 有警告 | 有警告 | 1/1 |
| m089 | [zqzess/GoogleRewrite.stoverride](https://raw.githubusercontent.com/zqzess/rule_for_quantumultX/97d9aa430ccd8e2c012ad2f12119b61d4afff72a/Stash/override/GoogleRewrite.stoverride) | Stash | 无警告 | 无警告 | 无警告 | 1/1 |
| m090 | [Repcz/IThome_remove_ads.stoverride](https://raw.githubusercontent.com/Repcz/Tool/7258dda58b67945a283178a449fe722332dd75e7/Stash/Override/Kelee/IThome_remove_ads.stoverride) | Stash | 有警告 | 无警告 | 无警告 | 2/2 |

## 跳过原因及异常

- **m001** Line 761: skipped unsupported or overly broad hostname
- **m003** Line 15: routing rules and host overrides require permission
- **m004** Line 22: routing rules and host overrides require permission
- **m008** Line 755: skipped unsupported or overly broad hostname
- **m010** Line 16: routing rules and host overrides require permission
- **m011** Line 16: routing rules and host overrides require permission
- **m017** https://raw.githubusercontent.com/blackmatrix7/ios_rule_script/master/script/smzdm/smzdm_remove_ads.js
- **m022** Line 779: skipped unsupported or overly broad hostname / Line 805: skipped unsupported or overly broad hostname / Line 806: skipped unsupported or overly broad hostname / Line 813: skipped unsupported or overly broad hostname / Line 814: skipped unsupported or overly broad hostname / Line 871: skipped unsupported or overly broad hostname / Line 1035: skipped unsupported or overly broad hostname
- **m024** Line 15: routing rules and host overrides require permission
- **m025** Line 17: routing rules and host overrides require permission
- **m039** Line 8: routing rules and host overrides require permission
- **m040** Line 9: invalid routing domain / Line 11: routing rules and host overrides require permission
- **m043** Line 6: routing rules and host overrides require permission
- **m044** Line 6: invalid routing domain / Line 7: routing rules and host overrides require permission
- **m054** Line 20: routing rules and host overrides require permission
- **m059** Line 22: routing rules and host overrides require permission
- **m061** Line 17: skipped unsupported or overly broad hostname / Line 35: routing rules and host overrides require permission
- **m065** Line 19: routing rules and host overrides require permission
- **m072** Line 5: unsupported routing rule or option
- **m077** no supported module rules or scripts
- **m078** Line 21: routing rules and host overrides require permission
- **m080** Line 21: routing rules and host overrides require permission
- **m084** Line 18: routing rules and host overrides require permission / Line 26: unsupported routing rule
- **m088** Line 14: unsupported routing policy / Line 15: routing rules and host overrides require permission

## 请求回放

| 编号 | 模拟 URL | 预期 | 实测 |
|---|---|---|---|
| m002 | `https://api.winbull8.com/v1/marketing/advert/list` | 404  | PASS 404 |
| m003 | `https://api.zhihu.com/ad-style-service/request` | 404  | PASS 404 |
| m005 | `https://www.google.cn/` | 302 及内容校验 | PASS 302 |
| m006 | `https://www.google.cn/` | 302 及内容校验 | PASS 302 |
| m007 | `https://api.ishansong.com/app/check/v1/check` | 404  | PASS 404 |
| m007 | `https://capis-slb.didapinche.com/publish/api/upgrade` | 404  | PASS 404 |
| m009 | `https://api.winbull8.com/v1/marketing/advert/list` | 200 及内容校验 | PASS 200 |
| m010 | `https://api.zhihu.com/ad-style-service/request` | 200 及内容校验 | PASS 200 |
| m012 | `https://www.google.cn/` | 302 及内容校验 | PASS 302 |
| m013 | `https://www.google.cn/` | 302 及内容校验 | PASS 302 |
| m014 | `https://api.ishansong.com/app/check/v1/check` | 404  | PASS 404 |
| m014 | `https://capis-slb.didapinche.com/publish/api/upgrade` | 200 及内容校验 | PASS 200 |
| m016 | `https://api.winbull8.com/v1/marketing/advert/list` | 200 及内容校验 | PASS 200 |
| m019 | `https://www.google.cn/` | 302 及内容校验 | PASS 302 |
| m020 | `https://www.google.cn/` | 302 及内容校验 | PASS 302 |
| m021 | `https://api.ishansong.com/app/check/v1/check` | 404  | PASS 404 |
| m021 | `https://capis-slb.didapinche.com/publish/api/upgrade` | 200 及内容校验 | PASS 200 |
| m023 | `https://api.winbull8.com/v1/marketing/advert/list` | 404  | PASS 404 |
| m024 | `https://api.zhihu.com/ad-style-service/request` | 404  | PASS 404 |
| m026 | `https://www.google.cn/` | 302 及内容校验 | PASS 302 |
| m027 | `https://www.google.cn/` | 302 及内容校验 | PASS 302 |
| m028 | `https://api.ishansong.com/app/check/v1/check` | 404  | PASS 404 |
| m028 | `https://capis-slb.didapinche.com/publish/api/upgrade` | 404  | PASS 404 |
| m029 | `https://mi.gdt.qq.com/gdt_mview.fcg?test` | 200 及内容校验 | PASS 200 |
| m030 | `https://mi.gdt.qq.com/gdt_mview.fcg?test` | 200 及内容校验 | PASS 200 |
| m031 | `https://boxer.baidu.com/scheme?scheme=x&tokenData=%7B%22url%22%3A%22https%3A%2F%2Fexample.test%2Fnews%22%7D` | 302 及内容校验 | PASS 302 |
| m032 | `https://boxer.baidu.com/scheme?scheme=x&tokenData=%7B%22url%22%3A%22https%3A%2F%2Fexample.test%2Fnews%22%7D` | 302 及内容校验 | PASS 302 |
| m041 | `http://app02.vgtime.com:8080/vgtime-app/api/v2/init/ad.json` | 200 及内容校验 | PASS 200 |
| m042 | `http://app02.vgtime.com:8080/vgtime-app/api/v2/init/ad.json` | 200 及内容校验 | PASS 200 |
| m045 | `https://mi.gdt.qq.com/gdt_mview.fcg?test` | 200 及内容校验 | PASS 200 |
| m052 | `http://app02.vgtime.com:8080/vgtime-app/api/v2/init/ad.json` | 200 及内容校验 | PASS 200 |
| m055 | `https://sapphire.api.microsoftapp.net/config/api/v1/get` | 200 及内容校验 | PASS 200 |
| m062 | `https://dashi.163.com/task-center-api/fapi/task` | 200 及内容校验 | PASS 200 |
| m062 | `https://appconf.mail.163.com/mailmaster/api/page/abcconf.do` | 200 及内容校验 | PASS 200 |
| m065 | `https://tiebac.baidu.com/c/f/search/discover` | 200 及内容校验 | PASS 200 |
| m065 | `https://tiebac.baidu.com/c/f/sidebar/home` | 200 及内容校验 | PASS 200 |
| m072 | `https://api.gotokeep.com/op-engine-webapp/v1/ad` | 404  | PASS 404 |
| m073 | `https://www.google.cn/` | 302 及内容校验 | PASS 302 |
| m075 | `https://res.kfc.com.cn/advertisement/a` | 404  | FAIL no response |
| m075 | `https://res.kfc.com.cn/CRM/kfcad/apphome5/apphome` | 200 及内容校验 | PASS 200 |
| m076 | `https://apicloud.zol.com.cn/Article/WapLaunchLogo` | 200 及内容校验 | PASS 200 |
| m078 | `https://api.douban.com/v2/app_ads/` | 200 及内容校验 | PASS 200 |
| m079 | `https://p0.pipi.cn/adAdmin/ad.jpg?imageMogr2/quality/` | 200 及内容校验 | PASS 200 |
| m080 | `https://api.club.lenovo.cn/common/open_ad` | 404  | PASS 404 |
| m082 | `https://a.qiumibao.com/activities/config.php` | 404  | PASS 404 |
| m084 | `https://open.e.kuaishou.cn/rest/e/v3/open/univ` | 404  | PASS 404 |
| m085 | `https://static1.keepcdn.com/ark_optimus` | 200 及内容校验 | PASS 200 |
| m086 | `https://flowplus.meituan.net/v1/images/linglong/1.jpg` | 404  | PASS 404 |
| m087 | `https://cili.xfuse.fun/s/test` | 404  | PASS 404 |
| m088 | `https://foo.i18n-pglstatp.com/obj/ad-pattern-sg` | 404  | PASS 404 |
| m089 | `https://www.google.com.hk/` | 302 及内容校验 | PASS 302 |
| m090 | `https://dat.ruanmei.com/ithome/money/acd.json` | 404  | PASS 404 |
| m090 | `https://napi.ithome.com/api/news/indexv2/iphone/1` | 200 及内容校验 | PASS 200 |
