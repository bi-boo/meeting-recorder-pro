# AGENTS.md

## 项目定位

`会议录音 Pro` 是一个 macOS 菜单栏录音应用，计划开源并通过独立 DMG 分发，不提交 Mac App Store。项目目标是把本地录音做稳定：不丢录音、文件可播放、权限边界清楚、发布包可验证。

## 先定交付标准

以后在本项目内做任何功能、新模块或大改动，先确认对应的稳定交付标准，再开始实现。不要用反复人工审查代替固定门禁。

默认执行顺序：

1. 确认本次改动属于功能、稳定性、UI、打包、文档还是测试。
2. 阅读相关标准文档。
3. 实现最小必要改动。
4. 跑对应测试。
5. 记录验证证据。
6. 只在标准未达成时继续修复。

## 必读文档索引

- 稳定交付门槛：[docs/stable-delivery-standard.md](docs/stable-delivery-standard.md)
- 功能清单：[docs/feature-list.md](docs/feature-list.md)
- 测试用例与流程：[docs/test-cases.md](docs/test-cases.md)
- 发布检查清单：[docs/release-checklist.md](docs/release-checklist.md)
- 自动更新说明：[docs/auto-update.md](docs/auto-update.md)
- 回归测试细则：[docs/qa-regression.md](docs/qa-regression.md)
- 独立分发说明：[docs/distribution.md](docs/distribution.md)
- 1.0.6 发布复盘与防复发背景：[docs/release-retrospective-1.0.6.md](docs/release-retrospective-1.0.6.md)
- 产品需求：[docs/prd.md](docs/prd.md)
- 技术架构：[docs/architecture.md](docs/architecture.md)

## 1.0.6 之后的防复发硬规则

- 对外版本、内部构建号、主分支、Git 标签和 GitHub Release 是五个独立状态。普通界面只显示 `CFBundleShortVersionString`；Sparkle 使用递增的 `CFBundleVersion`。正式发布后必须回读主分支、远程标签、Latest Release 和 `latest/download/appcast.xml`，不能用其中一个状态代替完整发布验证。
- 录音启动阶段允许 macOS 进行多轮设备路由和格式协商；必须把 `.starting` 与 `.recording` 分开处理。只有录音已稳定，且旧、新输入设备 ID 都已知并确实不同时，才按设备切换处理。
- 一场录音只产生一个文件。设备变化、采集断流、系统声音异常这类采集侧中断不关闭文件：重建采集链路后在同一个文件里继续，中间空档按真实时长补静音；暂停期间发生时保持暂停，用户继续时再重建。只有磁盘不足和写入失败（文件本身无法继续写入）才保存当前文件并另起一个文件。连续 3 次重建失败时保存已录内容并提示用户手动重新开始。
- 真实录音集成测试前先列出输入设备并做短时音量预检。设备存在但静音时不得进入完整测试；涉及输入设备切换时，有多个输入设备必须使用 `--input-pair` 显式指定，禁止按名称自动选择。输出设备切换不属于录音软件的核心回归范围；系统声音模式只需确认测试音被录入并且录音文件可听。环境没有变化时，不重复运行同一测试。
- 任何安装、替换 App、完整 QA 或发布动作开始前，都要在系统权限环境检查 `SimpleRecorder` 进程，并用 `lsof` 检查是否持有 `.m4a`、`.mp3`、`.caf`、`.wav` 或临时录音文件。只要应用正在录音，就停止安装和会启动应用的测试，等待录音正常结束；不得移动或替换运行中的 App。
- 公证前先用 Keychain profile 验证 Apple 凭据，再开始正式构建。Apple ID 和 App 专用密码只能通过系统隐藏输入或 `notarytool` 安全提示输入；不得放进聊天、命令行参数、项目文件或日志。凭据一旦暴露，发布后撤销并更新 Keychain profile。
- 测试需要播放声音时，用能听出在测什么的人声播报或轻音乐，不用正弦波之类的连续测试音；临时手动测试同样适用。完整 QA 和录音集成测试已内置系统语音合成的人声播报。
- 测试汇报必须给出 `passed / failed / skipped`、报告路径、失败或跳过原因，以及可直接打开的录音目录。数值判定不能代替人工试听入口。
- 无法满足测试环境而发布负责人明确要求继续发布时，必须记录发布例外，不得伪造通过报告。P0/P1、Developer ID 签名、Apple 公证、Stapler、Gatekeeper、DMG 完整性和远程资产一致性不可豁免。
- 正式资产上传后必须从 GitHub 回下载 DMG、`appcast.xml` 和 LAME 源码，复查 SHA-256、DMG 校验、公证、Gatekeeper、Sparkle 版本和下载 URL；本地上传成功日志不能代替远程回读。

## 稳定交付门槛

本项目达到以下条件，才算可以交付：

- P0/P1 问题为 0。
- 自动化 QA 核心场景全部通过，核心场景不能 skipped 后算通过。
- `xcodebuild test` 通过。
- `./build_dmg.sh` 通过，DMG 能被 `hdiutil verify` 校验。
- 正式公开分发时，`RELEASE=1 ./build_dmg.sh` 必须通过 notarization、stapler validation 和 Gatekeeper。
- 版本迭代正式发布时，`PUBLISH_GITHUB_RELEASE=1` 必须同步上传 DMG 和 `appcast.xml` 到 GitHub Releases。
- 人工冒烟测试没有阻断项；无法自动化的项目必须记录未执行原因。
- 文档中的功能承诺和实际代码一致。

停止继续排查的条件：

- 最近一轮完整 QA 通过。
- 最近一轮代码审查没有 P0/P1。
- 只剩人工环境项或低风险体验项，并且已记录。
- Git 有可回滚提交，工作区没有未提交的相关改动。

