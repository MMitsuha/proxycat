# 墨鱼脚本移植清单

2026-12-06 检查的索引提交为 `dd96698b7c4c4bce3aed90067d9af57fb8036a44`。该 Git 树只有 README。第 3 节的 74 个表项含一个站点目录，第 4 节列了 7 个任务。另检查了主配置、第三方签到配置等 4 个文件入口。清单只展开配置中具体指向脚本、远程复写和任务的有效行。说明文档、作者主页、注释掉的规则及脚本运行时拼接的地址未递归展开。[固定版本的索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md)

**移植结论**　上游的脚本不能整批直接导入。原生改写候选需要移植入口、消息结构和宿主调用，再用样本验证。普通拒绝、重定向、分流要转换成相应的 mihomo 配置。JQ 表达式需要按其行为重写。返回网页、HTTP 错误以及下游源码缺失的条目无法确认。可读源码也只说明可以评估移植工作量，目标服务、账户和客户端版本的实际效果仍需单独验证。

- 81 个索引表项中，58 个入口取得配置或 JS，15 个返回墨鱼网站首页，7 个返回 HTTP 404，1 个指向站点目录。
- 这 81 个表项共关联 68 个不同的 JS URL，取得 54 份源码。加入 4 个补充入口后共 110 个 JS URL，取得 94 份。按脚本指令的操作数识别源文件，包括微博配置引用的两个以 .json 结尾、实际包含 JavaScript 的文件。计数按规范化 URL 去重，GitHub 的 raw、blob、refs/heads 写法已合并。
- 双向文本与字节数据能覆盖 JSON、HTML 与 protobuf 的读写。编码器、消息定义及压缩库仍须由移植脚本提供。请求端动态合成本地响应（如 12306）、使用指定代理策略发起探测、富通知打开链接或附图片、资源解析器等均需独立评估。具备普通联网、手动运行或文本通知能力不足以证明这些行为等价。
- 定时与手动脚本常复用面向多个代理客户端和 Node 的工具库。脚本表记录源码中能观察到的宿主标识，包含库代码和注释中可能未执行的分支。需按实际入口核对存储共享、超时、脚本体积、请求属性、回调完成时机与通知参数。此次审查未运行上游脚本或使用真实账户验证。

## 已移植示例（2026-12-06）

下表条目已按本清单的结论改写为 ProxyCat 可使用的 `mitm` 规则块，位于 `docs/examples/ddgksf2013/`。每份文件头部注明上游来源与固定提交；拒绝、302、正文替换映射为对应动作，JQ 表达式与远程脚本按行为改写为内联 JavaScript，通配主机名改用内联规则集正则。96 个内联脚本已逐个通过语法检查（node --check）与样本数据的行为验证；24 份配置已注册进原生 MITM 编辑器测试（`libmihomo/youtube_examples_test.go`）。原生编辑器不接受 `rules` 列表内的注释行，规则的出处信息并入 `description`，映射说明放在文件头部注释。

