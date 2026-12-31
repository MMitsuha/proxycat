# ProxyCat 打包与发布

先按[构建指南](build.md)准备内核、资源和工程。下面的版本号、构建号和文件名都是示例。运行 `python3 build.py COMMAND --help` 查看选项。**带 `--dry-run` 的示例只显示计划**，明确要执行时再去掉该参数。预演不会检查远程状态、证书或本地文件是否齐全。

## 自动发布 GitHub Release

向 GitHub 推送形如 `1.2.0` 的附注标签后，[GitHub Release 工作流](../.github/workflows/release.yml)会自动创建公开 Release。推送分支、提交 PR、手动运行普通 CI 和删除标签都不会发布。流程只使用 GitHub Actions 自带的 `GITHUB_TOKEN`，无需 Apple 证书、描述文件或 App Store Connect 密钥。

| 下载文件示例 | 安装条件 |
| --- | --- |
| `ProxyCat-1.2.0-iOS-Unsigned.ipa` | iOS 真机 Release 包，未签名。需要自行签名，宿主和各扩展必须使用匹配的 App Group、iCloud 和 Network Extension 权限。普通侧载签名可能无法启用 VPN |
| `ProxyCat-1.2.0-macOS-Preview-NoVPN.dmg` | 包含 `ProxyCat Preview.app` 和「应用程序」快捷方式。预览应用使用本地临时签名，独立的 `.Preview` 标识，不提供 VPN，未经 Apple 公证，系统可能阻止打开 |

1. 运行 `python3 build.py release prepare 1.2.0`，核对并提交 `VERSION` 和 `CHANGELOG.md`。准备前请先提交待归档的日志条目。
2. 当天运行 `python3 build.py release tag 1.2.0`，再用 `python3 build.py release verify-tag 1.2.0` 核对标签、提交、版本号与日志日期。标签不加 `v` 前缀。
3. 推送已确认的提交，再执行 `git push origin refs/tags/1.2.0`。**推送该标签即触发公开发布**，无需再手动执行 `release github`。
4. 工作流先校验标签，再运行[完整 CI](../.github/workflows/ci.yml)。全部通过后，macOS 构建机使用同一份资源和内核生成两个安装包。发布任务只下载本次打包任务的产物，复核远程标签后上传两个附件，并将使用限制、该版本的更新日志和 SHA-256 写入发布说明。

运行普通 CI 和打包的任务只有仓库读取权限。只有最终的发布任务请求 `contents: write`。组织或仓库的 Actions 策略需要允许此权限。测试或打包失败时可修复问题后重试，已经存在同名发布或草稿时流程会停止，避免覆盖。

### 在本机验证同款安装包

```sh
python3 build.py setup --target release --assets
python3 build.py release package
```

产物保存在 `build/github/<版本号>/`。也可用 `--output DIR` 指定一个尚不存在的目录。两份产物都通过校验才会生成最终目录。只在本机打包不需要 Git 标签，也不会创建 GitHub Release。需要恢复模拟器切片时运行 `python3 build.py core build`。

## 从测试版到正式版

1. 运行 `python3 build.py version`，确认应用版本和构建号。执行 `python3 build.py release check` 检查仓库、签名与测试。
2. 上传一次构建，等待苹果完成处理。TestFlight 和 App Store 可以共用同一份合格的构建。
3. 按需更新测试说明、分配测试组。外部测试可能还要通过 Beta App Review。
4. 在 App Store Connect 准备正式版本页面、隐私和出口合规信息、截图及审核资料。用 `asc submit` 选定构建，按手动发布方式送审。
5. 审核通过后，用 `asc status` 确认状态为 `PENDING_DEVELOPER_RELEASE`。只有 `asc release` 才会请求正式上架。

### 账户和凭据

Xcode 签名团队通过 `--team` 或 `XCODE_DEVELOPMENT_TEAM` 指定。只做 Xcode 归档或导出时可使用 Xcode 已登录的开发者账户。Xcode 会按需更新自动签名描述文件。

App Store Connect 查询、上传前查重和 TestFlight 管理使用 Apple **团队 API Key**。在本机 shell 或 CI 的受保护环境中设置以下变量。

