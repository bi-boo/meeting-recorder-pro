# 采集层换底方案（评审后修订稿）

状态：已经过一轮交叉评审（Antigravity 只读评审，主控复核），原型第一轮已完成（2026-12-08，结果见「原型结果」），未实现。本文区分「已核实」「推断」「未验证」三种确定程度。

## 结论

1. 原设想的「整体换底」拆成两个阶段。
   - 阶段 A：只把系统声音的来源从 ScreenCaptureKit 换成 Core Audio 进程 tap（macOS 14.2 及以上），麦克风、混音、写文件都不动。
   - 阶段 B：去掉 AVAudioEngine，自己做混音，以麦克风时钟为准。
2. 只做阶段 A，并且先做原型。阶段 B 不做。两位评审者意见一致。
3. 方向可行，但现在不能直接进入编码。阶段 A 的改动量比最初估计大：除了采集本身，还要重做权限引导、给混合模式补系统声道的静音检测、改 QA 自动化。
4. 做不做取决于原型能否证实两点：不需要屏幕录制权限；显示器睡眠和锁屏时系统声音继续录入。两点都已证实：锁屏 150 秒、显示器睡眠 95 秒期间持续有声，锁屏和显示器睡眠状态下新启动采集也成功。
5. 产品决定（2026-12-08）：最低系统版本提到 macOS 14.2。实现阶段 A 时只保留 tap 一套系统声音采集，删除 ScreenCaptureKit 路径；13.0 到 14.1 的用户停留在 1.0.x。

## 对最初评审的修正

最初评审写的是「整类设备问题消失，可能不再需要屏幕录制权限」。调研后修正三处：

| 原说法 | 修正 | 依据 |
|---|---|---|
| 输出设备变化不再影响录音 | 未必成立。聚合设备是否必须挂真实输出设备，资料互相矛盾，要由原型对比决定；挂了的话输出设备变化时系统声音链路仍要重建 | 一篇第三方实测文章称「只挂 tap」时只出零样本；评审方称部分实现里只挂 tap 可以工作。两边都没有在本机验证 |
| 可以删掉旧的系统声音采集代码 | 只有把最低系统版本提到 14.2 才成立 | SDK 头文件 `AudioHardwareTapping.h` 标注 `API_AVAILABLE(macos(14.2))`；应用 target 的 `MACOSX_DEPLOYMENT_TARGET = 13.0` |
| 删掉启动检查、引擎配置变化处理、蓝牙特判 | 只在阶段 B 成立。这些都是 AVAudioEngine 带来的，阶段 A 不碰引擎 | 代码阅读 |

另有一个现存问题：`SimpleRecorder/Info.plist` 第 37 行的键是 `NSSystemAudioCaptureUsageDescription`，苹果文档要求的键是 `NSAudioCaptureUsageDescription`。当前走 ScreenCaptureKit，这个键没有被用到，没有造成故障；改用 tap 时必须改对。

## 现状

- 系统声音：`SCStream`（2×2 像素、每秒 5 帧的屏幕流，只取音频）→ 在 `systemAudioSampleQueue` 串行队列上转成 48 kHz 单声道 → 缓冲队列 → `AVAudioSourceNode` → 录音混音器。入口在 `SimpleRecorder/Managers/AudioRecorderManagerSystemAudio.swift:122`。
- 权限：需要「屏幕与系统音频录制」。用户在菜单或设置页切到系统声音、混合模式之前，应用先用 `CGPreflightScreenCaptureAccess` 检查，没有权限就拉起 PermissionFlow 拖拽授权引导并阻止切换（`SimpleRecorder/SimpleRecorderApp.swift:363-393`、`SimpleRecorder/Views/MainWindowSettingsView.swift:238-257`）。
- 显示器睡眠：录系统声音时持有 `PreventUserIdleDisplaySleep` 断言，注释写明原因是「避免 ScreenCaptureKit 捕获对象失效导致录音中断」（`SimpleRecorder/Managers/AudioRecorderManagerEngine.swift:1255-1277`）。现在录系统声音时屏幕不会自动熄灭。
- 仅系统声音模式不经过启动稳定检查（`AudioRecorderManagerEngine.swift:366-369`）。
- 静音告警在混合模式下只看麦克风，不看系统声音（`AudioRecorderManagerEngine.swift:678` 起）。
- 断流监测靠 `capturedSystemAudioFrameCount` 持续增长判断系统声音采集存活，8 秒不增长判为断流（`AudioRecorderManagerSystemAudio.swift:298`）。
- 中断数据：本机日志 101 次录音中有 11 次中断，其中 8 次是系统声音断流，触发原因没有逐条归因。
- 采集侧中断已改为同一文件内重建并补静音（提交 a5d52d6）。重建会拆掉整个采集链路（含麦克风），等 2 秒后重连。