| 文件 | 对应索引条目 | 移植要点 |
|---|---|---|
| wechat-applet.yaml | 微信小程序去广告、公众号图文去广告 | 2 条 reject-200、getappmsgad 正文替换、掌上公交与 wp-json 两条内联脚本（re() 字面量原样保留） |
| ximalaya.yaml | 喜马拉雅去广告 | 19 条 reject、5 条内联脚本；`*.xima*.*`/`*.xmcdn.*` 改为规则集 DOMAIN-REGEX |
| keep.yaml | Keep超级净化 | 14 条 reject-200、3 条内联脚本；config 分支保留上游 v3 判断；IP 主机无规则未列入 |
| cainiao.yaml | 菜鸟裹裹去广告 | amdc UA 探测、4 条内联脚本、8 条 reject-200；ports 含 80，显式加入 amdc.m.taobao.com |
| qidian.yaml | 起点去广告 | 单规则分支脚本（app2smile 上游）；作者的调试通知未移植 |
| pipixia.yaml | 皮皮虾净化及去水印 | 内联脚本保留 15+ 位 id 精度处理与水印替换；307 app_name 规则依赖 QX 应用匹配，未移植 |
| smzdm.yaml | 什么值得买 | 3 条 reject-200、10 条内联脚本（smzdm_json.js 各分支拆分） |
| weread.yaml | 微信阅读精简 | 内联脚本（Maasea/sgmodule pattern）；discoverfeed 两分支不在 pattern 内，未移植 |
| goofish.yaml | 闲鱼净化[JQ版] | 11 条 JQ 改写为 JS、2 条 reject-200、amdc；iyes.youku.com 为连接级规则，注释提示加入 rules 段 |
| taopiaopiao.yaml | 淘票票净化 | 8 条 JQ 改写为 JS、amdc；URL 补锚定与转义 |
| bing-simplify.yaml | Bing首页简化 | 1 条内联脚本、3 条 reject-dict |
| caiyun.yaml | 彩云天气净化 | 10 条内联脚本、1 条 reject-200；2 条 VIP 解锁规则默认停用（上游要求旧版并加域名） |
| qishui-music.yaml | 汽水音乐净化[JQ版] | 5 条 JQ 改写、6 条 reject-200；tnc 通配主机改为规则集正则 |
| xiaoyuzhou.yaml | 小宇宙FM去广告 | 1 条 JQ 改写、4 条 reject-200；直连 IP 无规则未列入 |
| moji-weather.yaml | 墨迹天气去广告 | 1 条 JQ 改写、6 条 reject-200；adlaunch.moji.com 注释提示加入 rules 段 |
| china-unicom.yaml | 中国联通去广告 | 7 条 JQ 改写、2 条 reject；ad.10010.com 注释提示加入 rules 段 |
| netease-mail.yaml | 网易邮箱大师净化[JQ版] | 2 条 JQ 改写、4 条 reject-dict、1 条 reject-200 |
| didi.yaml | 滴滴出行 | 12 条 JQ 改写、12 条 reject-dict；host/ip-cidr 连接级拦截以注释给出 rules 段写法 |
| endless-google.yaml | Google自动翻页 | HTML 响应注入用户脚本（模板字符串逐字节保留）；`www.google.*` 改为规则集正则 |
| bilibili-cc.yaml | B站CC繁体字幕转简体 | 繁简字表原样内联，逐字符 indexOf 改为每次调用建 Map，与上游 Simplized 等价 |
| bilibili-upos.yaml | UposRedirect | 单条 302，$1 捕获组引用 |
| vvebo.yaml | VVebo修复用户时间线 | 2 条 request-js 共用同一脚本文本以共享存储命名空间（$prefs → storage），1 条 response-js；无 uid 时放行（上游会拼出 undefined） |
| q-search.yaml | Safari超级搜索V2.0 | 83 条 302，正则原样保留，兜底 Google 规则排最后 |
| youtube-cc.yaml | Youtube无中文字幕机翻方案 | request-js 追加 tlang（上游为请求行 hack）；简体启用、繁体停用 |

未移植：百度搜索去广告（limbopro 第三方配置，脚本向页面注入 limbopro.com 远程用户脚本，且覆盖大量非搜索站点）；「任务」小节的签到脚本（依赖 QX 的 cookie 读取、富通知等宿主机制，ProxyCat 脚本任务需用户手动提供参数，另行评估）；清单中标注「需人工还原或核对分支」「待取得源码」「需本地响应语义」的条目（Spotify、Emby、贴吧、高德、网易云、微博、12306、酷安、Pixiv、Reddit、京东比价、TestFlight、豆瓣等）。


## 入口范围

复核了索引的其余章节。第 1 节给出 Quantumult X 主配置。其有效配置包含 2 个交互任务、1 个资源解析器、18 个远程复写项，其中 BoxJS 的复写项指向脚本 S024；主配置中的每个脚本仅计一次。第 4 节末尾的第三方签到配置包含 37 个任务脚本。第 6 节中的两个具名配置文件也已列在补充入口表中。

第 2 节列出分流数据，第 5 节是图标库，第 6 节其余链接及第 7–9 节是资源页面、教程、频道、致谢等。其间没有直接列出的其他 JS 文件。清单覆盖索引具名文件和配置指令所引用的脚本；第三方仓库树、浏览器网页依赖、通知链接、BoxJS 运行时从用户订阅加载的目录与脚本，均超出此次静态枚举范围。因而 110 是当前索引所明确关联的脚本 URL 数，而非作者所有仓库中的脚本总数。[上游索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md)

## 三个决定移植方式的实例