| 变量 | 用途 |
| --- | --- |
| `ASC_KEY_ID` | 团队 API Key 的 Key ID |
| `ASC_ISSUER_ID` | 团队 Issuer ID |
| `ASC_KEY_PATH` | 本机私钥 `.p8` 文件的路径。文件放在仓库外，限制本机读取权限 |
| `ASC_APP_ID` | 可选的 Apple 应用数字 ID。即使指定也会核对 `io.proxycat.Pcat` |
| `NOTARY_KEYCHAIN_PROFILE` | 可选的 macOS 公证凭据名称，需已用 notarytool 存入钥匙串 |

前三个变量要么同时设置，要么全部不设置。脚本用 Xcode 的 Swift 和 CryptoKit 在本机签发有效期 10 分钟的 JWT，进程内复用。不要把私钥内容写进命令行、项目文件或发布说明。API 权限应覆盖要执行的操作。

```sh
python3 build.py asc doctor
python3 build.py asc builds --platform ios --limit 10
python3 build.py asc status --platform macos --json
python3 build.py version check --platform ios
```

`asc doctor` 检查认证以及读取应用、构建、商店版本和测试组的权限。写权限由 Apple 在实际执行时检查。`version check` 检查本地构建号是否已使用，并显示最近上传的版本。iOS 按营销版本查重，macOS 跨营销版本查重。工具不会自动递增已归档的构建号。

## 归档、签名和导出

```sh
python3 build.py sign identities
python3 build.py sign profiles --platform ios
python3 build.py sign doctor --strict
python3 build.py archive ios
python3 build.py archive macos
python3 build.py archive list --json
python3 build.py sign verify --platform ios
python3 build.py export ipa --method app-store-connect
python3 build.py export pkg
python3 build.py export symbols --platform macos
```

- `archive all` 依次归档两个平台。默认 Release，可设置 `-c`、`--team`、`--derived-data` 和 `--output`。默认目录为 `build/archives/`，每份归档都有平台、版本、构建号和时间戳。目标切片缺失时会先重建 `release` 内核；已有切片则会核对 `meow-rs` 提交、封装源码和校验值，避免误用过期内核。
- `archive list --output DIR` 查看其他归档目录。`archive clean --platform ios --keep 2` 在默认目录中保留最近两份 iOS 归档，清理其余由本工具命名的完整 ProxyCat 归档。省略平台会处理两端，省略 `--keep` 将保留零份。
- `sign doctor` 检查签名身份和描述文件。`--strict` 要求每个目标都有匹配且有效的本地描述文件。`sign verify PATH` 检查实际应用或归档的签名、团队、Bundle ID、App Group、iCloud、Network Extension 以及各扩展权限。省略路径时检查最新归档。
- `export` 默认选择匹配平台的最新归档。正式分发时建议显式指定 `--archive PATH`。每次在 `build/exports/` 或 `--output DIR` 内新建独立目录。保留归档和符号，避免被 `clean` 清除。
- `export ipa` 还支持 `--method ad-hoc` 和 `--method development`。这两种方式分别使用 Xcode 的 `release-testing` 和 `debugging` 导出方式。

## 上传和管理 TestFlight

```sh
python3 build.py asc validate ios --archive /path/to/ProxyCat.xcarchive --dry-run
python3 build.py testflight upload ios --dry-run
python3 build.py asc upload macos --archive /path/to/ProxyCat.xcarchive --dry-run
python3 build.py testflight builds --platform ios --version 1.2.0
python3 build.py testflight groups
python3 build.py testflight notes --preview
python3 build.py testflight notes --platform ios --version 1.2.0 --build 315 --locale zh-Hans --file notes.txt --dry-run
python3 build.py testflight distribute --platform ios --version 1.2.0 --build 315 --group QA --dry-run
python3 build.py testflight expire --platform ios --version 1.2.0 --build 315 --dry-run
```

`asc validate`、`asc upload` 和 `testflight upload` 接受 `ios` 或 `macos`，省略 `--archive` 时先编译归档。验证使用 Xcode 的 validation 方法。两种上传命令都是上传到 App Store Connect，上传前根据归档元数据检查平台、应用标识和重复构建。**同一构建只需上传一次**。上传成功后还要等待苹果处理，上传本身不会分配测试组、送审或上架。

`testflight builds` 和 `asc builds` 可按平台、版本和 `--limit 1..200` 筛选。修改 TestFlight 时，平台默认 iOS，版本和构建号默认取自本地。`expire` 必须指定 `--build`，会立即结束该构建的测试。分发时可重复指定 `--group`，使用精确组名或 ID。