## 已核实的事实

| 事实 | 来源 |
|---|---|
| `AudioHardwareCreateProcessTap` / `AudioHardwareDestroyProcessTap` 在 macOS 14.2 可用 | 本机 SDK 头文件 |
| `CATapDescription` 支持「全局 tap 但排除指定进程」、单声道混合、私有 tap；按 bundle ID 指定进程要 macOS 26.0，更早的系统只能传进程对象 ID | 本机 SDK 头文件 |
| 用 tap 采集必须在 Info.plist 写 `NSAudioCaptureUsageDescription`；第一次从含 tap 的聚合设备开始录音时，系统弹出「系统音频录制」授权 | 苹果文档《Capturing system audio with Core Audio taps》 |
| 给 `AudioDeviceCreateIOProcIDWithBlock` 传入调度队列时，回调在该队列上同步执行；传空则在音频 IO 线程上直接执行 | 本机 SDK 头文件 `AudioHardware.h` |
| 聚合设备打开 `tapautostart` 时，`AudioDeviceStart` 会一直等到被采集的进程开始出声才返回 | 本机 SDK 头文件 `AudioHardware.h` |
| 应用未启用 App Sandbox，启用了 Hardened Runtime；测试 target 的最低系统版本已经是 14.0 | entitlements 与工程配置 |

## 来自第三方或评审方记忆、未在本机验证的说法

- tap 路径只涉及「系统音频录制」这一项权限，不需要屏幕录制权限，也没有 macOS 15 起每月一次的屏幕录制重新确认。多个开源项目的改造说明一致，可信度较高。
- 没有公开接口可以预先查询这项权限是否已授予；被拒绝时创建成功但持续输出全零。
- 需要稳定的签名身份，未签名构建不弹授权框。
- tap 输出格式跟随输出设备，常见为 48 kHz Float32；输出设备采样率不同时需要转换。
- 应用自己还没有播放过声音时，把本进程 PID 换算成进程对象 ID 可能失败，导致无法排除自己。
- 非沙盒加 Hardened Runtime 下不需要额外 entitlement。

## 完全没有资料的问题

- 显示器睡眠、锁屏时，tap 是否继续出帧、是否有声；在锁屏状态下新启动的 tap 能否工作（关系到定时录音）。
- 输出设备切换瞬间 tap 的表现。
- 系统里没有任何声音在播放时，回调是否仍然持续到达。
- 进程被强杀后，私有聚合设备和 tap 是否被系统回收。

## 原型结果

原型是独立小程序（bundle ID `com.meetingrecorderpro.tapprototype`，Developer ID 签名，Info.plist 只有 `NSAudioCaptureUsageDescription`），运行在 macOS 27.0.1，输出设备为 USB 音箱和 Mac Studio 内置扬声器，均为 48 kHz。每秒记录回调数、帧数和峰值。测试音为 440 Hz 正弦波。

