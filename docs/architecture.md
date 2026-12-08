# 会议录音 Pro - 技术架构文档

## 系统架构概述

本项目是一款基于 macOS 的原生应用，采用 Swift 和 SwiftUI 开发。核心设计理念是"轻量化与高可靠性"。应用采用纯本地音频采集与流式存储架构，不依赖任何云服务，确保用户隐私与极致的性能。

**技术栈**：
- **UI 框架**：SwiftUI (主视图) + AppKit (菜单栏与生命周期管理)
- **音频处理**：AVFoundation (`AVAudioEngine` 采集, `AVAssetWriter` 写入)
- **系统音频**：Core Audio 进程 tap（macOS 14.2+）
- **MP3 编码**：MP3Encoder 优先使用内嵌 LAME 分块转码；系统原生 MP3 仅作为兜底
- **热键管理**：Carbon (全局快捷键注册)
- **存储**：UserDefaults (配置与状态持久化) + Keychain (自动录音任务授权摘要)
- **日志系统**：自研 LogManager (5级日志、文件存储、7天轮转)
- **自动更新**：Sparkle 2 (GitHub Releases appcast + Ed25519 更新签名)

## 模块说明

# H1 应用生命周期

## H2 SimpleRecorderApp + AppDelegate
- **入口点**：使用 `@main` 标记的 SwiftUI App 结构体
- **菜单栏管理**：通过 `NSStatusItem` 创建常驻菜单栏图标
- **状态同步**：监听录音状态变化，实时更新菜单栏图标（灰色/红色）和计时显示
- **防抖机制**：800ms 的操作间隔限制，防止高频启停导致的竞态条件

---

# H1 音频引擎模块

## H2 AudioRecorderManager
核心录音管理器，采用单例模式 (`shared`)，负责音频采集、存储和状态管理。

### H3 Fragmented MP4 单文件方案
- **流式写入**：使用 `AVAudioEngine` 的 `installTap` 捕获音频 Buffer
- **分片存储**：配置 `AVAssetWriter` 的 `movieFragmentInterval`，周期性（10s）写入 `moof` 片段
- **零合并恢复**：崩溃后文件本身就是合法的 MP4 流，直接读取即可

### H3 多音频源架构
- **麦克风采集**：选择“系统默认”且默认输入可采集时，通过 `AVAudioEngine.inputNode` 采集；手动选择的麦克风、系统默认不可采集时的替代麦克风，以及蓝牙或 AirPlay 输出场景，改用独立的 `AVCaptureSession` 直接采集指定设备，再经 `AVAudioSourceNode` 接入混音器
- **不修改系统默认输入**：录音从不改写用户的系统默认输入设备。macOS 27 上设置默认输入会返回成功但不生效，旧做法会让手动选择的麦克风启动失败
- **独立采集诊断**：渲染线程取不到足够麦克风帧时补静音，补静音帧数写入每 30 秒的进度日志和结束录音日志，用于判断采集时钟抖动
- **系统音频采集**：`SystemAudioTapCapture` 用 Core Audio 进程 tap 采集。创建全局单声道 tap（排除本进程，QA 构建不排除）和只挂 tap 的私有聚合设备，IOProc 调度到 `systemAudioSampleQueue` 串行队列，在队列上转成 48 kHz 单声道后进入弹性缓冲队列。聚合设备不挂输出设备、不开 `tapautostart`：采集不依赖具体输出设备，切换耳机、改采样率、进出蓝牙通话模式都不需要重建；没有声音播放时回调照常到达，断流监测按帧数判断仍然有效。显示器睡眠和锁屏时继续出帧，所以录系统声音时不再阻止显示器睡眠
- **系统音频录制授权**：只需要「系统音频录制」权限，不需要屏幕录制权限。首次启动采集时系统弹出授权框，用户做出选择前启动调用不返回，所以启动放在后台线程并限时 60 秒。被拒绝时所有调用都成功、数据全零，与「没有声音在播放」无法从内容区分，因此 `SystemAudioPermission` 使用 TCC 框架的两个非公开接口（不可用时返回未知，不阻止录音）：开始录音前调用 `TCCAccessRequest` 取得实时结果，未决定时由它弹出授权框，结果为拒绝时本次录音启动失败并提示原因；`TCCAccessPreflight` 不弹框但结果在进程内有缓存，只用来决定要不要显示引导窗口。`SystemAudioPermissionGuide` 负责切换录制来源和应用启动时的引导
- **混音处理**：通过 `AVAudioMixerNode` 将麦克风和系统音频混合
- **无监听设计**：独立 `recordingMixer` 节点不连接输出，杜绝回声

