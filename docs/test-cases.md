# 会议录音 Pro 测试用例与流程

本文件是测试入口索引。详细人工步骤见 [qa-regression.md](qa-regression.md)，发布要求见 [release-checklist.md](release-checklist.md)。

## 测试分层

| 层级 | 用途 | 什么时候跑 |
|---|---|---|
| 单元测试 | 验证纯逻辑和可隔离边界 | 每次提交前 |
| 自动化 QA | 验证打包产物和核心用户路径 | 每次实质改动后 |
| 人工冒烟 | 验证菜单栏、系统权限、快捷键、Finder、登录项等强交互项 | 发布前或相关功能改动后 |
| 长录音测试 | 验证长时间稳定性和磁盘/转码边界 | beta 前、正式发布前、录音链路改动后 |
| 正式发布校验 | 验证签名、公证、Gatekeeper 和 DMG 内容 | 公开发布前 |

## 标准执行流程

1. 确认没有正在录音的应用进程和旧挂载。若发现 `SimpleRecorder`，先在应用内停止并确认文件已保存，再从菜单正常退出；不要强制终止进程：

   ```bash
   pgrep -fl SimpleRecorder || true
   for pid in $(pgrep -x SimpleRecorder 2>/dev/null); do
     lsof -p "$pid" | rg '\.(m4a|mp3|caf|wav)(\.|$)' || true
   done
   mount | rg '会议录音 Pro|MeetingRecorderPro' || true
   ```

   只要上一步仍列出应用进程或录音文件句柄，就停止安装、替换应用以及会启动应用的测试，等待录音正常结束。

2. 跑单元测试：

   ```bash
   xcodebuild test -project SimpleRecorder.xcodeproj \
     -scheme SimpleRecorder \
     -destination 'platform=macOS,arch=arm64' \
     -derivedDataPath build/TestDerivedData
   ```

3. 跑完整 QA：

   ```bash
   scripts/run_full_qa.sh
   ```

4. 检查 QA 报告：

   ```bash
   latest="$(find qa-runs -maxdepth 1 -type d | sort | tail -n 1)"
   cat "$latest/report.md"
   ```

5. 根据改动范围选择录音集成测试 profile，不默认执行整套设备场景。

   真实录音测试使用当前 Release App。系统声音相关模式会播放测试音，并检查录音文件
   是否包含可听的系统声音；不测试输出设备切换。多个输入设备同时在线时，涉及输入
   设备切换必须明确指定设备，禁止按名称自动选择。

   | 改动类型 | 推荐 profile | 说明 |
   |---|---|---|
   | 普通录音、打包后短冒烟 | `smoke` | 每个指定模式录 1 段短音频 |
   | 连续录音、停止后再次录音、文件名 | `restart` | 每个指定模式连续录 2 段 |
   | 输入设备、蓝牙设备切换 | `input-switch` | 只验证切换后录音在同一个文件里继续，切换前后都有声音 |
   | 30 秒后停止、长时间采集 | `long-recording` | 每个指定模式只录 1 段，默认 40 秒 |
   | 需要完整排查时 | `full` | `restart` 加输入设备切换，非默认流程 |

   `scripts/run_full_qa.sh` 是核心功能门槛，负责短时验证设置、三种音源、暂停继续、
   连续录音、MP3 和定时录音；它与真实设备集成 profile 分开。真实设备集成测试不应
   再无条件追加全部 profile。

   典型命令：

   ```bash
   # 发布前冒烟：混合模式一次录音同时覆盖真人说话和系统声音，只需说一次话
   scripts/recording_integration_test.py \
     --app '/Applications/会议录音 Pro.app' \
     --profile smoke --modes both \
     --yes --prompt-countdown 3 --start-attempts 3

   # 连续录音或文件名问题：只跑受影响模式
   scripts/recording_integration_test.py \
     --app '/Applications/会议录音 Pro.app' \
     --profile restart --modes microphone \
     --yes --prompt-countdown 2 --start-attempts 3

   # 蓝牙输入设备问题：必须显式指定源和目标输入设备
   scripts/recording_integration_test.py \
     --app '/Applications/会议录音 Pro.app' \
     --profile input-switch --modes microphone \
     --input-pair '源麦克风名称' '目标麦克风名称' \
     --yes --prompt-countdown 2 --start-attempts 3

   # 30 秒稳定性问题：只对目标输入设备录 40 秒
   scripts/recording_integration_test.py \
     --app '/Applications/会议录音 Pro.app' \
     --profile long-recording --modes microphone \
     --input-device '目标麦克风名称' --long-seconds 40 \
     --yes --prompt-countdown 2 --start-attempts 3
   ```