| 验证项 | 结果 | 结论 |
|---|---|---|
| 无屏幕录制权限时录到测试音 | 通过。`CGPreflightScreenCaptureAccess` 返回 false，授权「系统音频录制」后峰值 -14.7 dB，40 秒共 1746432 帧，无缺失 | 不需要屏幕录制权限 |
| 聚合设备只挂 tap，不挂输出设备 | 通过，与挂输出设备的结果相同 | 采用只挂 tap，不依赖具体输出设备。第三方文章「只挂 tap 出零样本」在本机不成立 |
| 没有声音播放时 | 回调照常到达，每秒约 94 次、48000 帧，数据为全零 | 现有 8 秒断流监测可以沿用 |
| 打开 `tapautostart` | 无声的 6 秒内回调数为 0，有声音后才开始 | 不使用这个选项 |
| 排除本进程 | 通过。应用启动后未播放过声音时也能换算出进程对象 ID；不排除时本进程的测试音被录入（-17.8 dB），排除后为全零 | 可以排除自身 |
| 强杀进程后重新运行 | 通过，立即可以再次采集 | 没有残留问题 |
| 录音中切换输出设备（USB 音箱与内置扬声器互切） | 两种聚合设备配置下回调和电平都没有中断 | 这两类设备之间切换不需要重建。蓝牙、HDMI、AirPlay、不同采样率的设备未测 |
| 录音中显示器睡眠 95 秒（同时锁屏） | 通过。95 秒每秒都有帧且有声，125 秒共 5944832 帧，折合每秒约 48000 帧 | 显示器睡眠不影响采集，tap 路径可以去掉防显示器睡眠断言 |
| 显示器睡眠状态下新启动采集 | 通过。睡眠第 45 秒新启动的进程立即出帧且有声 | 定时录音在熄屏时可以录到系统声音 |
| 录音中锁屏 150 秒 | 通过。全程锁屏，149 秒每秒都有帧且有声，共 7144448 帧，折合每秒约 48000 帧 | 锁屏不影响采集 |
| 锁屏状态下新启动采集 | 通过。已运行的进程在锁屏第 55 秒新建 tap，以及锁屏期间新启动的进程，都立即出帧且有声 | 定时录音在锁屏时可以录到系统声音。这轮测试里显示器没有进入睡眠 |
| 输出设备为 44.1 kHz（内置扬声器） | tap 格式仍报告 48 kHz 单声道，每秒约 48000 帧，测试音过零约每秒 882 次，对应 441 Hz，音高正确 | 只挂 tap 时 tap 的格式不跟随输出设备采样率 |
| 录音中把输出设备采样率改为 44.1、48、96 kHz | 回调和帧数没有中断，tap 格式始终是 48 kHz；改动瞬间测试音有不到 1 秒的空隙，无法区分是播放端停顿还是采集缺失 | 不需要为采样率变化重建 |
| 录音中在 48 kHz 音箱和 44.1 kHz 内置扬声器之间切换 | 同上，帧数连续 | 同上 |
| 输出到显示器音频（DisplayPort） | 通过，有帧有声，音高正确 | 显示器输出可用 |
| 回调包大小 | 每次 512 帧，每秒约 94 次；tap 格式为 48 kHz 单声道 Float32 | 缓冲队列按帧数计 |

还没测的：权限拒绝及拒绝后重新打开、蓝牙耳机（含通话模式）、完全没有输出设备、AirPlay 输出、30 分钟混合录音的漂移。

## 阶段 A 设计

### 采集

1. 用 tap 实现替换 ScreenCaptureKit 实现（最低系统版本提到 14.2 后不再保留旧实现）。现有代码多处直接判断 `systemAudioStream`（混合模式的复用校验、启动期重建、启动失败清理、停止清理、重连拆除），都要改成面向新的采集对象。
2. tap 实现：
   - 全局单声道混合 tap，排除本应用进程；QA 构建下不排除，与现有 `excludesCurrentProcessAudio` 的行为一致。私有 tap，不静音原输出。
   - 私有聚合设备，只挂 tap，不挂输出设备，不打开 `tapautostart`（依据见「原型结果」）。
   - 音频 IO 回调里只把原始数据拷进预先分配的环形缓冲，不加锁、不分配内存、不写日志。格式转换、帧数累计、暂停判断和入队都放在 `systemAudioSampleQueue` 上做，与现有 ScreenCaptureKit 回调在同一个串行队列，转换器的互斥关系保持不变。评审指出原稿「回调里直接调用 `enqueueSystemAudioBuffer`」不可行，因为该函数会加锁并在队列满时写日志，已按此修正。
   - 每次回调都累加 `capturedSystemAudioFrameCount`，否则断流监测和重连验收会一直判失败。
   - 读取 tap 的实际流格式后转换，不假设采样率、声道数或是否交错。原型里各种输出采样率下 tap 都是 48 kHz 单声道，但这只是一台机器的结果，转换逻辑仍然保留。
   - 创建中途失败时按相反顺序回滚；停止顺序为停设备 → 销毁 IOProc → 销毁聚合设备 → 销毁 tap。