### H3 暂停/继续机制
- **累计时长追踪**：使用 `accumulatedDuration` 累积已录制时长
- **分段计时**：每次暂停时保存当前段时长，继续时从累计值开始
- **引擎状态管理**：暂停时停止引擎，继续时重新启动

### H3 录音引擎预备机制
- **干净状态保证**：每次录音前调用 `prepareAudioEngineForNewRecording()` 完全重置引擎
- **资源清理**：停止引擎、移除 tap、detach 节点、清空缓冲队列
- **格式匹配**：使用 `inputNode.inputFormat(forBus: 0)` 获取硬件实际格式，确保链路采样率统一

### H3 录音启动稳定门禁
- **真实状态判断**：含麦克风的模式确认引擎仍在运行、输入格式与建图时一致，并已收到有效音频帧后才进入录音状态
- **限定恢复窗口**：允许蓝牙、USB 和连续互通设备在 3 秒内完成多轮格式协商；链路未稳定时自动等待或重建
- **通知仅作诊断**：`AVAudioEngineConfigurationChange` 的次数不再作为失败条件，避免把正常的多轮初始化误判为设备异常
- **超时保护**：超过恢复窗口仍没有稳定音频链路时中止启动，不生成空录音文件
- **启动期音频补写**：门禁期间混音器输出暂存在内存，门禁通过时先按原顺序补写到文件开头，再接收实时音频；录音时长和文件名里的开始时间从补写内容的第一帧算起。启动期重建采集链路时清空暂存，被判定不稳定的链路产出的音频不进入文件。启动日志的「补写启动期音频」字段记录本次补写时长
- **系统声音读指针**：门禁通过时不重置系统声音缓冲队列的读指针，混合模式下系统声音与麦克风保持启动期已建立的对齐

### H3 防休眠机制
- 集成 `IOKit` 电源管理 API
- 录音期间通过 `IOPMAssertionCreateWithDescription` 申请 `kIOPMAssertionTypeNoIdleSleep` 断言
- 确保 CPU 持续运行而允许屏幕关闭；录系统声音时同样允许屏幕熄灭和锁屏