6. 提交前检查：

   ```bash
   git diff --check
   git status --short
   find SimpleRecorder -name '*Conflict.swift' -print
   ```

## 自动化用例

| 编号 | 用例 | 自动化入口 | 通过标准 |
|---|---|---|---|
| A1 | 设置回读 | `scripts/run_full_qa.sh` | 设置可写入、可读取、可恢复 |
| A2 | 麦克风录音 | `4.1 microphone-basic` | 生成有效 M4A |
| A3 | 暂停继续 | `4.2 microphone-pause-resume` | 暂停/继续后生成有效文件 |
| A4 | 连续录音 | `4.5 microphone-second-pass` | 第二段录音有效，文件名不冲突 |
| A5 | MP3 输出 | `5.2 output-format-mp3` | 生成有效 MP3 |
| A6 | 系统声音 | `4.3 system-audio` | 生成有效 M4A，核心场景不能 skipped |
| A7 | 混合音源 | `4.4 mixed-audio` | 生成有效 M4A，核心场景不能 skipped |
| A8 | 定时自动录音 | `6.2 timer-auto-start` | 到点触发并保存有效文件 |
| A10 | 中断后同一文件续录 | `7.5 interruption-same-file-microphone`、`7.5b interruption-same-file-system-audio`、`7.5d interruption-same-file-mixed` | 代码触发中断后只生成一个文件，时长覆盖中断前、空档和恢复后 |
| A11 | 暂停期间中断 | `7.5c interruption-while-paused` | 暂停期间保持暂停，继续后在同一个文件里恢复 |
| A9 | 包体验证 | `scripts/qa_artifact_check.sh` | DMG、签名、音频元数据、日志检查通过 |

## 稳定性故障回归

- 多段 MP3 并行转码：第二段先结束时，退出仍须等待第一段；等待者只回调一次。
- 中断保存期间退出：在发布空闲状态前登记 MP3 收尾，退出不能越过转换任务。
- 中断后同一文件续录：空档静音帧数取「中断到恢复的时间」与「墙上时钟位置」中较长者，断流在被发现前已停的时间也要补上；重连期间停止、暂停或退出都要取消重连并正常保存。
- 独立麦克风断流：混音器持续产出静音帧时，稳定采集后输入连续 8 秒无新增帧仍触发保存；正常静音输入不误报。
- 暂停恢复：重新建立采集观察窗口，不把暂停时长算作断流。
- 文件写入故障：MP3 写入、同步或关闭失败后保留 M4A；日志故障不终止应用。
- 静音告警：连续 60 秒峰值低于 -80 dBFS 提示一次，声音恢复后重新计时；安静房间底噪不触发；暂停后继续不累计暂停前的静音时长。
- 启动期音频补写：含麦克风的模式下，「录音已启动」日志的「补写启动期音频」大于 0，录音文件时长不短于「补写时长 + 启动后录制时长」；混合模式文件中系统声音不出现重复片段。

这些用例分别覆盖输出收尾管理器、采集进度监测和文件写入错误处理。单元测试通过后仍需完整 QA，以及 M6 和 L1/L2 验证真实录音、退出和长时文件。

## 可听三模式验证

当需要人工听感确认三种音源都录进去时，运行：

```bash
scripts/run_audible_audio_modes_qa.sh
```

脚本会生成两段源音频：

- 系统播放源：口播“系统声音测试。system source. 一二三四五。”
- 麦克风播放源：口播“麦克风测试。microphone source. 六七八九十。”

脚本会输出三段录音结果：

- 直录系统声音。
- 直录麦克风。
- 系统 + 麦克风。