3. 输出设备变化：原型里 USB 音箱与内置扬声器互切时采集不受影响，默认不做任何处理。保留监听 tap 格式变化：格式变了才在系统声音采集器内部重建 tap 和聚合设备，麦克风不受影响；连续失败才升级为现有的会话级重连。蓝牙等设备的表现待补测后再定。
4. 暂停：沿用现有做法，采集不停，在消费队列上丢弃数据；暂停期间输出设备变化按上一条处理。
5. 缓冲队列的水位和上限目前按包数计（按 ScreenCaptureKit 约 20 毫秒一包估算），tap 的包大小随设备变化，改为按帧数计。
6. 去掉录系统声音时的防显示器睡眠断言，保留防系统休眠断言（依据见「原型结果」）。

### 权限

1. Info.plist 增加 `NSAudioCaptureUsageDescription`，删除写错的 `NSSystemAudioCaptureUsageDescription`。
2. 去掉切换音源前的屏幕录制权限拦截和 PermissionFlow 拖拽引导。由于没有预检接口，改为允许切换，在设置页提供「测试系统声音」入口主动触发授权，并提供跳转「系统音频录制」设置的入口。
3. 被拒绝时没有明确信号，只有全零音频。混合模式和定时录音下这会录出一整场系统声道无声的文件，属于 P0。因此必须给系统声音这一路单独加电平检测：仅系统声音模式沿用现有静音告警；混合模式下系统声道持续全零时，文案区分「没有声音在播放」和「可能没有权限」，并给出设置入口。全零（数字静音）与「有采集但很安静」可以区分，前者才提示权限。
4. 老用户升级后第一次录系统声音会看到一次新的授权框。如果第一次是无人值守的定时录音，弹框无人点击，这一场系统声音会是静音。缓解办法：升级后首次启动时主动引导授权。
5. 权限问题、无可用设备这类不可恢复的错误不进入 3 次重连重试，直接提示。

### 涉及文件

新增采集实现；修改 `AudioRecorderManagerSystemAudio.swift`、`AudioRecorderManagerCore.swift`、`AudioRecorderManagerEngine.swift`、`AudioRecorderManagerUI.swift`、`AudioRecorderManagerDevice.swift`、`AppSettingsCore.swift`、`SimpleRecorderApp.swift`、`MainWindowSettingsView.swift`、`Info.plist`、`QAAutomationRunner.swift`（两处屏幕录制权限前置检查会让系统声音步骤全部跳过，完整 QA 因此失败）、`scripts/build_qa_app.sh`（没有 Developer ID 证书时 QA 构建未签名，可能不弹授权框）、相关文档。

## 原型验证清单

原型是一个独立的最小 App：全新 bundle ID，用 Developer ID 签名，Info.plist 只写 `NSAudioCaptureUsageDescription`，不申请屏幕录制权限。每项记录回调帧数和峰值电平。

第一组决定做不做：

| # | 验证项 | 通过标准 | 不通过的后果 |
|---|---|---|---|
| 1 | 无屏幕录制权限时录到测试音 | 授权「系统音频录制」后峰值明显高于静音 | 放弃 |
| 2 | 录音中显示器睡眠 60 秒 | 期间持续出帧且有声 | 保留防显示器睡眠断言，收益减半 |
| 3 | 录音中锁屏 60 秒 | 同上 | 同上 |
| 4 | 锁屏或显示器睡眠状态下新启动采集 | 能出声 | 定时录音在锁屏时录不到系统声音，需保留现状或提示 |
| 5 | 聚合设备只挂 tap，对比挂当前输出设备 | 记录两种配置是否出声 | 决定输出设备变化时是否需要重建 |
| 6 | 权限全过程：未决定、拒绝、拒绝后去设置里打开 | 记录每种状态下是报错还是全零，是否要重启应用 | 决定检测和提示方式 |