### H3 录音中断检测机制
- **设备监听**：通过 Core Audio `AudioObjectAddPropertyListenerBlock` 监听 `kAudioHardwarePropertyDefaultInputDevice` 和 `kAudioHardwarePropertyDevices`
- **引擎监听**：监听 `.AVAudioEngineConfigurationChange` 通知检测音频配置变更
- **系统音频监听**：进程 tap 没有错误回调，采集异常由系统声音断流监测（8 秒没有新帧）发现
- 定时检查：首次录音和暂停恢复共用计时器，每 30 秒检查磁盘空间，并检查 AssetWriter 状态；使用单调时钟分别监测渲染帧、独立麦克风输入帧和系统声音回调帧，避免静音填充掩盖任一路输入断流。系统声音源节点在没有数据时会填静音，所以 SCStream 回调必须单独计数。
- **静音告警**：断流监测只看帧数，静音帧照常增长，所以另有 `RecordingSilenceMonitor` 按电平判断。计时器每秒读取被监测音频的采样峰值，连续 60 秒低于 -80 dBFS 时右上角提示「没有录到声音」并写日志，录音不中断；每段连续静音只提示一次，声音恢复后重新计时，暂停后继续时重置。混合模式只监测麦克风（独立采集取入队数据，输入节点路径在节点上装只读电平的 tap），仅麦克风和仅系统声音模式监测混音器输出。
- 中断枚举：`RecordingInterruptionReason` 定义 8 种场景（设备移除/设备变更/引擎配置/采集断流/系统声音断流/系统音频错误/磁盘不足/写入失败）。
- **统一处理**：`handleRecordingInterruption()` 按原因分两类。采集侧中断（设备移除/设备变更/引擎配置/采集断流/系统声音断流）不关闭 `AVAssetWriter`：先关闭重连门禁和写入门禁，拆除采集链路（含 SCStream），按 `RecordingAutomaticRestartPolicy`（2 秒、5 秒、10 秒三次）重建，新链路的引擎在运行、输入格式稳定且各路输入都有新增帧才算恢复；恢复时由 `RecordingCaptureReconnectionPolicy` 算出空档帧数，在门禁锁内把静音排进写入队列、拨好帧计数后再放行新音频，所以文件时间轴与会议进程一致，右上角提示「录音已自动恢复」并可直接停止。重连期间 `recordingState` 保持 `.recording`，断流和静音监测暂停，计时照常。三次都失败则保存已录内容并显示需要用户点击「再次录音」的中断提示。磁盘不足和写入失败时文件本身无法继续，仍然保存当前文件后自动开始新一段。用户主动停止、暂停、退出和到达时长上限会取消进行中的重连。
- **暂停期间的中断**：不替用户恢复录音，只拆除失效的采集链路并记下原因；用户继续时恢复计时并立即重建采集，暂停时长不补静音。
- **补静音的起点**：取 `enqueuedEndFrame`（已排进写入队列的最后位置），不取 `framesCounter`，因为中断瞬间可能有一帧已取走时间戳却被写入门禁拒绝。
- **启动失败提示**：三条启动路径（麦克风、系统声音/混合、启动稳定门禁）失败时都用右上角非阻塞通知说明原因，不再用模态框。

---

# H1 快捷键模块

## H2 HotKeyManager
全局快捷键管理器，采用单例模式 (`shared`)。

- **注册机制**：使用 Carbon 的 `RegisterEventHotKey` API
- **配置存储**：快捷键配置序列化后存入 `UserDefaults`
- **默认值**：开始/结束为 `Control + Option + Command + 5`，暂停/继续为 `Control + Option + Command + 4`
- **通知广播**：快捷键变更时通过 `NotificationCenter` 广播，实现菜单栏 UI 实时刷新

---

# H1 配置模块

## H2 AppSettings
应用配置管理器，采用单例模式 (`shared`)，使用 `@Published` 属性包装器实现响应式更新。

- **存储路径**：支持安全书签（Security-Scoped Bookmark）持久化路径权限
- **录音上限**：小时 + 分钟组合设置（5 分钟到 9 小时 55 分钟）
- **音频源**：三种模式（microphone / systemAudio / both）
- **输入设备**：通过 `AVCaptureDevice.DiscoverySession` 枚举可用麦克风；手动选择的设备在录音中固定不变，不随系统默认输入切换，设备拔出时按采集侧中断处理（同一文件内重连，设备一直不可用则保存并提示）
- **输出格式**：默认 M4A；支持录音结束后异步转为 MP3
- **录音后动作**：自动打开 Finder 定位文件开关
- **图标样式**：支持 `microphone` / `circle_dot` / `waveform` 三种样式切换
- **显示控制**：控制录音期间是否显示计时，以及闲置时是否变暗
- **定时配置**：全局控制提醒模式（提前提醒/自动录音）、提醒提前量（1-10 分钟）及自动录音迟到补录期（1-30 分钟，默认 10）
- **开机自启动**：使用 `SMAppService` (macOS 13.0+) 注册登录项

---

# H1 日志模块

## H2 LogManager
日志管理器，采用单例模式 (`shared`)。

