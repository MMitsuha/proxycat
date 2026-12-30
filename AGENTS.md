# AGENTS.md

本文件面向在本仓库中工作的编码 agent，也适用于人类贡献者。动手前先读 README 的[编译](README.md#编译)与[版本号](README.md#版本号)两节。

## 仓库速览

- ProxyCat 是 meow-rs 的原生 iOS / macOS 客户端，使用 SwiftUI 和系统 VPN 扩展。
- `ApplicationLibrary/`：两端共用的界面与视图模型；`Library/`：模型、存储与服务。
- `Pcat/` 包含 iOS 与 macOS 的共享宿主入口，桌面菜单与配置在 `Pcat/macOS/`。`PcatExtension/` 包含两端的 Packet Tunnel 扩展，`PcatControl/` 包含 iOS 控制中心开关。
- `meow-rs/` 是个人 fork 子模块，`libmeow/` 通过 Cargo 路径依赖编译为 `Frameworks/MeowCore.xcframework`。代理和分流使用 YAML，模块和 MITM 使用内核原生 Surge 接口。
- `tools/proxycat_build/`：`build.py` 的实现；`Tests/`：Swift 单元测试与 UI 测试。
- 以下产物由脚本生成，不要提交：`ProxyCat.xcodeproj/`、`Frameworks/`、`build/`、`BundledAssets/geo/`、`BundledAssets/ui/`、`libmeow/target/`。

## 必须遵守的三条规则

### 1. 每次修改 README 都重新拍摄截图

**每次改动 `README.md` 后，必须重新拍摄截图，并在同一份提交里替换 `assets/` 下的图片。**

1. 用当前构建运行应用：iOS 用 `python3 build.py build sim`，macOS 用 `python3 build.py build macos --adhoc --run`；首次构建见 README。可选用 UI 测试里的截图附件辅助取图。
2. 界面语言切到简体中文，连接状态用示例数据（示例订阅、示例节点、示例流量），不要出现真实服务器地址、令牌或个人信息。
3. 逐项对照 README「截图」表格重拍：已有文件名保持不变；新增页面要补 PNG 并同步增加表格列，删除页面时一并删掉图片与表格列。
4. 图片宽度与现有表格一致（手机截图对应 `width="200"` 的列，网页编辑器为 720），替换后确认图片与下方说明文字对应。
5. 只改 README 的文案也要重拍；README 里展示的界面必须与同一份提交中的实现保持一致。

### 2. 每次提交都更新 CHANGELOG.md 的「未发布」

**每次 `git commit` 都必须在 `CHANGELOG.md` 的「未发布」小节里补充或改写条目，让该小节出现在本次提交的改动中。**

1. 用户可见的变化写进「新增 / 变更 / 修复 / 移除」对应分组，描述行为而不是实现。
2. 纯内部改动（重构、测试、文档、构建脚本）也要记一条简短的「变更」，说明对维护者或用户的影响。
3. 与「未发布」已有条目相关的迭代，改写原条目，不要重复追加。
4. 不允许出现「未发布」未被触碰的提交；如果这次提交只是修正上一条条目，直接改那一条即可。
5. 发布时由规则 3 把这个小节归档成版本号。

### 3. 每次打 tag 发布版本都归档 CHANGELOG.md

**每次发布版本、给仓库打 tag 时，必须把「未发布」归档成正式版本。**

1. 把「未发布」小节改成 `## [x.y.z] - YYYY-MM-DD`：`x.y.z` 与 `VERSION` 一致，日期为打 tag 当天。
2. 条目按「新增 / 变更 / 修复 / 移除」分组，只写用户可见的变化，内部重构合并成一条。
3. 在文件顶部重新加上「未发布」小节，作为下一次发布的草稿。
4. 同步版本号并重新生成工程：`echo x.y.z > VERSION && python3 build.py project`。
5. 打附注 tag，消息沿用现有格式：`git tag -a x.y.z -m "ProxyCat x.y.z"`。
6. 已发布版本的条目保持原样，补充说明写进新的「未发布」。

## 提交前检查

- `python3 build.py test rust`
- `python3 -m unittest discover -s tools/tests -t . -v`
- `xcodebuild test -scheme Library`
- 新增或修改界面文案时，同步更新 `Localizable.xcstrings` 中的简体中文、日本語、Русский 与 العربية 翻译。
- 提交信息用英文祈使句作标题（如 `Review Surge permissions before enabling modules`），正文说明动机与影响。
- 版本号写在 `VERSION`，构建号由当前提交数自动递增；发布流程见上文规则 3。