第二组决定怎么做：

| # | 验证项 | 关注点 |
|---|---|---|
| 7 | 切换输出设备（内置扬声器、有线耳机、蓝牙耳机） | 回调是否停止、重建耗时 |
| 8 | 蓝牙耳机通话模式加麦克风同时录 | 是否互相干扰、是否全零 |
| 9 | 输出设备非 48 kHz，以及录音中改采样率 | 数据非零、音高和时长正确 |
| 10 | 没有任何声音播放时 | 回调是否持续到达 |
| 11 | 排除本进程，含应用启动后还没播放过声音的情况 | 本进程后续播放的声音不被录入 |
| 12 | 强杀进程后 | 没有残留聚合设备，重启后能立即再录 |
| 13 | 无输出设备、HDMI、AirPlay 输出 | 记录行为 |
| 14 | 混合模式连续 30 分钟 | 系统声音相对麦克风的漂移、缓冲队列有无溢出或欠载 |

## 阶段 B 评估

去掉 AVAudioEngine 才能删掉启动检查、引擎配置变化处理和蓝牙特判。这些问题的用户可见影响已经被别的办法消掉：启动期间的音频改为预录补写，设备变化改为同文件重连。阶段 B 要重写混音、时钟对齐和两路缓冲，属于录音核心路径的大改，剩余收益主要是代码更简单。不做，除非阶段 A 上线后日志显示引擎相关中断仍然频繁。

## 不保留 ScreenCaptureKit 回退

最低系统版本提到 14.2 后删除 ScreenCaptureKit 路径，tap 失败时不回退。回退会重新要求屏幕录制权限，两种权限混在一起，问题也更难排查。前提是待补测的蓝牙、非 48 kHz、无输出设备等情况没有发现高频出现的死角。

## 风险

- 权限被拒绝时只能靠全零判断，提示可能不够及时。
- 老用户升级后首次定时录音可能录不到系统声音。
- tap 是较新的接口，第三方报告过「采样率重新协商后全零输出」。
- 原型只在 macOS 27.0.1 一台机器上跑过，14.2 到 26 的行为没有验证。

## 需要产品决定的事

1. 已决定：最低系统版本提到 macOS 14.2。
2. 待决定：老用户升级时多一次授权弹窗是否可以接受。

## 评审记录

- 评审方：Antigravity（本机默认模型，只读模式，3 轮，前两轮因工具权限被拒没有产出，第三轮约 6 分钟）。
- 主控复核：评审指出的源码事实已逐条对照源码核实，均属实，包括 `enqueueSystemAudioBuffer` 加锁并写日志、仅系统声音模式跳过启动检查、混合模式静音告警只看麦克风、切换音源前的权限拦截、QA 的权限前置检查。
- 采纳：实时回调不能直接接现有入队函数；权限被拒绝的兜底在混合和定时录音下失效；改动范围漏了 5 个文件；输出设备变化不应拆麦克风；原型清单缺 8 项；聚合设备配置应由原型对比决定。
- 主控补充：头文件写明给 IOProc 传调度队列时回调在该队列上执行，所以「回调一定在实时线程」不是唯一情形，但同步调度仍会让音频线程等待，环形缓冲方案更稳妥，予以采纳；头文件写明 `tapautostart` 会让启动等到有声音才返回，评审方建议的「只挂 tap 加自动启动」与断流监测冲突，需要原型验证。
- 未核实：评审方关于 tap 运行时行为的说法都标注了「未在本机核实」，已全部转成原型验证项。

## 资料来源

- 苹果文档：Capturing system audio with Core Audio taps（developer.apple.com/documentation/coreaudio/capturing-system-audio-with-core-audio-taps）
- 本机 SDK：`CoreAudio.framework/Headers/AudioHardwareTapping.h`、`CATapDescription.h`、`AudioHardware.h`
- DGR Labs：Capturing System Audio on macOS in 2026（第三方实测文章）
- GitHub：TrigrD3/bartune 的 PR 227、PCcoding666/LCT 的 PR 16、michaelwilhelmsen/humla 的 issue 220（第三方改造说明）