- **5 级日志**：debug / info / warning / error / critical
- **文件路径**：`~/Library/Application Support/com.meetingrecorderpro.app/Logs/MeetingRecorderPro_YYYY-MM-DD.log`
- **7 天轮转**：启动时和日志文件跨天切换时清理过期日志
- **崩溃安全**：使用 `FileHandle.synchronize()` 确保写入

---

# H1 音频格式转换

## H2 MP3Encoder
MP3 输出统一入口，录音阶段仍先写入 M4A，停止后按用户设置异步转为 MP3。

- **转换流程**：读取 M4A → 分块解码 PCM → LAME 分块编码 → 追加写入 MP3
- **内存控制**：每次处理 8192 帧，避免长录音一次性解码到内存
- **兜底处理**：LAME 不可用时尝试 `NativeMP3Encoder`；编码器均不可用时回落 M4A
- 异步处理：转换在 `userInitiated` 队列执行，不阻塞主线程；退出统一等待全部输出收尾，紧急保存必须先登记转码任务，再发布空闲状态。
- 文件写入、同步和关闭均检查错误；转码失败保留源 M4A，日志文件出错通过系统日志报告，不递归调用文件日志。

---

# H1 打包工程化

## H2 build_dmg.sh
自动化打包与分发脚本，执行清理、编译、签名及镜像打包的全流程。

### H3 签名规约
- **环境安全**：只从项目根目录 `.env` 加载明确的发布变量白名单；严格发布还要求干净工作区和可校验的产物来源清单
- **多级签名**：依次处理 `.app` 二进制和生成的 `.dmg` 文件
- **隔离清理**：强制执行 `xattr -cr` 移除 `com.apple.quarantine` 属性，确保下载后双击即可运行
- **运行时选项**：指定 `--options runtime` 启用 Hardened Runtime，满足系统安全性要求

---

# H1 自动更新模块

## H2 UpdateManager

自动更新管理器，封装 Sparkle 2，并把更新状态同步到菜单栏。

- **更新源**：`SUFeedURL` 指向 GitHub Releases 的 `appcast.xml`，不依赖自建服务器。
- **检查频率**：`SUScheduledCheckInterval=86400`，每天检查一次。
- **菜单状态**：单个更新项默认“当前版本 x.y.z”，发现更新后显示“下载并安装 x.y.z...”，安装流程中显示下载、准备安装和安装重启状态。
- **录音保护**：通过 Sparkle delegate 在录音中阻止所有更新检查，菜单项同步禁用。
- **安装边界**：后台检查只更新菜单状态；用户点击可用更新后，Sparkle 才下载、验签、替换应用并重启安装；安装前记录目标版本，重启后比对当前版本并回到当前版本文案。
- **发布签名**：`SUPublicEDKey` 保存在 `Info.plist`，私钥只保存在本机忽略文件，用于生成 appcast 中的 `sparkle:edSignature`。

---

# H1 定 shortcut 计划 (Timer Tasks)

## H2 TimerTask
定时任务数据模型，实现 `Codable` 协议。

- **字段**：id、enabled、daysOfWeek、hour、minute、repeatType、actionType、reminderMinutes、nextTriggerTime、lastTriggerTime
- **循环类型**：none（单次/不循环） / daily（每天） / weekly（每周）
- **时间计算**：自动计算 `nextTriggerTime`，支持星期多选。

## H2 TimerTaskManager
定时任务调度管理器，采用单例模式 (`shared`)。

