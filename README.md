<div align="center">
  <a href="https://github.com/MMitsuha/proxycat">
    <img src="assets/banner.svg" alt="ProxyCat — 面向 iOS 与 macOS 的原生 meow-rs 客户端" width="100%">
  </a>

  <br><br>

  <p>
    <a href="https://testflight.apple.com/join/rC17t4nQ"><img src="https://img.shields.io/badge/TestFlight-公测-0071E3?style=flat-square&logo=apple&logoColor=white" alt="TestFlight 公测"></a>
    <a href="https://github.com/MMitsuha/proxycat/releases"><img src="https://img.shields.io/github/v/release/MMitsuha/proxycat?style=flat-square&label=Release&color=155443" alt="GitHub Releases"></a>
    <a href="https://t.me/+DkPSLsB8l6U0ZTU1"><img src="https://img.shields.io/badge/Telegram-群组-26A5E4?style=flat-square&logo=telegram&logoColor=white" alt="Telegram 群组"></a>
    <a href="LICENSE"><img src="https://img.shields.io/github/license/MMitsuha/proxycat?style=flat-square&label=License&color=2D5F49" alt="MIT License"></a>
    <img src="https://img.shields.io/badge/Platform-iOS%2017%2B%20%7C%20macOS%2014%2B-1E3A2F?style=flat-square" alt="iOS 17+ | macOS 14+">
  </p>

  <p>
    <strong>面向 iOS 与 macOS 的原生 <a href="https://github.com/meow-rs/meow-rs">meow-rs</a> 客户端</strong>
    <br>
    <sub>SwiftUI 原生界面 · 系统 Packet Tunnel 扩展 · 离线规则诊断 · Surge 模块与 HTTPS 改写 · 多维流量分析</sub>
  </p>

  <p>
    <a href="#简介">特性总览</a> ·
    <a href="#截图">界面截图</a> ·
    <a href="#用法">快速上手</a> ·
    <a href="#https-改写与模块">MITM 与模块</a> ·
    <a href="#运行时配置覆盖">配置覆盖</a> ·
    <a href="#编译">编译</a> ·
    <a href="#文档">文档</a>
  </p>
</div>

---

## 简介

