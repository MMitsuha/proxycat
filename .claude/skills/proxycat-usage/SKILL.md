---
name: proxycat-usage
description: ProxyCat 应用（mihomo 的 iOS / macOS 客户端）的使用方法：添加配置、连接 VPN、仪表盘、代理与节点管理、连接列表、日志、MITM 改写、网页配置编辑器、自动连接、统计与备份。Use when the user asks how to operate or use the ProxyCat app — importing profiles, connecting, dashboard, proxies, nodes, connections, logs, MITM rewriting, web editor, auto-connect, statistics, backup.
---

# ProxyCat 程序使用

回答「ProxyCat 怎么用」类问题（操作路径、功能行为、平台差异）时加载本 skill。ProxyCat 是 mihomo 的原生 iOS（17+）/ macOS（14+）客户端，SwiftUI 界面 + 系统 VPN 扩展 + 内置 mihomo 内核，两端共享同一套配置格式。

## 先读这些文件

- `README.md` 的「用法」一节（第 53–153 行）：安装、添加配置、连接、App 覆盖项、日常功能、HTTPS 改写、网页编辑、注意事项的权威描述。
- `docs/mitm.md`：MITM 证书安装（含 iOS / macOS 差异）、YAML 形状、动作列表、JavaScript 规则、日志查看。
- `docs/examples/javascript.md`：脚本任务示例（手动回显、本地便签、定时记录、测试通知、联网回显）与回显服务 `js-echo.py` 的用法。
- `sample-profile.yaml`：最小示例配置，注释说明哪些字段会被 App 覆盖。

## 核心操作路径

**安装**：TestFlight 公测，或按 README「编译」一节自行编译安装。

**添加配置**（「配置」标签页）：① 通过「文件」或系统共享菜单导入 `.yaml` / `.yml`；② 订阅链接下载（下拉列表可逐条刷新）；③ 粘贴 YAML 或新建后用内置编辑器编写。首次安装自动创建一份取自内置模板的「默认」配置。配置即标准 mihomo YAML。

**连接 / 断开**：在「配置」页选中配置 → 「仪表盘」点连接；首次连接系统请求添加 VPN 配置。断开：应用内再点连接按钮；iOS 18+ 控制中心「ProxyCat VPN」控件；macOS 菜单栏图标。

**节点管理**：「配置」页长按或左滑配置 →「节点管理」（macOS 用行尾操作菜单）。支持复制分享链接后点「+」→「粘贴」解析填充表单，也可选协议手动新建；编辑节点可增删 `sni`、`network`、`ws-opts` 等选项，保存时校验并写回 YAML。

**代理**：「代理」页有「代理组」与「提供者」两个标签；可调排序、卡片 / 列表布局、隐藏不可用节点、批量测速；提供者支持一键全部更新。

**连接**：点仪表盘活动连接数进入列表；可搜索、排序、单条或全部关闭；单条详情显示路由与命中的规则。

**日志**：「日志」页实时查看。录制门槛决定内核记录哪些消息，工具栏下方的级别 chips 决定显示哪些级别（低于门槛的级别置灰）。向上翻阅时新日志不会拉回底部，右下角悬浮按钮显示新增条数，点按回到最新。操作菜单支持全部复制、分享、清空。「已保存日志」按会话列出，正在写入的会话带 LIVE 标记。

**自动连接**：设置中按 Wi-Fi（SSID）、蜂窝网络或默认动作配置。

**统计与备份**：设置中统计页展示 7 / 14 / 30 天流量；iCloud 备份同步配置与偏好，日志、缓存和 MITM 私钥不上传。

**iOS 本机服务回环**：「设置 → 高级」可选启用通过 `10.7.0.1` 的 TCP 回环访问本机服务（默认关闭，VPN 重连后生效）。

## MITM（HTTPS 改写）三步

1. 设置 → MITM 证书，生成并安装本地根证书。
2. 信任：iOS 依次到 设置 → 通用 → VPN 与设备管理 安装描述文件，再到 设置 → 通用 → 关于本机 → 证书信任设置 开启完全信任；macOS 在钥匙串访问中打开证书，信任设为「始终信任」。
3. 配置列表右滑目标配置进入 MITM，编辑域名、端口、ECH 策略与重写规则，保存立即生效。

规则按 URL 正则匹配，请求 / 响应阶段各执行第一条命中的规则；支持拒绝、重定向、文本替换与内联 JavaScript（含二进制 `response-js-binary`）。细节与限制见 `docs/mitm.md`。

## 网页配置编辑器

设置 → 网页配置编辑器，启用开关；默认端口 `8787`（可改 `1024...65535`）。设备与电脑同一局域网，电脑浏览器打开页面显示的地址。点 **Copy Link** 复制带令牌链接，或 **Copy Token** 手动输入。服务只在应用前台时运行，首次使用需允许「本地网络」权限。注意它与仪表盘 **Open Web UI**（mihomo 控制面板）不同，只用于编辑本机配置。相关实现：`Library/Services/WebConfigServer.swift`、`ApplicationLibrary/Settings/WebEditorSettingsView.swift`。

## 关键事实：App 运行时覆盖的配置项

用户对照 YAML 与实际行为困惑时，说明以下覆盖（编辑器和导出的 YAML 保留原值；mihomo Web 控制器直接重载是独立入口）：

- `log-level`：取「日志」页选择（默认 `warning`），订阅写 `debug` 也只记录警告与错误；连接期间调整立即生效。
- `dns.enable`、`dns.enhanced-mode`：固定为 `true` 和 `redir-host`；YAML 写 `fake-ip` 时查询仍返回真实 IP，上游仍由 `dns.nameserver` 等决定。
- `profile.store-selected`、`profile.store-fake-ip`：均为 `true`。
- `geodata-loader`：`standard` 被替换为 `memconservative`。
- Web 控制器（「设置 → Web UI → 停用 Web 控制器」默认开启）：`external-controller-unix` 为 App Group 下 `controller.sock`；开启控制器时 `external-controller` 为 `127.0.0.1:9090`、`external-ui` 为 `ui`、CORS 仅限 localhost。
- 系统隧道：`tun.enable`、`tun.file-descriptor`、`tun.device`、`tun.stack: gvisor`、`tun.mtu: 1500`、隧道地址 `198.18.0.1/16` 与 `fd00:7f::1/64`、`auto-route` 等均 false、顶层 `interface-name` 为空、`routing-mark: 0`、各类 route-address 清空。完整表见 README 第 103–114 行。

## 注意事项

- MITM 根证书私钥仅保存在本机，勿导出或提交到仓库。
- 网页配置编辑器是局域网明文 HTTP，建议只在可信网络下开启。
- 导入和保存时 App 用 mihomo 校验 YAML（`libmihomo/binding.go` 的 `Validate`），`geodata-loader: standard` 按 `memconservative` 解析；校验期间临时 `profile.store-fake-ip: false`。

## 回答问题的方式

- 先确认平台（iOS / macOS）与系统版本（控制中心控件需 iOS 18+，回环选项仅 iOS）。
- 操作路径用应用内实际名称（「配置」「仪表盘」「代理」「日志」「已保存日志」等），界面有五种语言，用户可能用英文界面提问。
- 涉及配置字段行为时，对照上面的覆盖表，不要只复述 YAML 字面值。
- 需要更细的步骤时读上面列出的文档，不要凭记忆编造。