结果位于 `qa-runs/audible-mode-check-YYYYMMDD-HHMMSS/`，其中 `audible-report.md` 是测试报告，`results/*-raw.m4a` 是 App 原始录音复制件，`results/*-listen.m4a` 是便于试听的增益版。

## 人工冒烟用例

| 编号 | 用例 | 操作 | 通过标准 |
|---|---|---|---|
| M1 | 菜单栏入口 | 从 DMG 或 Release app 启动 | 菜单栏出现图标，无 Dock 图标 |
| M2 | 设置页切换 | 打开设置，切换四个 Tab | 内容不跳动，顶部间距一致 |
| M3 | 快捷键默认值 | 使用默认开始/停止和暂停/继续快捷键 | 状态变化正确，文件保存 |
| M4 | 快捷键改绑 | 修改两个快捷键 | 新快捷键生效，旧快捷键释放 |
| M5 | 快捷键冲突 | 两个动作设置成同一组合 | 弹出冲突提示，不覆盖原设置 |
| M6 | 录音中退出 | 录音中选择退出并确认 | 退出前保存文件；MP3 模式等待转码 |
| M7 | Finder 定位 | 开启录音后打开文件夹 | 结束录音后定位输出文件 |
| M8 | 保存目录 | 改到测试目录并重启 | 新录音落在测试目录 |
| M9 | 开机自动启动 | 切换开关并查看系统登录项 | UI 与系统状态一致，测试后恢复 |
| M10 | 权限引导 | 重置麦克风或系统音频录制权限后操作 | 给出系统设置引导，不生成空文件 |
| M11 | 更新菜单 | 非录音状态打开菜单，再开始录音后打开菜单 | 非录音状态显示“当前版本 x.y.z”或“下载并安装 x.y.z...”；录音中更新项禁用 |
| M12 | 中断后同一文件续录 | 录音中切换或拔掉输入设备 | 文件不关闭，几秒内恢复，右上角提示「录音已自动恢复」并可停止；停止后只有一个文件 |
| M13 | 启动失败提示 | 系统音频录制权限被拒绝后开始系统声音录音 | 右上角提示「录音未能开始」及原因 |
| M14 | 定时迟到补录 | 设一个自动录音计划，到点后让电脑睡眠 3 分钟再唤醒 | 唤醒后立即开始录音，提示标注迟到分钟数 |
| M15 | 手动选择麦克风 | 设置里选一个不是系统默认的麦克风后录音 | 录音正常开始并录到该麦克风的声音；结束后系统设置里的默认输入设备没有变化 |

## 长录音用例

| 编号 | 用例 | 操作 | 通过标准 |
|---|---|---|---|
| L1 | 30 分钟 M4A | 涉及录音写入、停止或磁盘边界时录制 30 分钟 | 文件可播放，日志无写入失败 |
| L2 | 30 分钟 MP3 | 涉及 MP3 转码或源文件清理时录制 30 分钟 | 转码完成，MP3 可播放，源 M4A 按预期移除 |
| L3 | 长录音暂停 | 录制中暂停 2 次再继续 | 文件可播放，状态不乱 |
| L4 | 磁盘空间提示 | 设置较长最大时长并使用低空间测试盘 | 提示最小空间要求与实际门槛一致 |

长录音不要求每次代码提交都跑。30 秒稳定性问题优先使用 `long-recording` 的 40 秒
专项；只有改动涉及录音写入、转码、停止、退出或磁盘检查时，才升级为 L1/L2 等更长
测试。

## 失败处理

测试失败时按以下顺序处理：

1. 记录失败编号、命令、日志路径和复现条件。
2. 判断级别：P0/P1/P2/P3。
3. P0/P1 直接修复，不进入交付。
4. P2/P3 写入 QA 报告或 changelog，明确是否阻断。
5. 修复后重跑失败用例和相关完整 QA。

## QA 证据要求

每轮交付至少保留：

- Git commit。
- QA 报告路径。
- DMG 路径和 SHA256。
- macOS 版本。
- 失败项和未执行项说明。
- 如果是正式发布，保留 notarization、stapler、Gatekeeper 结果。
- 如果是正式发布，保留 GitHub Release 中 DMG 与 `appcast.xml` 的下载链接和 appcast 内容摘要。
