# ProxyCat 构建命令

在仓库根目录运行 `python3 build.py --help` 查看全部入口。命令组和子命令都有独立帮助，例如 `python3 build.py build --help` 和 `python3 build.py build macos --help`。

签名、归档、安装包、TestFlight、App Store Connect 和 GitHub Release 的完整流程见[发布指南](release.md)。

### 公共参数

| 参数 | 行为 |
| --- | --- |
| `--dry-run` | 只列出步骤和选项。不会执行命令、写文件、加载密钥或请求外部服务。实际环境和远端条件在执行时检查 |
| `--json` | 输出一个 JSON 对象，包含 `command`、`ok`、`exit_code`、`dry_run`，以及适用的 `result`、`messages` 或 `error` |
| `--verbose` | 显示执行目录和详细进度，使用 JSON 时保留过程消息 |
| `--quiet` | 隐藏一般进度，保留错误和请求的 JSON 结果。与 `--verbose` 互斥 |

公共参数可放在命令前后。`project --` 后面的参数只交给 XcodeGen。其他参数按用途提供，例如 `--team`、`-c`、`--output` 和 `--skip-tests`。

## 首次构建

准备 macOS、Xcode 26 或更高版本、Python 3.10 或更高版本、Git、XcodeGen、CMake 和 rustup。建议使用[子模块固定的 Rust 工具链](../meow-rs/rust-toolchain.toml)。首次构建需要联网获取子模块、Rust 目标与 crate 依赖以及应用资源。

```sh
python3 build.py core init
python3 build.py core tools
python3 build.py setup --assets
python3 build.py doctor
python3 build.py build sim
```

`core init` 初始化并核对 `meow-rs` 子模块的固定提交。`core tools` 调用 `rustup target add` 安装所选 `--target` 对应的 Apple 平台 Rust 标准库（默认 `all` 包含 `aarch64-apple-ios`、`aarch64-apple-ios-sim`、`x86_64-apple-ios`、`aarch64-apple-darwin` 和 `x86_64-apple-darwin`）。构建内核还需要 CMake（如 `brew install cmake`）。

`setup` 初始化 `meow-rs` 子模块、编译内核并重新生成 Xcode 工程。加上 `--assets` 会在编译前下载 Geo 数据库和控制面板。只改了 Swift 代码时，可以直接执行下面的应用构建命令。

## 构建应用

| 用途 | 命令 |
| --- | --- |
| iOS 模拟器 | `python3 build.py build sim` |
| iOS 真机 | `python3 build.py build device --team ABCDE12345` |
| macOS 界面预览 | `python3 build.py build macos --adhoc --run` |
| macOS 签名版 | `python3 build.py build macos --team ABCDE12345 --run` |
| macOS 安装预览版 | `python3 build.py build macos --adhoc --install` |
| macOS 仅验证编译 | `python3 build.py build macos --unsigned` |

- 三个平台都接受 `-c Release` 或 `--configuration Release`，默认读取 `CONFIGURATION`，未设置时使用 Debug。`--derived-data PATH` 指定 Xcode 产物目录。相对路径从运行命令的目录计算。
- iOS 支持 `--scheme` 和 `--destination`。未指定时读取 `SCHEME`、`SIM_DESTINATION` 或 `DEVICE_DESTINATION`。模拟器关闭签名。真机需要 `--team` 或 `XCODE_DEVELOPMENT_TEAM`。
- macOS 在没有签名团队时默认编译预览版。即使设置了团队，也可用 `--adhoc` 强制预览。预览版不启用 VPN。`--unsigned` 用于 CI，不能与 `--team`、`--adhoc`、`--install` 或 `--run` 一起使用。如果缺少 macOS 内核切片，会先自动编译。
- `--install` 使用 Release 配置。签名版和预览版分别安装到 `/Applications/ProxyCat.app` 和 `/Applications/ProxyCat Preview.app`。同时指定 `--run` 时打开已安装的副本。

## 设备、运行和日志

```sh
python3 build.py devices
python3 build.py run sim --device 'iPhone 17 Pro'
python3 build.py run device --device DEVICE_UDID --team ABCDE12345
python3 build.py run macos --adhoc
python3 build.py run macos --app '/Applications/ProxyCat Preview.app'
python3 build.py logs sim --target extension --last 10m
python3 build.py logs macos --follow
python3 build.py screenshots --device 'iPhone 17 Pro' --output build/screenshots
```