- **CRUD 操作**：支持任务的增删改查及冲突检测（同一时间点仅允许一个计划）。
- **持久化**：使用 `UserDefaults` 存储 JSON 编码的任务列表。
- **自动录音授权**：应用内新增、编辑或启停自动录音计划时，对用户设定字段（启用、星期、时间、循环、动作、提醒提前量）生成 SHA-256 摘要并保存到本机 Keychain。调度器维护的 `nextTriggerTime`、`lastTriggerTime`、`updatedAt` 不进入摘要，触发、唤醒和时间变化不再重写 Keychain。调度器在触发与真正启动录音前都会比对摘要；仅修改 `UserDefaults` 不能获得自动录音授权，启动时还会核对保存的下次触发时间与设定的时间、星期一致，不一致就重算。
- **授权校验结果**：摘要不匹配或没有记录时，任务暂停、旧记录撤销、右上角提示并在列表中标注「需重新确认」，用户在应用内重新启用即可恢复；Keychain 暂时读不到（非 `errSecItemNotFound` 的错误）不视为篡改，任务保留，触发时重新校验，仍读不到则按启动失败在补录期内重试。
- **迟到补录与重试**：自动录音的触发窗口是计划时间之前到计划时间后补录期结束；应用启动或唤醒时仍在窗口内就立即开始并提示迟到分钟数。启动失败（权限、设备、上一段仍在保存）每 15 秒重试，补录期结束仍失败才推进到下一次并提示。提醒任务保持 1 分钟窗口。
- **升级迁移**：旧版已启用的自动录音计划因没有 Keychain 摘要，首次升级启动时保留计划但自动切为关闭；用户需在应用内重新启用或保存后，才会恢复无人值守录音。纯提醒计划不受影响。
- **精准触发调度**：使用 `DispatchSourceTimer` 实现精准时间触发，在用户设置的时间点（误差 ≤100ms）准确触发录音或提醒，任务增删改时自动重新调度。
- **睡眠控制 (增强)**：
    - 集成 `IOKit` 电源管理 API。
    - **原理**：监听设置变更及任务列表状态。新安装默认关闭定时计划防休眠；用户开启后，若存在**已启用**的任务，则持续持有 `kIOPMAssertionTypeNoIdleSleep` 电源断言，防止计划因系统休眠而漏触发。关闭时只在系统唤醒后补检查到期任务。
- **防重复触发**：使用 `triggeredTaskIDs` 集合记录已触发任务。
- **通知系统**：监听 `NSSystemClockDidChange`、`NSWorkspace.didWakeNotification` 以及 `scheduleSettingsChanged` 通知。

## H2 ReminderWindowController
提醒弹窗控制器，管理右上角浮窗。

- **逻辑表现**：根据 `actionType` 表现为“提前提醒”或“自动录音”反馈。预览标签集成在计划列表的 `TimerTaskRow` 中。

---

# H1 视图层

## H2 MainWindowView / AboutView
设置窗口的主视图。

- **关于我们**：采用极简纯文字排版，移除品牌 Logo 展示。
- **快捷键设置**：支持录音、暂停两个关键动作的响应式设置。

## H2 TimerTaskListView / TimerTaskEditView
定时计划设置视图。

- **列表排序**：通过 `sortedTasks` 计算属性，实现基于 0-24 小时绝对时间的自动排序显示。
- **编辑逻辑**：新增计划时，`repeatType` 默认为 `.none`，`actionType` 默认为 `.autoStart`。
- **系统控制**：集成“开机自启动”和“睡眠控制”开关组。

## 关键决策

- **电源断言双保险**：在针对“录音中”设置断言的基础上，新增针对“活跃定时计划”的独立断言，确保 Mac 在作为后台任务中心时的稳定性。
- **UI 扁平化**：移除 About 页 Logo 及精简 TimerTask 列表的标签层级（提醒方式与循环描述合并显示），遵循更加纯粹的功能主义原则。
- **时间冲突拦截**：在数据源头（TimerTaskEditView）拦截同时间点的重复设置，维持调度器的确定性。

## 当前状态
- [x] 2026-01-25: **定时计划架构增强**：实现在线/离线任务的系统休眠保护逻辑；优化任务排序与冲突检测算法。
- [x] 2026-01-24: **打包规约与安全对齐**：完善自动化签名脚本与 TCC 权限预触发机制。
- [x] 2026-01-20: 新增 `LameEncoder`；新增暂停/继续机制；新增录音引擎预备机制。
- [x] 2026-01-14: 架构重构，移除流处理流水线。
- [x] 2026-01-13: 实现多音频源架构。
- [x] 2026-01-12: 初始化架构文档。