- **12306** 读取请求正文，并在连接上游之前按请求内容生成响应。直接修改请求正文会把不同的数据送到服务器，响应阶段修改则会产生一次原本不需要的上游调用。要保留这一行为，须有请求阶段的动态本地应答入口。[12306.js 固定版本](https://github.com/ddgksf2013/Scripts/blob/203e38b7b8dd1082ececbd17de3aeb587ac2826c/12306.js)
- **网易邮箱大师** 的入口同时使用拒绝和 `jsonjq-response-body`，该配置未引用 JS。拒绝动作可以映射为规则，JQ 部分需翻译为能产生同一 JSON 的转换。[复写配置固定版本](https://github.com/ddgksf2013/Rewrite/blob/dc3ea2c1fb2db870676b26da24006083eb1d44d3/AdBlock/NeteaseMailAds.conf)
- **主配置的资源解析器** 由 `resource_parser_url` 触发，针对导入资源工作。这一入口独立于 HTTP 复写和手动运行。此次读取的文件有 354,494 字节，也超过当前文档记录的每段脚本 256 KiB 上限。[解析器固定版本](https://github.com/KOP-XIAO/QuantumultX/blob/6d6c524109d60e57a188576e15d97028af967791/Scripts/resource-parser.js) · [ProxyCat 脚本限制](mitm.md#body-eligibility-and-execution-limits)

## 会员解锁

| 原序号 | 索引条目 | 移植评估 | 配置动作或读取情况 | 关联脚本 | 来源 |
|---:|---|---|---|---|---|
| 1 | 哔哩哔哩广告净化 | 待取得源码 | 返回网页 | — | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L43) |
| 2 | Spotify会员 | 需人工还原或核对分支 | 见脚本表 | S079、S081、S082 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L48) |
| 3 | 墨鱼专属VIP | 需人工还原或核对分支 | 见脚本表 | S022 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L51) |
| 4 | 酷我SVIP+净化 | 待取得源码 | 返回网页 | S051 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L54) |
| 5 | 财新周刊VIP 官方停止运营（上游已划除） | 待取得源码 | HTTP 404 | S021 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L57) |
| 6 | Nicegram高级版 | 待取得源码 | 返回网页 | S060 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L60) |
| 7 | RevenueCat多合一 | 待取得源码 | 返回网页 | S070 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L63) |
| 8 | BuyiTunes多合一 | 待取得源码 | 返回网页 | S019 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L66) |
| 9 | Emby解锁 | 需本地响应语义 | 头部、本地应答 | S033、S036、S091 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L69) |
| 10 | 端传媒VIP[已失效]（上游已划除） | 待取得源码 | 返回网页 | S035 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L72) |
| 11 | Goodbility会员 | 待取得源码 | 返回网页 | S044 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L75) |

## 广告屏蔽