测试说明默认使用简体中文语言项。可指定 `--text`、`--file` 或从更新日志自动生成。默认使用当前版本的未发布草稿，空草稿或指定旧版本时读取对应归档。长草稿按完整条目裁剪，手动说明需为 1 至 4000 字符。建议先用 `--preview` 在本地审阅内容。指定其他语言时请提供相应译文。

## 审核和手动发布

```sh
python3 build.py asc submit ios --version 1.2.0 --build 315 --dry-run
python3 build.py asc status --platform ios --version 1.2.0
python3 build.py asc release ios --version 1.2.0 --dry-run
```

macOS 使用相同命令，将 `ios` 替换为 `macos`。省略 `--version` 和 `--build` 时取本地值。提交前会要求对应商店版本已存在、构建已处理且未过期，随后关联指定构建，**设置为手动发布**并提交审核。发现其他待审项目或多个草稿时会停止。Apple API 的多次写入无法整体回滚，中途失败时先检查线上版本和草稿。重试会识别已关联的同一版本，避免重复添加。

## 版本和 GitHub Release

`version set 1.2.0` 和 `version bump patch` 只修改 `VERSION`。递增还支持 `minor` 和 `major`。正式发布可以直接用 `release prepare` 一次更新版本和日志。构建号默认来自 Git 提交数，准备提交后需要重新确认构建号。

```sh
python3 build.py release check
python3 build.py release prepare 1.2.0 --dry-run
python3 build.py release tag 1.2.0 --dry-run
python3 build.py release github --version 1.2.0 --asset /path/to/ProxyCat.ipa --draft --dry-run
```

- `release check` 检查干净的工作区、`meow-rs` 子模块指针、版本、更新日志和两端的签名配置，默认运行 Rust、Python 和 macOS Library 测试。使用 `--skip-tests` 跳过测试时仍保留发布条件检查。
- `release prepare` 归档「未发布」并保留新草稿。执行前先提交日志变更。若刚执行了 `version bump` 或 `version set`，可直接用相同目标版本准备发布。使用 `--notes-file` 可提供已整理的用户可见说明，按 `### 新增`、`### 变更`、`### 修复`、`### 移除` 分组。工程重建失败时回滚本次写入。
- 按仓库约定审阅并提交准备好的版本和日志。当天执行 `release tag` 创建本地附注标签。该命令不会自动提交或推送。上述 GitHub 自动发布流程不执行 Apple 签名检查，也不上传到 TestFlight 或 App Store。
- 仅在需要手动发布时使用已认证的 `gh` 和 `release github`，避免与进行中的自动发布重复。命令校验远程和本地标签一致，使用标签中的版本说明，支持 `--notes-file` 覆盖。用 `--packages DIR` 上传 `release package` 生成的一对文件并附带下载说明和校验值，或重复指定 `--asset` 选择独立附件。默认不附加任何文件。保留 `--draft` 时创建草稿，去掉后创建公开发布。

## macOS 独立分发

```sh
python3 build.py export dmg --method developer-id --dry-run
python3 build.py export pkg --method developer-id --dry-run
python3 build.py sign verify /path/to/ProxyCat.app --developer-id --dry-run
python3 build.py sign notarize /path/to/ProxyCat.dmg --keychain-profile ProxyCat --dry-run
python3 build.py sign staple /path/to/ProxyCat.dmg --dry-run
```

`pkg` 默认导出 App Store Connect 安装包。`dmg` 默认使用 `local`，保留应用原签名，外层容器不签名。Developer ID 分发需要相应证书和支持应用权限的描述文件。使用 `--identity` 可指定 Developer ID Application（DMG）或 Developer ID Installer（PKG）。公证支持 APP、DMG、PKG 和 ZIP，等待 Apple 接受后再附加票据。ZIP 本身不能附加票据。

ProxyCat 的 Packet Tunnel 使用 App Extension。商店签名、Developer ID 和本机预览的权限各有要求。独立分发时还需在实际签名环境验证隧道扩展和 VPN 功能，打包或公证成功本身不能证明 VPN 可以启动。

Apple 参考资料包括[分发归档](https://developer.apple.com/documentation/xcode/distributing-your-app-for-beta-testing-and-releases)、[团队密钥认证](https://developer.apple.com/documentation/appstoreconnectapi/generating-tokens-for-api-requests)和 [App Store Connect API](https://developer.apple.com/documentation/appstoreconnectapi)。