- `devices sim` 和 `devices device` 分别列出模拟器和配对真机。`--device` 接受名称或 UDID，省略时读取 `SIMULATOR_UDID` 或 `DEVICE_UDID`。模拟器优先选择已启动的设备。多个候选时，使用 UDID 明确选择。
- `run` 支持 `--configuration` 和 `--derived-data`。iOS 会安装并启动应用。macOS 可指定 `--install` 或直接用 `--app` 打开已有应用。
- `logs` 默认查询本机最近 5 分钟的日志。目标可选 `macos`、`sim`、`device`，进程可选 `--target app`、`extension`、`all`。真机使用临时日志归档。实时 `--follow` 适用于 macOS 和已启动的模拟器，需要普通文本输出。
- `screenshots` 运行节点选项和 Surge 模块两项英文界面测试，从 XCTest 结果中导出图片。可重复指定 `--only SUITE/TEST` 选择会保留截图附件的用例。每次生成独立的 `run-*` 目录，保留 `.xcresult` 和 `attachments/`。README 截图仍需按仓库规范单独制作。

## 内核、工程与版本

`setup`、`core tools`、`core build` 和 `doctor` 接受相同的 `--target`。默认的 `all` 包括 iOS 真机、iOS 模拟器和 macOS，也可以选择 `device`、`sim` 或 `macos`。`release` 只构建真机和 macOS 两种切片，供 [GitHub Release 自动打包](release.md#自动发布-github-release)使用。**指定切片会替换整个 XCFramework**。跨平台开发时，运行 `python3 build.py core build` 恢复全部切片。

| 用途 | 命令 |
| --- | --- |
| 为模拟器安装 Rust 目标标准库 | `python3 build.py core tools --target sim` |
| 为模拟器准备内核和工程 | `python3 build.py setup --target sim` |
| 仅编译 macOS 内核 | `python3 build.py core build --target macos` |
| 切换到 `meow-rs` 的 `origin/main` 并刷新 `Cargo.lock` | `python3 build.py core update` |
| 切换到指定分支、标签或提交并刷新 `Cargo.lock` | `python3 build.py core checkout REF` |
| 仅生成工程并指定签名团队 | `python3 build.py project --team ABCDE12345` |
| 显示应用版本、构建号、Git 版本、内核版本和团队 | `python3 build.py version` |

`setup` 也接受 `--team`。`core build` 在 `libmeow/` 中执行 `cargo build --locked --release`，打包后校验架构、最低系统版本（iOS 17.0 / macOS 14.0）、头文件、未定义符号（禁止引用私有 Apple API）并写入构建来源记录，全部通过后才替换 `Frameworks/MeowCore.xcframework`，失败时保留原有产物。`core update` 和 `core checkout` 不会自动重建内核，核对并暂存 `meow-rs` 与 `libmeow/Cargo.lock` 后再执行 `python3 build.py core build`。

工具路径按环境变量与系统搜索路径的顺序解析，可设置 `CARGO`、`XCODEGEN` 和 `XCODEBUILD`。`doctor` 会报告实际工具路径、已安装的 Rust 目标、`meow-rs` 子模块提交、可用切片和缺少的资源。

`project` 会将 `--` 后的参数原样传给 XcodeGen。应用版本取自 `VERSION`，构建号取自当前提交数。可用 `PROXYCAT_MARKETING_VERSION` 和 `PROXYCAT_BUILD_NUMBER` 覆盖。`python3 build.py --version` 显示构建工具自身的版本。

## 资源与清理

| 命令 | 范围 |
| --- | --- |
| `python3 build.py assets fetch` | 下载全部 Geo 数据（`geosite.dat`、`Country.mmdb`、`ASN.mmdb`）和控制面板，追加 `geo` 或 `ui` 可单独更新 |
| `python3 build.py assets clean ui` | 清空面板文件，保留目录占位文件。可改用 `geo` 或 `all` |
| `python3 build.py assets icon --output preview.png` | 通过 Pillow 导出独立 PNG，默认输出到 `build/AppIcon-1024.png` |
| `python3 build.py clean build` | 移除仓库的 `build/` 目录 |
| `python3 build.py clean project` | 移除 `ProxyCat.xcodeproj`，包括其中的本机用户设置 |
| `python3 build.py clean core` | 移除 `Frameworks/MeowCore.xcframework` |
| `python3 build.py clean` | 移除上面三项，保留下载的资源和 `libmeow/target/` Rust 编译缓存 |

`GEO_BASE` 和 `UI_TARBALL` 可以覆盖资源下载地址。只有显式指定 `clean --rust-cache` 时才会额外清除本地的 `libmeow/target/` 编译产物。**清理整个 `build/` 也会删除其中的归档、已导出的安装包和测试结果**，长期存档请另存到其他位置。

## 测试

Python 和 Rust 测试可以独立运行。运行 Xcode 测试前，先用 `setup` 准备对应平台的工程和内核。界面和快照测试还需要应用资源。

```sh
python3 build.py test python
python3 build.py test rust
python3 build.py test macos
python3 build.py test macos --ui
python3 build.py test sim --destination 'platform=iOS Simulator,name=iPhone 17 Pro'
python3 build.py test sim --ui --destination 'platform=iOS Simulator,name=iPhone 17 Pro'
python3 build.py test snapshots --device 'iPhone 17 Pro'
```

`test rust` 先校验 `meow-rs` 子模块指针，再在 `libmeow/` 中运行 `cargo test --locked`。`test sim` 和 `test macos` 默认运行 Library，指定 `--ui` 时运行 PcatUITests。两者都支持 `--derived-data PATH` 和 `--result-bundle PATH`。测试报告路径应指向尚不存在的 `.xcresult`。

用 `--only` 只运行某个测试套件或方法。可以重复指定，例如 `python3 build.py test macos --ui --only MainWindowUITests/testLaunchOpensMainWindow`。

模拟器测试按 `--destination`、`SIMULATOR_UDID`、`SIM_DESTINATION` 的顺序选择设备。`test snapshots` 接受 `--device` 指定名称或 UDID，也会读取 `SIMULATOR_UDID`。CI 使用 iOS 26.5 的 iPhone 17 Pro 对比五种语言的快照。

## 质量检查与依赖

| 命令 | 行为 |
| --- | --- |
| `python3 build.py ci` | 检查 Git 变更、版本与更新日志，运行 Rust、Python 和 macOS Library 测试 |
| `python3 build.py ci --swift sim --destination 'platform=iOS Simulator,name=iPhone 17 Pro'` | 把 Library 测试切到模拟器。也支持 `--derived-data` |
| `python3 build.py ci --skip-tests` | 只运行项目检查，可加 `--lint` 启用源码检查 |
| `python3 build.py lint` | 检查 Git 已跟踪的 Swift、Python 和 Rust 源文件，各语言分别用 swift-format、Ruff 和 rustfmt |
| `python3 build.py format python --check` | 报告格式差异。去掉 `--check` 会原地修改文件 |
| `python3 build.py deps check` | 显示 `meow-rs` 提交和 `libmeow` 锁定的直接 crate 版本。加 `--outdated` 联网检查兼容的 Cargo 更新（只读，不改写锁文件） |
| `python3 build.py deps update serde@latest` | 用 Cargo 更新指定的直接依赖，也可指定精确版本（如 `serde@1.0.228`）。检查 `libmeow/Cargo.lock` 中连带变化 |
| `python3 build.py deps update meow-rs` | 检查子模块工作区，切换到 `origin/main` 并刷新 `libmeow/Cargo.lock`；核对并暂存后再重新执行 `core build` |
| `python3 build.py size --top 5` | 统计内核、资源、应用、归档和安装包大小，并列出每个目录最大的五个文件。可传入具体路径 |

`lint` 和 `format` 都支持 `swift`、`python`、`rust` 或默认的 `all`，跳过子模块、`vendor`、`target`、符号链接和已知的生成文件。Swift 使用 Xcode 自带的 swift-format 或独立安装的工具，Python 需要 Ruff（例如 `brew install ruff`），Rust 需要 `rustfmt`（例如 `rustup component add rustfmt`）。这些工具只在对应命令中使用。

## 原命令对照

部分原有快捷写法仍可使用。下表省略共同前缀 `python3 build.py`。

| 原写法 | 推荐写法 |
| --- | --- |
| `all` | `setup` |
| `core build --target mac` | `core build --target macos` |
| `sim`、`build --team ID`、`macos` | `build sim`、`build device --team ID`、`build macos` |
| `assets`、`assets geo`、`assets ui` | `assets fetch`、`assets fetch geo`、`assets fetch ui` |
| `geo-assets`、`ui-assets` | `assets fetch geo`、`assets fetch ui` |
| `clean-assets`、`app-icon` | `assets clean`、`assets icon` |
| `clean` | `clean`，需要同时移除 `libmeow/target/` 编译缓存时使用 `clean --rust-cache` |
| `project`、`doctor`、`version` | 保持原写法 |