| 原序号 | 索引条目 | 移植评估 | 配置动作或读取情况 | 关联脚本 | 来源 |
|---:|---|---|---|---|---|
| 1 | 微信小程序去广告 | 原生改写候选 | 拒绝、正文替换 | S012、S105 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L81) |
| 2 | 墨鱼去开屏2.0 | 待取得源码 | 返回网页 | — | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L85) |
| 3 | 油管广告屏蔽 视频自动PIP+背景播放 | 需核对宿主分支 | 拒绝、重定向 | S104 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L88) |
| 4 | 公众号图文去广告 无法去除朋友圈AD（上游已划除） | 配置转换 | 正文替换 | — | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L91) |
| 5 | 知乎去广告 | 需核对宿主分支 | 拒绝 | S106 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L94) |
| 6 | 百度贴吧去广告 | 需核对宿主分支 | 见脚本表 | S088、S089 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L97) |
| 7 | 百度网盘去广告 | 待取得源码 | 返回网页 | S014 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L100) |
| 8 | 喜马拉雅去广告 | 原生改写候选 | 拒绝 | S102 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L103) |
| 9 | 小红书去水印 | 待取得源码 | 返回网页 | — | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L106) |
| 10 | Keep超级净化 | 原生改写候选 | 拒绝 | S050 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L109) |
| 11 | Pixiv去广告 | 需人工还原或核对分支 | 见脚本表 | S063 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L112) |
| 12 | 酷安去广告 | 需人工还原或核对分支 | 见脚本表 | S027 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L115) |
| 13 | 12306去广告 | 需本地响应语义 | 本地应答 | S003 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L118) |
| 14 | [未适配新版] 多多视频去广告（上游已划除） | 需核对宿主分支 | 见脚本表 | S071 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L121) |
| 15 | 微博(轻享版)去广告 | 需人工还原或核对分支 | 拒绝、JQ、分流 | S095、S109、S110 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L124) |
| 16 | 高德地图去广告 [卸载重装] | 需人工还原或核对分支 | 拒绝、分流 | S009、S010 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L127) |
| 17 | 网易云去广告 | 需人工还原或核对分支 | 拒绝 | S057 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L130) |
| 18 | 菜鸟裹裹去广告 | 原生改写候选 | 拒绝 | S010、S020 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L133) |
| 19 | 起点去广告[卸载重装] | 原生改写候选 | 见脚本表 | S064 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L136) |
| 20 | 随手记去广告 | 待取得源码 | 返回网页 | S084 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L139) |
| 21 | Bing首页简化 | 原生改写候选 | 拒绝 | S018 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L142) |
| 22 | [新版失效] 优酷净化[卸载重装]（上游已划除） | 需人工还原或核对分支 | 见脚本表 | S103 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L145) |
| 23 | 百度地图净化[卸载重装]（上游已划除） | 待取得源码 | 返回网页 | S013 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L148) |
| 24 | 皮皮虾净化及去水印 | 原生改写候选 | 见脚本表 | S062 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L151) |
| 25 | 什么值得买 | 原生改写候选 | 拒绝 | S077 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L154) |
| 26 | 微信阅读精简 | 原生改写候选 | 见脚本表 | S097 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L157) |
| 27 | 滴滴出行 | 需改写 JQ 表达式 | 拒绝、JQ、分流 | — | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L160) |
| 28 | 黑木耳去广告 | 需核对宿主分支 | 见脚本表 | S026 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L163) |
| 29 | 彩云天气净化 | 原生改写候选 | 拒绝 | S023 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L166) |
| 30 | 知乎去广告[墨鱼自用版] | 待取得源码 | 返回网页 | S107 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L169) |
| 31 | 贴吧去广告[JQ版] | 需核对宿主分支 | 拒绝、JQ、分流 | S089 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L172) |
| 32 | Reddit去广告 | 需人工还原或核对分支 | 见脚本表 | S068 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L175) |
| 33 | 网易邮箱大师净化[JQ版] | 需改写 JQ 表达式 | 拒绝、JQ | — | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L178) |
| 34 | 闲鱼净化[JQ版] | 原生改写候选 | 拒绝、JQ、分流 | S010 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L181) |
| 35 | 汽水音乐净化[JQ版] 卸载重装 | 需改写 JQ 表达式 | 拒绝、JQ | — | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L184) |
| 36 | 小宇宙FM去广告 | 需改写 JQ 表达式 | 拒绝、JQ | — | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L187) |
| 37 | 车来了净化 | 需人工还原或核对分支 | 拒绝 | S025 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L190) |
| 38 | 墨迹天气去广告 | 需改写 JQ 表达式 | 拒绝、JQ、分流 | — | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L193) |
| 39 | 搜图神器净化 | 待取得源码 | 返回网页 | S078 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L196) |
| 40 | 淘票票净化 | 原生改写候选 | JQ | S010 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L199) |
| 41 | 中国联通去广告 | 需改写 JQ 表达式 | 拒绝、JQ、分流 | — | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L202) |
| 42 | 更多应用去广告 | 网站目录 | — | — | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L205) |

## 应用增强

| 原序号 | 索引条目 | 移植评估 | 配置动作或读取情况 | 关联脚本 | 来源 |
|---:|---|---|---|---|---|
| 1 | B站自动换区 [不适用新版]（上游已划除） | 待取得源码 | HTTP 404 | — | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L211) |
| 2 | B站CC繁体字幕转简体 | 原生改写候选 | 见脚本表 | S017 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L215) |
| 3 | Youtube无中文字幕机翻方案 | 配置转换 | 头部 | — | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L218) |
| 4 | 各种流媒体字幕翻译 | 需本地响应语义 | 本地应答 | S034 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L221) |
| 5 | 微信110解锁被屏蔽的URL | 需核对宿主分支 | 见脚本表 | S096 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L224) |
| 6 | 指南针解锁经纬度 | 待取得源码 | HTTP 404 | — | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L227) |
| 7 | Testflight共享+解锁区域限制（上游已划除） | 需核对宿主分支 | 见脚本表 | S087 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L230) |
| 8 | UposRedirect | 配置转换 | 重定向 | — | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L233) |
| 9 | 阿里云盘倍速（上游已划除） | 需人工还原或核对分支 | 见脚本表 | S008 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L236) |
| 10 | Spotify歌词翻译 | 需人工还原或核对分支 | 见脚本表 | S080 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L239) |
| 11 | VVebo修复用户时间线 | 原生改写候选 | 见脚本表 | S094 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L242) |
| 12 | IOS解锁天气服务 | 待取得源码 | HTTP 404 | — | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L245) |
| 13 | 京东历史比价 | 需核对宿主分支 | 见脚本表 | S048 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L248) |