## 阻断级别

- P0：会丢录音、录音文件损坏、应用无法启动、DMG 无法安装、权限路径完全不可用、密钥或隐私数据泄露。
- P1：常用路径失败，包括 M4A/MP3 输出失败、系统音频或混合录音失败、录音中退出不能保存、定时录音不能触发。
- P2：体验或边界缺陷，包括提示文案不准、设置状态不同步、低频异常场景处理不清。
- P3：样式、命名、文档表达或非核心体验优化。

P0/P1 必须修复后才能交付；P2 可以进入下一轮但必须记录；P3 不阻断发布。

## 核心功能范围

当前必须保持可用的功能：

- 麦克风录音。
- 系统声音录音。
- 麦克风 + 系统声音混合录音。
- 暂停和继续。
- 连续多段录音，文件名不冲突。
- M4A 输出。
- MP3 输出。
- 定时自动录音。
- 全局快捷键。
- 录音中退出自动保存。
- 录音期间防休眠。
- 独立 DMG 分发。

## 测试命令

基础测试：

```bash
xcodebuild test -project SimpleRecorder.xcodeproj \
  -scheme SimpleRecorder \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath build/TestDerivedData
```

完整 QA：

```bash
scripts/run_full_qa.sh
```

本机验证包：

```bash
./build_dmg.sh
```

正式分发包：

```bash
RELEASE=1 ./build_dmg.sh
```

录音集成测试（需要人对着麦克风说话，只在下面三种时机运行）：

```bash
scripts/recording_integration_test.py --app '/Applications/会议录音 Pro.app' --profile smoke --modes both --yes --prompt-countdown 3 --start-attempts 3
```

测试分工：

- 日常改 app 代码：跑单元测试和完整 QA 即可，不跑录音集成测试。完整 QA 已用 QA 构建自动覆盖三种音源、暂停继续、连续录音、手动选择麦克风、MP3、中断后同一文件续录和定时录音，不需要人说话。
- 发布前：安装 `RELEASE=1` 产物后跑一次上面的 `smoke --modes both`。混合模式一次录音同时验证真人说话和系统声音，只需要说一次话。
- 改动涉及设备切换、快捷键或长时间采集，且完整 QA 覆盖不到时：按改动选择 `input-switch`、`restart` 或 `long-recording`，只跑受影响的模式。只有需要完整排查时才使用 `full`。

通过标准：

- `failed = 0`
- 发布证据必须同时录到真人说话和系统声音（`both` 模式，或 `microphone` 加 `system_audio`）。
- 运行 `input-switch` 时：输入设备切换后录音在同一个文件里继续，只生成一个文件，切换前后都录到声音。

录音集成测试不包含输出设备切换场景。最终汇报必须说明 `passed / failed / skipped`，失败或跳过原因以 `test-results/recording-integration/<timestamp>/report.json` 和应用日志为依据。

## 编码规则

- 录音、停止、转码、退出、权限和打包属于高风险路径，改动后必须跑完整 QA。
- 不新增不必要的依赖。
- 系统声音用 Core Audio 进程 tap 采集，最低系统版本 macOS 14.2，只需要「系统音频录制」权限。授权按应用自身归属：测试脚本必须用 `open` 启动应用，不得把应用当作脚本子进程直接运行，也不得给 `open` 加 `--stdout`/`--stderr`，否则系统不弹授权框也不认已有授权。授权状态通过 TCC 框架的非公开接口查询，改动相关代码前先读 [docs/capture-layer-proposal.md](docs/capture-layer-proposal.md)。
- 不把构建产物、DMG、QA 目录、日志、`.env`、证书或同步冲突文件提交进 Git。
- 不把 Sparkle 更新私钥提交进 Git；私钥默认保存在已忽略的 `config/sparkle_ed25519_private.pem`。
- `SimpleRecorder/ThirdParty/lame/` 是 MP3 输出能力的一部分，改动时同步检查许可证和分发文档。
- 文档更新必须和代码能力一致；不能在 README、PRD、架构或分发说明里保留旧承诺。

## 自动更新与发布规则

- 自动更新使用 Sparkle 2，更新源固定为 GitHub Releases 的 `appcast.xml`，不维护额外服务器。
- `CFBundleVersion` 是 Sparkle 判断新旧版本的依据，每次发布必须递增。
- 菜单栏更新项默认显示“当前版本 x.y.z”；后台发现更新后同一菜单项显示“下载并安装 x.y.z...”。
- 录音中禁止检查和安装更新，菜单项必须禁用，避免更新流程影响录音。
- 后台每日检查只更新菜单状态，不主动弹出更新窗口。
- 用户点击可用更新后，不展示更新窗口和版本说明，直接进入 Sparkle 的下载、验签、重启安装流程；系统权限授权提示除外。
- 每次正式版本迭代必须执行 `RELEASE=1 PUBLISH_GITHUB_RELEASE=1 ./build_dmg.sh`，确保 GitHub Release 同时包含 DMG 和 `appcast.xml`。

## Git 规则

- 每组可验证改动完成后创建本地提交。
- 提交前检查 `git status --short` 和 `git diff --cached`。
- 只提交本轮相关文件。
- 默认不 push，除非用户明确要求。

## 同步工具注意事项

Synology Drive 可能生成 `_Conflict.swift` 文件。构建或提交前必须确认：

```bash
find SimpleRecorder -name '*Conflict.swift' -print
```

如有冲突文件，先判断哪份是最新内容，再恢复到原始受跟踪路径。不要把 `_Conflict.swift` 提交进 Git。