ProxyCat 通过系统 VPN 扩展在 iPhone、iPad 和 Mac 上运行 [meow-rs](https://github.com/MMitsuha/meow-rs/tree/5ace53975cb654b8d26b7359bbe7390cb2c7ef61)。配置、代理管理和诊断界面使用 SwiftUI。内核通过 Rust 静态库直接连接 Packet Tunnel，支持 IPv4、IPv6、TCP、UDP 和 DNS。

> [!IMPORTANT]
> 这是一次破坏性更新。普通代理与分流保留 YAML，MITM 和模块只支持内核可完整执行的 Surge 子集。新版使用独立存储，不迁移旧配置、证书、授权或 iCloud 备份。升级前请在旧版导出配置并断开 VPN。详见[换核与重新导入](docs/meow-rs.md)。

| 功能 | 可以做什么 |
| --- | --- |
| 配置 | 从文件、剪贴板、订阅或网页导入 YAML，校验后保存。支持订阅用量提醒、节点级编辑和多份配置合并。 |
| 代理 | 切换代理组、按提供者筛选、测试延迟，查看节点质量历史。 |
| 规则 | 离线体检、模拟匹配、按行定位、修改单条策略，对比更新前后的分流结果。 |
| 模块 | 按全局或单份配置管理 Surge 原文和参数，复核最终主机范围和规则顺序。 |
| 观测 | 查看连接、日志、HTTP 抓包、DNS 结果、网络事件与流量统计。 |
| 系统入口 | iOS 控制中心开关和小组件，macOS 菜单栏状态与快捷操作。 |

## 截图

以下截图来自简体中文界面，连接状态、订阅、主机、模块和流量均为示例数据。

| 仪表盘 | 配置列表 | 统计 | 设置 |
| :---: | :---: | :---: | :---: |
| <img src="assets/dashboard.png" width="200" alt="仪表盘"> | <img src="assets/profiles.png" width="200" alt="配置列表"> | <img src="assets/statistics.png" width="200" alt="统计"> | <img src="assets/settings.png" width="200" alt="设置"> |

| 网络诊断中心 | 规则匹配测试 | 配置体检 | 内核与资源 |
| :---: | :---: | :---: | :---: |
| <img src="assets/network-diagnostics.png" width="200" alt="网络诊断中心"> | <img src="assets/rule-test.png" width="200" alt="规则匹配测试"> | <img src="assets/profile-doctor.png" width="200" alt="配置体检"> | <img src="assets/diagnostics.png" width="200" alt="内核与资源"> |

<details>
<summary>查看配置、节点、模块、证书与日志</summary>

| 导入配置 | 配置操作 | 管理节点 | YAML 编辑器 |
| :---: | :---: | :---: | :---: |
| <img src="assets/profile-import.png" width="200" alt="导入配置"> | <img src="assets/profile-actions.png" width="200" alt="配置操作"> | <img src="assets/profile-nodes.png" width="200" alt="管理节点"> | <img src="assets/profile-editor.png" width="200" alt="YAML 编辑器"> |

| 添加节点 | 编辑节点 | 自动连接 | 已保存日志 |
| :---: | :---: | :---: | :---: |
| <img src="assets/profile-node-import.png" width="200" alt="添加节点"> | <img src="assets/profile-node-editor.png" width="200" alt="编辑节点"> | <img src="assets/auto-connect.png" width="200" alt="自动连接"> | <img src="assets/saved-logs.png" width="200" alt="已保存日志"> |

| Surge 模块 | 模块编辑 | 模块参数与授权 | 权限与影响范围 |
| :---: | :---: | :---: | :---: |
| <img src="assets/modules.png" width="200" alt="Surge 模块"> | <img src="assets/module-editor.png" width="200" alt="模块编辑"> | <img src="assets/module-parameters.png" width="200" alt="模块参数与授权"> | <img src="assets/module-impact.png" width="200" alt="权限与影响范围"> |

| 确认生效规则 | MITM 证书 | HTTPS 活动和抓包 |
| :---: | :---: | :---: |
| <img src="assets/module-review.png" width="200" alt="确认生效规则"> | <img src="assets/mitm-certificate.png" width="200" alt="MITM 证书"> | <img src="assets/mitm-logs.png" width="200" alt="HTTPS 活动和抓包"> |

</details>

<p align="center"><img src="assets/web-editor.png" width="720" alt="网页配置编辑器"></p>

## 用法

可通过 [TestFlight](https://testflight.apple.com/join/rC17t4nQ)、[GitHub Releases](https://github.com/MMitsuha/proxycat/releases) 或自行构建安装。分支代码不代表已经发布的版本。GitHub 的 iOS 包需自行签名。macOS 预览版可查看界面，连接 VPN 需要带有 Network Extension 和应用组权限的签名版本。

1. 首次启动会创建直连配置。打开「配置」右上角的加号，导入标准 YAML，或参考 [sample-profile.yaml](sample-profile.yaml) 添加节点。订阅更新会覆盖所下载的文档，本地修改前先导出。
2. 选择生效配置。可在「网络诊断中心」打开配置体检和规则匹配测试，再从仪表盘连接。首次连接按系统引导添加 VPN。
3. 在「代理」选择节点和测速。在「日志」调整录制级别，或查看本次连接的事件。设置中的流量统计可按日期查看和导出，短连接的明细归因可能不完整。
4. 在可信局域网中可打开「设置 → 网页编辑器」，使用应用提供的链接编辑 YAML。令牌只用于当前会话。完成后关闭编辑器。可选的本机 Web 控制面板另有开关，不影响原生控制功能。

### iOS 局部路由

只希望接管特定地址时，在 iOS 主配置中明确列出所需网段。下例只把一个地址上的 TCP 连接交给本机回环。

```yaml
proxycat-ios-route-mode: profile
tun:
  route-address: [10.7.0.1/32]
  loopback-address: [10.7.0.1]
rules:
  - MATCH,DIRECT
```

全局接管时可保留 `loopback-address` 并将模式设为 `full`。局部模式不替换系统 DNS，macOS 不接受该模式。修改路由设置后重新连接。

## HTTPS 改写与模块

「配置 → 模块」管理全局模块，单份配置下的「模块」只影响对应配置。支持 `.sgmodule` 文件、粘贴和 HTTPS 下载。先检查原文、授权和合并后的生效范围，再应用。自动下载的变更需要复核。

- `[Rule]` 的分流规则先于主配置执行。单纯分流无需证书。
- `[MITM]` 只接受内核的 `hostname` 指令。`[Header Rewrite]` 可添加、替换或删除允许修改的头字段。HTTPS 处理需要本机证书和明确授权。
- 含脚本、URL 改写、正文改写、面板或其他未支持段的模块会整份拒绝。旧自有 MITM YAML、Loon、Quantumult X 和 Stash 格式没有转换入口。

详见[证书、采集与兼容性复测](docs/mitm.md)和[示例模块](docs/examples/header.sgmodule)。

## 运行时配置覆盖

宿主管理路由、内核日志级别、代理组选择缓存和控制接口，忽略订阅中的入站监听及外部控制器设置。DNS 默认使用真实地址和隧道接管，允许 `tun.dns-mode: disabled`。外部插件与脚本运行时关闭。应用会拒绝主配置中的模块和身份字段，即使值为空或已关闭。完整约束及节点协议见[换核说明](docs/meow-rs.md)。

## 编译

使用 macOS、Xcode 26 或更高版本、Python 3.10+、Git、XcodeGen、CMake 和 rustup。建议使用[子模块固定的 Rust 工具链](meow-rs/rust-toolchain.toml)。

```sh
git clone --recurse-submodules https://github.com/MMitsuha/proxycat.git
cd proxycat
python3 build.py core init
python3 build.py core tools
python3 build.py setup --assets
python3 build.py doctor
```

内核来自 [MMitsuha/meow-rs](https://github.com/MMitsuha/meow-rs)，由 Git 子模块和 [Cargo.lock](libmeow/Cargo.lock) 固定版本。工程和 XCFramework 均为构建产物。切换内核或修改 Rust 封装后，先重新执行 `python3 build.py core build`。真机和 macOS VPN 签名可通过 `XCODE_DEVELOPMENT_TEAM` 指定团队。

| 命令 | 用途 |
| --- | --- |
| `python3 build.py project` | 重新生成 Xcode 工程 |
| `python3 build.py build sim` | 编译 iOS 模拟器应用 |
| `python3 build.py build macos --adhoc --run` | 运行独立的 macOS 界面预览 |
| `python3 build.py test rust` | 按锁文件测试 Rust 桥接与内核集成 |
| `python3 build.py test python` | 测试构建与发布工具 |
| `python3 build.py test macos` | 运行 macOS 共享库测试 |
| `python3 build.py test sim --destination 'platform=iOS Simulator,name=iPhone 17 Pro'` | 在指定模拟器运行共享库测试，附加 `--ui` 运行界面测试 |
| `python3 build.py ci` | 检查 Git 变更、版本、更新日志并运行本地测试 |

### 版本号

营销版本保存在 [VERSION](VERSION)，构建号按当前 Git 提交数计算。每次提交都更新 [CHANGELOG.md](CHANGELOG.md) 的「未发布」。发布时归档更新记录、同步版本号、重新生成工程并创建附注标签。详见[发布流程](docs/release.md)与[协作约定](AGENTS.md)。

## 文档

[构建命令](docs/build.md) · [打包与发布](docs/release.md) · [换核和回退](docs/meow-rs.md) · [Surge 模块](docs/mitm.md) · [更新日志](CHANGELOG.md) · [MIT 许可证](LICENSE)