## 网页优化

| 原序号 | 索引条目 | 移植评估 | 配置动作或读取情况 | 关联脚本 | 来源 |
|---:|---|---|---|---|---|
| 1 | 自用影视网站去广告 [停止维护]（上游已划除） | 待取得源码 | HTTP 404 | — | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L254) |
| 2 | Google自动翻页 | 原生改写候选 | 见脚本表 | S037 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L258) |
| 3 | Safari超级搜索V2.0 翻译·社区·购物·换区·视频·引擎 | 配置转换 | 重定向 | — | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L261) |
| 4 | 豆瓣电影 网页优化+快捷观影 | 需人工还原或核对分支 | 见脚本表 | S032 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L264) |
| 5 | 解锁NewBing搜索（上游已划除） | 待取得源码 | HTTP 404 | — | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L267) |
| 6 | 百度搜索去广告 | 原生改写候选 | 拒绝、重定向、头部 | S007 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L270) |
| 7 | 解决Google搜索人机验证 | 需核对宿主分支 | 见脚本表 | S045 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L273) |
| 8 | 123盘网页去广告 | 待取得源码 | 返回网页 | S004 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L276) |

## 任务

| 原序号 | 索引条目 | 移植评估 | 配置动作或读取情况 | 关联脚本 | 来源 |
|---:|---|---|---|---|---|
| 1 | QX每日色图脚本 | 需核对宿主分支 | 见脚本表 | S073 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L284) |
| 2 | 得宝小程序签到 | 需核对宿主分支 | 见脚本表 | S030 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L285) |
| 3 | 同程旅行小程序签到 | 需核对宿主分支 | 见脚本表 | S086 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L286) |
| 4 | 书香门第网页签到 | 需核对宿主分支 | 见脚本表 | S075 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L287) |
| 5 | 每天60s读懂世界 | 需人工还原或核对分支 | 见脚本表 | S005 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L288) |
| 6 | Glados签到 | 待取得源码 | HTTP 404 | S043 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L289) |
| 7 | 携程旅行自动签到 | 需核对宿主分支 | 见脚本表 | S029 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L290) |

## 其他配置入口

