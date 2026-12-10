---
name: proxycat-config
description: 编写与修改 ProxyCat 使用的 mihomo YAML 配置：配置结构与最小模板、节点与代理组、规则、DNS、MITM 改写规则与 JavaScript、订阅与分享链接导入、保存与导入时的校验行为、网页编辑器工作流。Use when writing, editing, reviewing or debugging ProxyCat / mihomo YAML configuration — profiles, proxies, proxy-groups, rules, DNS, MITM rewrite rules and scripts, subscription and share-link import, validation behavior.
---

# ProxyCat 配置编写

为用户编写、修改或审查 ProxyCat 配置（标准 mihomo YAML）时加载本 skill。配置可来自本地文件、订阅链接、粘贴或内置编辑器；保存与导入前统一由 mihomo 校验。

## 先读这些文件

- `sample-profile.yaml`（仓库根目录）：最小示例配置，含逐行注释，说明哪些字段被 App 覆盖。
- `docs/mitm.md`：`mitm` 段的 YAML Shape、全部 action、JavaScript 规则接口、body 适用条件与执行限制。
- `docs/examples/`：`javascript.md`（脚本任务与回显服务）、`js-rewrite.yaml`（四条请求与响应规则）、`js-jobs.yaml`（五个脚本任务）、`youtube-response.yaml`（YouTube 广告二进制响应改写）。
- `README.md` 第 80–116 行「App 会覆盖哪些配置项」：运行时覆盖的完整表格。
- `libmihomo/binding.go` 的 `Validate`、`libmihomo/mitm_pattern.go` 的 `ValidateMitmRulePattern` / `ValidateMitmRuleScript`：校验入口；`libmihomo/proxy_editor.go` 与 `proxy_schema.go`：节点结构化编辑与选项 schema。

## 编写规则

1. **以 `sample-profile.yaml` 为起点**，不要凭空发明结构。必需骨架：`mode`、`mixed-port`、`tun`、`dns`、`proxy-groups`、`rules`；`DIRECT` 内置，最后一条写 `MATCH,<组名>` 兜底。
2. **配置就是标准 mihomo YAML**：订阅、规则集（`rule-set:`）、常见代理协议原样可用；域名列表语法（`example.com`、`+.example.com`、`*.example.com`、`geosite:`、`rule-set:`）与 mihomo 一致。
3. **不要依赖被 App 覆盖的字段的 YAML 值**：`log-level`、`dns.enhanced-mode`（运行时固定 `redir-host`）、`tun.*` 多数项、`geodata-loader`（`standard` → `memconservative`）、Web 控制器字段。写了无害，但行为以 App 覆盖为准（完整表见 README 第 80–116 行）。
4. **节点条目**：分享链接（`ss://` 等）经「节点管理 → + → 粘贴」解析；结构化编辑协议字段与选项（`sni`、`network`、`ws-opts`、`plugin-opts`、`obfs-opts` 等，见 `proxy_schema.go`），保存时校验后写回 YAML。直接改 YAML 时遵循 mihomo  proxies 格式。
5. **MITM 段**（每份配置独立）：

   ```yaml
   mitm:
     enable: true
     domain:            # 可选；省略即覆盖所有域名
       - +.example.com
     ports: [80, 443]   # 启用 MITM 时保留或加入 443
     encrypted-sni-policy: skip   # skip（默认）/ mitm / reject
     rules:
       - url: '^https?://ads\.example\.com/.*'   # 正则，域名点写成 \.
         action: reject
         enabled: true          # 省略即启用；false 跳过
         author: 备注
         description: 说明
   ```

   - 请求侧 action：`reject`、`reject-200`、`reject-img`、`reject-dict`、`reject-array`、`302`、`307`（`new` 可用 `$1` 捕获组）、`request-header`、`request-body`、`request-js`、`request-js-binary`。
   - 响应侧 action：`response-header`、`response-body`、`response-js`、`response-js-binary`。
   - **每个阶段只执行第一条命中的规则**：专用规则必须放在会匹配同一 URL 的通用规则之前。
   - 文本替换的 `old` 是正则，`new` 可引用捕获组；省略 `old` 替换整行 / 整个 body。body 改写适用于文本、JSON、XML、Atom、XHTML、表单编码；单个 body 传输与解码各限 1 MiB，超限原样通过。
6. **JavaScript 规则**：`request-js` / `response-js` 内联函数改文本；`*-js-binary` 在 `rewrite(response)` 中用 `response.bodyBytes`（`Uint8Array`）处理 protobuf / octet-stream，经 `response.request.headers` 读请求头。脚本源码上限 256 KiB，单次执行 250 ms、堆 16 MiB；`storage` 可在本机保存字符串供后续请求读取。接口细节与示例见 `docs/mitm.md` 与 `docs/examples/javascript.md`。
7. **脚本任务**：`mitm.jobs` 支持 `cron`（五字段，设备本地时间）、`storage`、`proxycat.http`（`network-hosts` 只填主机名或 IP）、系统通知；任务通过 `run(event, done)` 接收输入。参考 `docs/examples/js-jobs.yaml`。
8. **YouTube 去广告示例**：活动配置尚无 `mitm` 时可复制整个 `docs/examples/youtube-response.yaml`；已有 `mitm` 时启用 MITM、在 `ports` 保留或加入 443，把 `response-js-binary` 规则放在通用响应规则之前；`mitm.domain` 已限定域名时需补入 `youtubei.googleapis.com`。

## 校验与导入

- 保存 / 导入前调用 mihomo 校验（`libmihomo/binding.go` `Validate`）；`geodata-loader: standard` 按 `memconservative` 解析，校验期间临时 `profile.store-fake-ip: false`。
- YAML 选择 `fake-ip` 时其参数仍须通过校验；连接时才切换到 `redir-host`。
- MITM 规则的 `url` 正则与脚本源码分别经 `ValidateMitmRulePattern` / `ValidateMitmRuleScript` 预检；改规则后以保存时的校验结果为准。
- 订阅链接可逐条刷新；多份配置支持合并（见 CHANGELOG「Profiles 多选合并」相关改动，`libmihomo/merge_profiles.go`）。

## 工作流

- **在电脑上编辑**：应用内 设置 → 网页配置编辑器（默认端口 `8787`，令牌保护，仅前台运行），电脑浏览器打开后直接改 YAML，保存即校验。实现见 `Library/Services/WebConfigServer.swift`。
- **改完验证**：MITM 规则可配合 `docs/examples/js-echo.py` 回显服务与 curl（走本机混合端口 `7890`）验证；脚本任务在 设置 → 脚本任务 手动运行。
- **排查「YAML 写了但不生效」**：先对照 App 覆盖表（log-level、DNS 模式、tun、geodata-loader、Web 控制器），再检查规则顺序（首条命中）与 `enabled` 字段。

## 注意事项

- 改 `README.md` 展示的界面或配置示例时，遵守 AGENTS.md 三条规则（截图、CHANGELOG、归档）。
- 新增或修改界面文案需同步 `Localizable.xcstrings` 的五种语言；纯配置示例（yaml）不在此列。
- 提交信息用英文祈使句标题，正文说明动机与影响。