| 原序号 | 索引条目 | 移植评估 | 配置动作或读取情况 | 关联脚本 | 来源 |
|---:|---|---|---|---|---|
| 1 | Quantumult X 主配置 | 依赖待补齐 | 分流、任务、资源解析，8 项引用未取得 | S009、S010、S014、S015、S023、S024、S032、S057、S069、S072、S079、S081、S082、S083、S096、S104、S107 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L27) |
| 2 | 更多签到脚本入口 | 按引用项分别评估 | 任务 | S001、S002、S006、S011、S016、S028、S031、S038、S039、S040、S041、S042、S046、S047、S049、S052、S053、S054、S055、S056、S058、S059、S061、S065、S066、S067、S074、S076、S085、S090、S092、S093、S098、S099、S100、S101、S108 | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L291) |
| 3 | Shadowrocket 主配置 | 待取得源码 | HTTP 404 | — | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L320) |
| 4 | Clash 主配置 | 按引用项分别评估 | 配置 | — | [索引](https://github.com/ddgksf2013/ddgksf2013/blob/dd96698b7c4c4bce3aed90067d9af57fb8036a44/README.md#L313) |

## 脚本逐项记录

摘要为此次读取内容的 SHA-256 前 16 位，便于区分同名或随后变化的外链文件。通过上表的索引行和配置文件可定位脚本。对体积超过 256 KiB 的文件按原文嵌入需精简。

| 编号 | 文件 | 字节数 | SHA-256 前缀 | 可见宿主标识或读取情况 |
|---|---|---:|---|---|
| S001 | 10000.js | 72363 | a6ed79c4bcc2bf88 | 字节、完成、网络、存储、通知、定时器、富通知 |
| S002 | 10010.js | 11088 | f7cba8157dc2167f | 完成、网络、存储、通知 |
| S003 | 12306.js | 1174 | 4723bc2236835eea | 请求、完成 |
| S004 | 123pan.ads.js | — | — | 返回网页 |
| S005 | 60s.js | 82592 | f5e505754f673f5f | 完成、网络、存储、通知、定时器、富通知、混淆 |
| S006 | acfun.js | 3086 | 05c9b56cd759df42 | 完成、网络、存储、通知 |
| S007 | Adblock4limbo.js | 10997 | 57c39a847098d11a | 请求、响应、完成 |
| S008 | alicloud.js | 13927 | dc9d2dac9919dfd8 | 请求、响应、完成、混淆 |
| S009 | amap.js | 11559 | 936aaaf97cf69b8a | 请求、响应、完成、混淆 |
| S010 | amdc.js | 633 | 8217f2150f8d12ae | 请求、完成 |
| S011 | apktw.js | 4061 | a013b8912788b5c7 | 完成、网络、存储、通知、定时器 |
| S012 | applet.js | 793 | 0e2ffdd010b7f1ee | 响应、完成 |
| S013 | bdmap.ads.js | — | — | 返回网页 |
| S014 | bdpan.ads.js | — | — | 返回网页 |
| S015 | bdpan.unlock.js | — | — | 返回网页 |
| S016 | bilibili.js | 14269 | c5477a0b97f10ddd | 完成、网络、存储、通知、策略/环境、定时器、富通知 |
| S017 | bilibili_cc.js | 31055 | ebe4b45dd406d335 | 响应、完成 |
| S018 | bing.js | 783 | 12ecdd295de9c427 | 请求、响应、完成 |
| S019 | buyitunes.vip.js | — | — | 返回网页 |
| S020 | cainiao_json.js | 1805 | 508701b04e3289d3 | 请求、响应、完成 |
| S021 | CaiXinZhouKanProCrack.js | — | — | HTTP 404 |
| S022 | CaiXinZhouKanProCrack.js | 1377 | 4fedc425febda738 | 响应、完成、混淆 |
| S023 | caiyun_json.js | 2337 | 1a165112aac24bf3 | 请求、响应、完成 |
| S024 | chavy.boxjs.js | 52473 | 24ab4513d9b210d3 | 请求、字节、完成、网络、存储、通知、参数、策略/环境、定时器、富通知、动态代码 |
| S025 | chelaile.js | 5360 | 5ac31e6d28f37526 | 请求、响应、完成、混淆 |
| S026 | cmsAdblock.js | 17392 | cb8cb5dff63d9dd6 | 请求、响应、字节、完成、网络、存储、通知、参数、策略/环境、定时器、富通知 |
| S027 | coolapk.js | 10789 | 79b28bcbeb4b7b15 | 请求、响应、完成、混淆 |
| S028 | csdn.js | 7568 | 423fea11e53f900c | 完成、网络、存储、通知 |
| S029 | ctrip.js | 20809 | 9bd10765ebe4a0c0 | 响应、字节、完成、网络、存储、通知、策略/环境、定时器、富通知 |
| S030 | debao.js | 11704 | 3d1d2eddcf916b9d | 请求、完成、网络、存储、通知、定时器、富通知 |
| S031 | dongqiudi.js | 2903 | 1920adb4bbd3d272 | 完成、网络、存储、通知 |
| S032 | douban.js | 51247 | ee2de7bbbf4cd8ae | 请求、响应、完成、混淆 |
| S033 | download_file_rename.js | 1117 | aec0fdf863d72ded | 请求、响应、完成 |
| S034 | Dualsub.js | 20880 | f110cc31ac183ca1 | 请求、响应、完成、网络、存储 |
| S035 | duan.vip.js | — | — | 返回网页 |
| S036 | emby-plugin.js | 6898 | 8a77b530af737527 | 请求、响应、完成、网络 |
| S037 | endlessgoogle.js | 4498 | 1ec5f22a913832d1 | 响应、完成 |
| S038 | everphoto.js | 3313 | b77db95d9aea45ba | 完成、网络、存储、通知 |
| S039 | fandeng.js | 2033 | e6d1e9c0cc8ceeb9 | 完成、网络、存储、通知 |
| S040 | feng.js | 70083 | 799f52e51ec939f7 | 字节、完成、网络、存储、通知、定时器、富通知 |
| S041 | flyertea.js | 9122 | b25583647bef0dc3 | 完成、网络、存储、通知、定时器、富通知 |
| S042 | gdoil.js | 2074 | 30f5181408c59e9d | 完成、网络、存储、通知 |
| S043 | glados.js | — | — | HTTP 404 |
| S044 | goodbility.vip.js | — | — | 返回网页 |
| S045 | Google_CAPTCHA.js | 6624 | 071501572cb154ee | 请求、响应、完成、网络、存储、参数、策略/环境 |
| S046 | hdl.js | 3197 | 9550c41faa3354a1 | 请求、完成、网络、存储、通知 |
| S047 | hycan.js | 2352 | bb6b0a51dbedab7d | 完成、网络、存储、通知 |
| S048 | jd_price.js | 32686 | d6d03a94e85607a4 | 请求、响应、字节、完成、网络、存储、通知、策略/环境、定时器、富通知 |
| S049 | jddj.js | 2305 | 916df0ec47380ead | 完成、网络、存储、通知 |
| S050 | keepStyle.js | 1779 | 199783afcdd891bf | 请求、响应、完成 |
| S051 | kkmusic.vip.js | — | — | 返回网页 |
| S052 | maomicd.js | 2130 | a21a31ee1a394800 | 完成、网络、存储、通知 |
| S053 | mcdd.js | 9002 | 16c0dec14b2f4ff2 | 完成、网络、存储、通知、定时器 |
| S054 | meituan.js | 2798 | a89b665be497d7e1 | 完成、网络、存储、通知 |
| S055 | mgtv.js | 2250 | 220c26cebf790e78 | 完成、网络、存储、通知 |
| S056 | mihoyo.js | 2926 | 273037de98f72c34 | 完成、网络、存储、通知、定时器 |
| S057 | netease.adblock.js | 122922 | 6ba468eb994e3843 | 请求、响应、字节、完成、混淆 |
| S058 | neteasemusic.js | 4787 | 44ffc42dbc4995e3 | 完成、网络、存储、通知、定时器 |
| S059 | neteasenews.js | 2549 | 4cd42027aa788ace | 完成、网络、存储、通知 |
| S060 | nicegram.vip.js | — | — | 返回网页 |
| S061 | nio.js | 2448 | 974281d70223561e | 完成、网络、存储、通知 |
| S062 | pipixia.adblock.js | 2410 | 299d72d3c7c7ff7f | 响应、完成 |
| S063 | pixivAds.js | 21331 | 249eabc913b8210c | 响应、完成、混淆 |
| S064 | qidian.js | 5761 | e599a063040ecb22 | 请求、响应、完成、通知 |
| S065 | qmkg.js | 2295 | 540193ab2f4ab777 | 完成、网络、存储、通知 |
| S066 | qqmusic.js | 2972 | bce56475fd5145f3 | 完成、网络、存储、通知 |
| S067 | qunar.js | 2413 | 0cd8efbf5b13ca53 | 完成、网络、存储、通知 |
| S068 | reddit.js | 7872 | 9fba62bb23f38607 | 请求、响应、完成、混淆 |
| S069 | resource-parser.js | 354494 | 00dbc1ded3cb2a4f | 字节、完成、通知、策略/环境、富通知、动态代码、超 256 KiB |
| S070 | revenuecat.vip.js | — | — | 返回网页 |
| S071 | rrtv_json.js | 24563 | 1f5732fce78864d5 | 请求、响应、完成、网络、存储、通知、定时器、富通知 |
| S072 | server-info-pure.js | — | — | 返回网页 |
| S073 | setu.js | 1560 | 56b79acf964c1804 | 网络、通知、富通知 |
| S074 | sfexpress.js | 11277 | 7cdeea544f8e0d54 | 完成、网络、存储、通知、定时器、富通知 |
| S075 | shuxiangmendi.js | 10751 | 23239b4c9f3dfb3d | 请求、完成、网络、存储、通知、定时器、富通知 |
| S076 | smzdm.js | 70554 | 15ad868edda76edf | 字节、完成、网络、存储、通知、定时器、富通知 |
| S077 | smzdm_json.js | 2631 | cbcabf770447117a | 请求、响应、完成 |
| S078 | soutushenqi.vip.js | — | — | 返回网页 |
| S079 | spotify-json.js | 381 | 41cf1074770cdef3 | 请求、完成 |
| S080 | spotify-lyric.js | 80887 | 581d095b13b2a94f | 响应、字节、完成、网络、存储、通知、参数、策略/环境、定时器、富通知、动态代码 |
| S081 | spotify-proto.js | 71920 | 2e6850e888d09290 | 请求、响应、字节、完成、通知、定时器、动态代码 |
| S082 | spotify-qx-header.js | 135 | 77267bc9bdcc8a2b | 请求、完成 |
| S083 | streaming-ui-check.js | 25217 | 64970f9a7b230da0 | 完成、网络、通知、策略/环境、定时器、富通知 |
| S084 | suishouji.ads.js | — | — | 返回网页 |
| S085 | suning.js | 13025 | e5bc3fae007e7bfb | 完成、网络、存储、通知 |
| S086 | tclx.js | 12080 | b7216d6458087446 | 请求、完成、网络、存储、通知、定时器、富通知 |
| S087 | TestFlightAccount.js | 19268 | 30fbd3001671beb3 | 请求、字节、完成、网络、存储、通知、参数、定时器、富通知 |
| S088 | tieba-json.js | 9971 | 91040c0d5bf90635 | 请求、响应、完成、通知 |
| S089 | tieba-proto.js | 97069 | 6015d737870b6d89 | 请求、响应、字节、完成、通知、参数 |
| S090 | tieba.js | 16432 | 8e1e250de9851d5b | 完成、网络、存储、通知、定时器、富通知 |
| S091 | unlock.js | 2997 | a9f8bd6dd3af0476 | 请求、响应、完成、网络、存储、通知 |
| S092 | v2ex.js | 1505 | 329de36bccc732fa | 完成、网络、存储、通知 |
| S093 | videoqq.js | 5280 | 92b403bc24c5ae93 | 完成、网络、存储、通知 |
| S094 | vvebo.js | 2169 | 998fc916e42156e3 | 请求、响应、完成、存储 |
| S095 | weibo_json.js | 15462 | 1714a128eb1e2cc5 | 请求、响应、完成、动态代码 |
| S096 | weixin110.js | 88342 | 46067f2f84b38afe | 响应、字节、完成、网络、存储、通知、参数、策略/环境、富通知 |
| S097 | weread.js | 2170 | 6431690b99d30635 | 请求、响应、完成 |
| S098 | wmmeituan.js | 2498 | 3fbf2ba918f040a3 | 完成、网络、存储、通知 |
| S099 | wps.js | 20531 | 5bf3af6f97c8ad6e | 完成、网络、存储、通知、定时器、富通知 |
| S100 | wykl.js | 2274 | 78f1c7d60539ffbb | 完成、网络、存储、通知 |
| S101 | ximalaya.js | 13764 | a00c8a2d2cfe74f4 | 完成、网络、存储、通知、定时器、富通知 |
| S102 | ximalaya_json.js | 2236 | 2b0cb0abf3cf9eaf | 请求、响应、完成 |
| S103 | youku.adblock.js | 30829 | 149722db19dbb515 | 请求、响应、完成、混淆 |
| S104 | youtube.response.js | 132973 | f98483d5f5017514 | 请求、响应、字节、完成、网络、存储、通知、参数、富通知 |
| S105 | zhangshanggongjiao.js | 989 | 0a2ebfbf41ed4b7d | 响应、完成 |
| S106 | zheye.min.js | 32349 | 41863c4c0ce5eefb | 请求、响应、字节、完成、网络、存储、通知、策略/环境、定时器、富通知 |
| S107 | zhihu.ads.js | — | — | 返回网页 |
| S108 | zxhc.js | 10063 | f4da18928f828091 | 完成、网络、存储、通知、定时器、富通知 |
| S109 | weibo_search_info.json | 130 | 5404166f304ace3d | 完成 |
| S110 | weibo_search_topic.json | 378 | 57881f577f253467 | 完成 |
