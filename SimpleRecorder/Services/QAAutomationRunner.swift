//
//  QAAutomationRunner.swift
//  会议录音 Pro
//
//  仅在通过 --qa-scenario 启动时运行，用于打包产物的自动回归验证。
//

#if QA_AUTOMATION

import AppKit
import AVFoundation
import Foundation
import ScreenCaptureKit

final class QAAutomationRunner {
    static private(set) var isActive = false

    private let scenarioURL: URL
    private let fileManager = FileManager.default
    private let isoFormatter = ISO8601DateFormatter()
    private var qaAudioPlayer: AVAudioPlayer?
    private var qaAudioPlayers: [AVAudioPlayer] = []

    static func fromCommandLine() -> QAAutomationRunner? {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: "--qa-scenario"),
            args.indices.contains(index + 1)
        else {
            return nil
        }

        isActive = true
        return QAAutomationRunner(
            scenarioURL: URL(fileURLWithPath: args[index + 1]).standardizedFileURL)
    }

    init(scenarioURL: URL) {
        self.scenarioURL = scenarioURL
    }

    func start() {
        Task { @MainActor in
            await run()
        }
    }

    @MainActor
    private func run() async {
        LogManager.shared.info("QA 自动化启动 | 场景: \(scenarioURL.path)")

        var outputURL = scenarioURL.deletingLastPathComponent().appendingPathComponent(
            "qa-result.json")
        var report = QAReport.bootstrap(scenarioURL: scenarioURL.path)
        var snapshot: QASettingsSnapshot?

        do {
            let scenario = try loadScenario()
            outputURL = scenario.outputURL(defaultBaseURL: scenarioURL.deletingLastPathComponent())
            report.recordingsPath = scenario.recordingsURL.path

            snapshot = QASettingsSnapshot.capture()
            try prepareEnvironment(for: scenario)

            TimerTaskManager.shared.stopScheduler()

            if scenario.audibleModeCheck {
                report.steps.append(contentsOf: await runAudibleModeCheck(for: scenario))
            } else {
                if scenario.includeSettings {
                    report.steps.append(runSettingsRoundTrip())
                }

                report.steps.append(
                    await runRecordingStep(
                        name: "4.1 microphone-basic",
                        source: .microphone,
                        duration: scenario.recordDuration,
                        playSystemAudio: false
                    )
                )

                report.steps.append(
                    await runPauseResumeStep(
                        durationBeforePause: max(1.0, scenario.recordDuration / 2),
                        pauseDuration: scenario.pauseDuration,
                        durationAfterResume: max(1.0, scenario.recordDuration / 2)
                    )
                )

                report.steps.append(
                    await runRecordingStep(
                        name: "4.5 microphone-second-pass",
                        source: .microphone,
                        duration: max(2.0, scenario.recordDuration / 2),
                        playSystemAudio: false
                    )
                )

                report.steps.append(
                    await runExplicitMicrophoneStep(duration: max(2.0, scenario.recordDuration / 2))
                )

                if scenario.includeMP3 {
                    report.steps.append(
                        await runMP3OutputStep(duration: max(2.0, scenario.recordDuration / 2))
                    )
                }

                if scenario.includeSystemAudio {
                    report.steps.append(
                        await runSystemAudioStep(
                            name: "4.3 system-audio",
                            source: .systemAudio,
                            duration: scenario.recordDuration
                        )
                    )
                }

                if scenario.includeMixedAudio {
                    report.steps.append(
                        await runSystemAudioStep(
                            name: "4.4 mixed-audio",
                            source: .both,
                            duration: scenario.recordDuration
                        )
                    )
                }

                let interruptionDuration = max(2.0, scenario.recordDuration / 2)
                report.steps.append(
                    await runInterruptionSameFileStep(
                        name: "7.5 interruption-same-file-microphone",
                        source: .microphone,
                        reason: .deviceChanged,
                        duration: interruptionDuration,
                        whilePaused: false
                    )
                )
                if scenario.includeSystemAudio {
                    report.steps.append(
                        await runInterruptionSameFileStep(
                            name: "7.5b interruption-same-file-system-audio",
                            source: .systemAudio,
                            reason: .systemAudioCaptureStalled,
                            duration: interruptionDuration,
                            whilePaused: false
                        )
                    )
                    report.steps.append(
                        await runInterruptionSameFileStep(
                            name: "7.5c interruption-while-paused",
                            source: .systemAudio,
                            reason: .systemAudioCaptureStalled,
                            duration: interruptionDuration,
                            whilePaused: true
                        )
                    )
                }
                if scenario.includeMixedAudio {
                    report.steps.append(
                        await runInterruptionSameFileStep(
                            name: "7.5d interruption-same-file-mixed",
                            source: .both,
                            reason: .deviceChanged,
                            duration: interruptionDuration,
                            whilePaused: false
                        )
                    )
                }

                if scenario.includeTimer {
                    report.steps.append(
                        await runTimerAutoStartStep(duration: scenario.recordDuration)
                    )
                }

                report.steps.append(runManualCoverageNotice())
            }
        } catch {
            report.steps.append(
                QAStepResult(
                    name: "0 bootstrap",
                    status: .failed,
                    startedAt: Date(),
                    finishedAt: Date(),
                    message: error.localizedDescription,
                    details: [:],
                    recordings: []
                )
            )
            LogManager.shared.error("QA 自动化初始化失败 | 错误: \(error.localizedDescription)")
        }

        if AudioRecorderManager.shared.isRecording {
            await stopCurrentRecording()
        }

        snapshot?.restore()
        qaAudioPlayers.removeAll()

        report.finishedAt = Date()
        report.summary = QASummary(steps: report.steps)
        do {
            try write(report: report, to: outputURL)
            LogManager.shared.info("QA 自动化完成 | 报告: \(outputURL.path)")
        } catch {
            LogManager.shared.error("QA 报告写入失败 | 错误: \(error.localizedDescription)")
        }

        NSApp.terminate(nil)
    }

    private func loadScenario() throws -> QAScenario {
        let data = try Data(contentsOf: scenarioURL)
        return try JSONDecoder().decode(QAScenario.self, from: data)
    }

    private func write(report: QAReport, to url: URL) throws {
        try fileManager.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(report)
        try data.write(to: url, options: .atomic)
    }

    @MainActor
    private func prepareEnvironment(for scenario: QAScenario) throws {
        try fileManager.createDirectory(at: scenario.recordingsURL, withIntermediateDirectories: true)

        let settings = AppSettings.shared
        settings.recordingsPath = scenario.recordingsURL
        settings.audioSource = .microphone
        settings.outputFormat = .m4a
        settings.openFolderAfterRecording = false
        settings.selectedDeviceID = "default"
        settings.maxDurationHours = 0
        settings.maxDurationMinutes = max(5, Int(ceil(scenario.recordDuration / 60.0)) * 5)
    }

    @MainActor
    private func runSettingsRoundTrip() -> QAStepResult {
        let startedAt = Date()
        let settings = AppSettings.shared
        let originalDimIcon = settings.dimIconWhenIdle
        let originalShowDuration = settings.showDurationWhenRecording
        let originalIconStyle = settings.iconStyle
        let originalTimerAction = settings.timerActionType
        let originalTimerReminder = settings.timerReminderMinutes
        let originalPreventSleep = settings.preventSleepWithSchedule

        settings.dimIconWhenIdle.toggle()
        settings.showDurationWhenRecording.toggle()
        settings.iconStyle = .circleDot
        settings.timerActionType = .autoStart
        settings.timerReminderMinutes = 3
        settings.preventSleepWithSchedule.toggle()

        let passed =
            settings.dimIconWhenIdle != originalDimIcon
            && settings.showDurationWhenRecording != originalShowDuration
            && settings.iconStyle == .circleDot
            && settings.timerActionType == .autoStart
            && settings.timerReminderMinutes == 3
            && settings.preventSleepWithSchedule != originalPreventSleep

        settings.dimIconWhenIdle = originalDimIcon
        settings.showDurationWhenRecording = originalShowDuration
        settings.iconStyle = originalIconStyle
        settings.timerActionType = originalTimerAction
        settings.timerReminderMinutes = originalTimerReminder
        settings.preventSleepWithSchedule = originalPreventSleep

        return QAStepResult(
            name: "3.x 5.x settings-round-trip",
            status: passed ? .passed : .failed,
            startedAt: startedAt,
            finishedAt: Date(),
            message: passed ? "基础设置可写入、可回读、可恢复" : "设置回读结果不符合预期",
            details: [
                "checked": "dimIconWhenIdle, showDurationWhenRecording, iconStyle, timerActionType, timerReminderMinutes, preventSleepWithSchedule"
            ],
            recordings: []
        )
    }

    @MainActor
    private func runRecordingStep(
        name: String,
        source: AudioSource,
        duration: TimeInterval,
        playSystemAudio: Bool
    ) async -> QAStepResult {
        let startedAt = Date()
        let before = audioFiles()

        AppSettings.shared.audioSource = source
        AppSettings.shared.outputFormat = .m4a
        AppSettings.shared.openFolderAfterRecording = false

        guard AudioRecorderManager.shared.startRecording() else {
            return failedStep(
                name: name,
                startedAt: startedAt,
                message: "录音启动 API 返回失败",
                details: ["source": source.rawValue]
            )
        }

        guard await waitForState(.recording, timeout: 12.0) else {
            await stopCurrentRecording()
            return failedStep(
                name: name,
                startedAt: startedAt,
                message: "录音未在超时时间内进入 recording 状态",
                details: currentRecorderDetails(source: source)
            )
        }

        if playSystemAudio {
            playSystemAudioPrompt(name)
        }

        await sleep(seconds: duration)
        await stopCurrentRecording()

        let recordings = newRecordings(since: before)
        let minimumBytes = minimumRecordingBytes(for: source)
        let passed = recordings.contains {
            $0.isValid(
                minimumBytes: minimumBytes,
                minimumDuration: minimumRecordingDuration(expected: duration),
                level: audioLevelRequirement(for: source)
            )
        }
        return QAStepResult(
            name: name,
            status: passed ? .passed : .failed,
            startedAt: startedAt,
            finishedAt: Date(),
            message: passed ? "录音已生成有效文件" : "未发现达到有效阈值的录音文件",
            details: currentRecorderDetails(source: source).merging(
                ["minimumFileBytes": "\(minimumBytes)"], uniquingKeysWith: { _, new in new }),
            recordings: recordings
        )
    }

    /// 手动选择麦克风：录音必须走独立采集链路，且不改动系统默认输入。
    /// 选当前默认设备对应的物理麦克风，音量条件与其他麦克风场景一致；
    /// 默认输入不是可采集的物理设备时，改选第一个物理麦克风。
    @MainActor
    private func runExplicitMicrophoneStep(duration: TimeInterval) async -> QAStepResult {
        let name = "4.6 microphone-explicit-device"
        let startedAt = Date()
        let recorder = AudioRecorderManager.shared
        let settings = AppSettings.shared

        settings.refreshInputDevices()
        let physicalDevices = settings.availableInputDevices.filter { $0.id != "default" }
        let defaultBefore = recorder.currentDefaultInputDeviceInfo()?.id
        guard
            let device = physicalDevices.first(where: { $0.id == defaultBefore })
                ?? physicalDevices.first
        else {
            return failedStep(name: name, startedAt: startedAt, message: "没有可手动选择的物理麦克风")
        }

        let originalSelection = settings.selectedDeviceID
        defer { settings.selectedDeviceID = originalSelection }
        settings.selectedDeviceID = device.id
        settings.audioSource = .microphone
        settings.outputFormat = .m4a
        settings.openFolderAfterRecording = false

        let before = audioFiles()
        guard recorder.startRecording() else {
            return failedStep(name: name, startedAt: startedAt, message: "录音启动 API 返回失败")
        }
        guard await waitForState(.recording, timeout: 12.0) else {
            await stopCurrentRecording()
            return failedStep(
                name: name,
                startedAt: startedAt,
                message: "手动选择麦克风后录音未进入 recording 状态",
                details: ["deviceID": device.id]
            )
        }
        let usedIndependentCapture = recorder.microphoneCaptureSession != nil

        await sleep(seconds: duration)
        await stopCurrentRecording()
        let defaultAfter = recorder.currentDefaultInputDeviceInfo()?.id

        let recordings = newRecordings(since: before)
        let minimumBytes = minimumRecordingBytes(for: .microphone)
        let fileIsValid = recordings.contains {
            $0.isValid(
                minimumBytes: minimumBytes,
                minimumDuration: minimumRecordingDuration(expected: duration),
                level: .nonSilent
            )
        }
        let defaultUnchanged = defaultAfter == defaultBefore
        let passed = fileIsValid && usedIndependentCapture && defaultUnchanged

        let message: String
        if passed {
            message = "手动选择的麦克风经独立采集录音成功，系统默认输入未被修改"
        } else if !usedIndependentCapture {
            message = "手动选择麦克风时没有走独立采集链路"
        } else if !defaultUnchanged {
            message = "录音修改了系统默认输入设备"
        } else {
            message = "手动选择麦克风后未生成有效文件"
        }
        return QAStepResult(
            name: name,
            status: passed ? .passed : .failed,
            startedAt: startedAt,
            finishedAt: Date(),
            message: message,
            details: [
                "deviceID": device.id,
                "deviceName": device.name,
                "usedIndependentCapture": "\(usedIndependentCapture)",
                "defaultInputBefore": defaultBefore ?? "nil",
                "defaultInputAfter": defaultAfter ?? "nil",
                "minimumFileBytes": "\(minimumBytes)",
            ],
            recordings: recordings
        )
    }

    @MainActor
    private func runPauseResumeStep(
        durationBeforePause: TimeInterval,
        pauseDuration: TimeInterval,
        durationAfterResume: TimeInterval
    ) async -> QAStepResult {
        let name = "4.2 microphone-pause-resume"
        let startedAt = Date()
        let before = audioFiles()

        AppSettings.shared.audioSource = .microphone
        AppSettings.shared.outputFormat = .m4a
        AppSettings.shared.openFolderAfterRecording = false

        guard AudioRecorderManager.shared.startRecording() else {
            return failedStep(name: name, startedAt: startedAt, message: "录音启动 API 返回失败")
        }
        guard await waitForState(.recording, timeout: 12.0) else {
            await stopCurrentRecording()
            return failedStep(name: name, startedAt: startedAt, message: "录音未进入 recording 状态")
        }

        await sleep(seconds: durationBeforePause)
        AudioRecorderManager.shared.pauseRecording()
        guard await waitForState(.paused, timeout: 4.0) else {
            await stopCurrentRecording()
            return failedStep(name: name, startedAt: startedAt, message: "暂停后未进入 paused 状态")
        }

        await sleep(seconds: pauseDuration)
        AudioRecorderManager.shared.resumeRecording()
        guard await waitForState(.recording, timeout: 4.0) else {
            await stopCurrentRecording()
            return failedStep(name: name, startedAt: startedAt, message: "继续后未恢复 recording 状态")
        }

        await sleep(seconds: durationAfterResume)
        await stopCurrentRecording()

        let recordings = newRecordings(since: before)
        let minimumBytes = minimumRecordingBytes(for: .microphone)
        let expectedDuration = durationBeforePause + durationAfterResume
        let passed = recordings.contains {
            $0.isValid(
                minimumBytes: minimumBytes,
                minimumDuration: minimumRecordingDuration(expected: expectedDuration),
                level: .nonSilent
            )
        }
        return QAStepResult(
            name: name,
            status: passed ? .passed : .failed,
            startedAt: startedAt,
            finishedAt: Date(),
            message: passed ? "暂停/继续后录音已保存" : "暂停/继续场景未生成有效文件",
            details: currentRecorderDetails(source: .microphone).merging(
                ["minimumFileBytes": "\(minimumBytes)"], uniquingKeysWith: { _, new in new }),
            recordings: recordings
        )
    }

    /// 系统声音场景共用的前置条件；不满足时返回对应的 skipped 结果。
    @MainActor
    private func systemAudioPrerequisiteSkip(name: String, startedAt: Date) async -> QAStepResult? {
        guard AppSettings.isSystemAudioSupported else {
            return skippedStep(
                name: name,
                startedAt: startedAt,
                message: "当前 macOS 不支持 ScreenCaptureKit 系统音频采集"
            )
        }

        guard AppSettings.hasScreenCapturePermission else {
            AppSettings.requestScreenCapturePermission()
            return skippedStep(
                name: name,
                startedAt: startedAt,
                message: "缺少屏幕录制权限，已触发系统权限申请；授权后重新运行脚本可自动验证",
                details: ["permission": "screen_capture_missing"]
            )
        }

        let availability = await screenCaptureDisplayAvailability()
        guard availability.isAvailable else {
            return skippedStep(
                name: name,
                startedAt: startedAt,
                message: "当前自动化进程无法枚举可录制显示器，系统音频场景留待有 display 的环境验证",
                details: availability.details
            )
        }
        return nil
    }

    @MainActor
    private func runSystemAudioStep(
        name: String,
        source: AudioSource,
        duration: TimeInterval
    ) async -> QAStepResult {
        let startedAt = Date()
        if let skipped = await systemAudioPrerequisiteSkip(name: name, startedAt: startedAt) {
            return skipped
        }

        return await runRecordingStep(
            name: name,
            source: source,
            duration: duration,
            playSystemAudio: true
        )
    }

    /// 验证采集侧中断后在同一个文件里继续：中断由代码触发，
    /// 拆链路、重建采集、补静音和保存都是真实路径。
    /// 含系统声音的模式用测试音保证中断前后都有可验证的声音；仅麦克风模式无人说话，
    /// 只验证文件数、时长和非数字静音。
    /// - Parameter whilePaused: 为 true 时先暂停再触发中断，验证暂停期间不自动恢复、
    ///   继续时才重建采集。
    @MainActor
    private func runInterruptionSameFileStep(
        name: String,
        source: AudioSource,
        reason: RecordingInterruptionReason,
        duration: TimeInterval,
        whilePaused: Bool
    ) async -> QAStepResult {
        let startedAt = Date()
        if source != .microphone,
            let skipped = await systemAudioPrerequisiteSkip(name: name, startedAt: startedAt)
        {
            return skipped
        }

        let before = audioFiles()
        let recorder = AudioRecorderManager.shared
        AppSettings.shared.audioSource = source
        AppSettings.shared.outputFormat = .m4a
        AppSettings.shared.openFolderAfterRecording = false

        guard recorder.startRecording() else {
            return failedStep(name: name, startedAt: startedAt, message: "录音启动 API 返回失败")
        }
        guard await waitForState(.recording, timeout: 12.0) else {
            await stopCurrentRecording()
            return failedStep(
                name: name, startedAt: startedAt, message: "录音未在超时时间内进入 recording 状态")
        }

        if source != .microphone { playSystemAudioPrompt(name) }
        await sleep(seconds: duration)

        let pauseDuration: TimeInterval = 2.0
        if whilePaused {
            recorder.pauseRecording()
            guard await waitForState(.paused, timeout: 4.0) else {
                await stopCurrentRecording()
                return failedStep(name: name, startedAt: startedAt, message: "暂停后未进入 paused 状态")
            }
        }

        let interruptedAt = Date()
        recorder.handleRecordingInterruption(reason: reason)

        if whilePaused {
            await sleep(seconds: pauseDuration)
            guard recorder.recordingState == .paused, !recorder.isReconnectingCapture else {
                await stopCurrentRecording()
                return failedStep(
                    name: name, startedAt: startedAt,
                    message: "暂停期间发生中断后没有保持暂停（状态 \(recorder.recordingState)）")
            }
            recorder.resumeRecording()
        }

        guard recorder.recordingState == .recording, recorder.isReconnectingCapture else {
            await stopCurrentRecording()
            return failedStep(
                name: name, startedAt: startedAt,
                message: "中断后没有进入同一文件内的采集重连（状态 \(recorder.recordingState)）")
        }

        let reconnectDeadline = RecordingAutomaticRestartPolicy.delays.reduce(0, +) + 20.0
        let reconnectWaitStartedAt = Date()
        while recorder.isReconnectingCapture,
            Date().timeIntervalSince(reconnectWaitStartedAt) < reconnectDeadline
        {
            await sleep(seconds: 0.1)
        }
        guard !recorder.isReconnectingCapture, recorder.recordingState == .recording else {
            await stopCurrentRecording()
            return failedStep(
                name: name,
                startedAt: startedAt,
                message: "中断后采集没有在同一文件内恢复（状态 \(recorder.recordingState)）",
                details: ["reconnectDeadlineSeconds": String(format: "%.0f", reconnectDeadline)]
            )
        }
        let reconnectSeconds = Date().timeIntervalSince(interruptedAt)
            - (whilePaused ? pauseDuration : 0)

        if source != .microphone { playSystemAudioPrompt(name) }
        await sleep(seconds: duration)
        await stopCurrentRecording()

        // 一个文件里应包含：中断前的声音、空档静音、恢复后的声音。
        // 暂停期间的中断不补暂停时长，空档只有重建采集所需的时间。
        let recordings = newRecordings(since: before)
        let minimumBytes = minimumRecordingBytes(for: source)
        let expectedDuration = duration * 2 + (whilePaused ? 0 : reconnectSeconds)
        let validCount = recordings.filter {
            $0.isValid(
                minimumBytes: minimumBytes,
                minimumDuration: minimumRecordingDuration(expected: expectedDuration),
                level: audioLevelRequirement(for: source)
            )
        }.count
        let passed = recordings.count == 1 && validCount == 1
        return QAStepResult(
            name: name,
            status: passed ? .passed : .failed,
            startedAt: startedAt,
            finishedAt: Date(),
            message: passed
                ? "中断后在同一个文件里恢复录音，文件有效且时长覆盖中断前后两部分"
                : "中断后未得到一个完整有效的文件（文件数 \(recordings.count)，有效 \(validCount)）",
            details: currentRecorderDetails(source: source).merging(
                [
                    "minimumFileBytes": "\(minimumBytes)",
                    "reconnectSeconds": String(format: "%.1f", reconnectSeconds),
                    "expectedDurationSeconds": String(format: "%.1f", expectedDuration),
                ],
                uniquingKeysWith: { _, new in new }
            ),
            recordings: recordings
        )
    }

    @MainActor
    private func runAudibleModeCheck(for scenario: QAScenario) async -> [QAStepResult] {
        [
            await runAudibleSystemAudioStep(
                name: "audible-4.3-system-audio",
                source: .systemAudio,
                duration: scenario.recordDuration,
                promptURLs: [scenario.requiredSystemSourceURL]
            ),
            await runAudibleRecordingStep(
                name: "audible-4.1-microphone",
                source: .microphone,
                duration: scenario.recordDuration,
                promptURLs: [scenario.requiredMicrophoneSourceURL]
            ),
            await runAudibleSystemAudioStep(
                name: "audible-4.4-mixed-audio",
                source: .both,
                duration: scenario.recordDuration,
                promptURLs: [
                    scenario.requiredSystemSourceURL,
                    scenario.requiredMicrophoneSourceURL,
                ]
            ),
        ]
    }

    @MainActor
    private func runAudibleSystemAudioStep(
        name: String,
        source: AudioSource,
        duration: TimeInterval,
        promptURLs: [URL]
    ) async -> QAStepResult {
        let startedAt = Date()
        guard AppSettings.isSystemAudioSupported else {
            return skippedStep(
                name: name,
                startedAt: startedAt,
                message: "当前 macOS 不支持 ScreenCaptureKit 系统音频采集"
            )
        }

        guard AppSettings.hasScreenCapturePermission else {
            AppSettings.requestScreenCapturePermission()
            return skippedStep(
                name: name,
                startedAt: startedAt,
                message: "缺少屏幕录制权限，已触发系统权限申请；授权后重新运行脚本可自动验证",
                details: ["permission": "screen_capture_missing"]
            )
        }

        let availability = await screenCaptureDisplayAvailability()
        guard availability.isAvailable else {
            return skippedStep(
                name: name,
                startedAt: startedAt,
                message: "当前自动化进程无法枚举可录制显示器，系统音频场景留待有 display 的环境验证",
                details: availability.details
            )
        }

        return await runAudibleRecordingStep(
            name: name,
            source: source,
            duration: duration,
            promptURLs: promptURLs
        )
    }

    @MainActor
    private func runAudibleRecordingStep(
        name: String,
        source: AudioSource,
        duration: TimeInterval,
        promptURLs: [URL]
    ) async -> QAStepResult {
        let startedAt = Date()
        let before = audioFiles()

        for url in promptURLs {
            guard fileManager.fileExists(atPath: url.path) else {
                return failedStep(
                    name: name,
                    startedAt: startedAt,
                    message: "测试源音频不存在",
                    details: ["missingSource": url.path]
                )
            }
        }

        AppSettings.shared.audioSource = source
        AppSettings.shared.outputFormat = .m4a
        AppSettings.shared.openFolderAfterRecording = false

        guard AudioRecorderManager.shared.startRecording() else {
            return failedStep(
                name: name,
                startedAt: startedAt,
                message: "录音启动 API 返回失败",
                details: ["source": source.rawValue]
            )
        }

        guard await waitForState(.recording, timeout: 12.0) else {
            await stopCurrentRecording()
            return failedStep(
                name: name,
                startedAt: startedAt,
                message: "录音未在超时时间内进入 recording 状态",
                details: currentRecorderDetails(source: source)
            )
        }

        playAudioPrompts(promptURLs, label: name)
        await sleep(seconds: duration)
        await stopCurrentRecording()

        let recordings = newRecordings(since: before)
        let minimumBytes = minimumRecordingBytes(for: source)
        let passed = recordings.contains {
            $0.isValid(
                minimumBytes: minimumBytes,
                minimumDuration: minimumRecordingDuration(expected: duration)
            )
        }
        return QAStepResult(
            name: name,
            status: passed ? .passed : .failed,
            startedAt: startedAt,
            finishedAt: Date(),
            message: passed ? "可听测试录音已生成有效文件" : "未发现达到有效阈值的可听测试录音文件",
            details: currentRecorderDetails(source: source).merging(
                [
                    "minimumFileBytes": "\(minimumBytes)",
                    "playbackSources": promptURLs.map(\.lastPathComponent).joined(separator: ", "),
                ],
                uniquingKeysWith: { _, new in new }),
            recordings: recordings
        )
    }

    @MainActor
    private func screenCaptureDisplayAvailability() async -> (
        isAvailable: Bool, details: [String: String]
    ) {
        guard AppSettings.isSystemAudioSupported else {
            return (false, ["screenCapture": "unsupported"])
        }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: false
            )
            return (
                !content.displays.isEmpty,
                [
                    "displayCount": "\(content.displays.count)",
                    "windowCount": "\(content.windows.count)",
                    "applicationCount": "\(content.applications.count)",
                ]
            )
        } catch {
            return (
                false,
                [
                    "screenCaptureError": error.localizedDescription
                ]
            )
        }
    }

    @MainActor
    private func runMP3OutputStep(duration: TimeInterval) async -> QAStepResult {
        let name = "5.2 output-format-mp3"
        let startedAt = Date()

        guard MP3Encoder.isEncodingAvailable else {
            return skippedStep(
                name: name,
                startedAt: startedAt,
                message: "当前构建未提供 MP3 编码器",
                details: ["backend": MP3Encoder.backendName]
            )
        }

        let before = audioFiles()
        let settings = AppSettings.shared
        settings.audioSource = .microphone
        settings.outputFormat = .mp3
        settings.openFolderAfterRecording = false

        guard AudioRecorderManager.shared.startRecording() else {
            settings.outputFormat = .m4a
            return failedStep(
                name: name,
                startedAt: startedAt,
                message: "MP3 格式录音启动 API 返回失败",
                details: ["backend": MP3Encoder.backendName]
            )
        }

        guard await waitForState(.recording, timeout: 12.0) else {
            await stopCurrentRecording()
            settings.outputFormat = .m4a
            return failedStep(
                name: name,
                startedAt: startedAt,
                message: "MP3 格式录音未进入 recording 状态",
                details: currentRecorderDetails(source: .microphone)
            )
        }

        await sleep(seconds: duration)
        await stopCurrentRecording()

        let minimumBytes = minimumRecordingBytes(for: .microphone)
        let recordings = await waitForNewRecordings(
            since: before,
            extensionName: "mp3",
            minimumBytes: minimumBytes,
            minimumDuration: minimumRecordingDuration(expected: duration),
            level: .nonSilent,
            timeout: 20.0
        )
        settings.outputFormat = .m4a

        let passed = recordings.contains {
            $0.extensionName == "mp3"
                && $0.isValid(
                    minimumBytes: minimumBytes,
                    minimumDuration: minimumRecordingDuration(expected: duration),
                    level: .nonSilent
                )
        }
        return QAStepResult(
            name: name,
            status: passed ? .passed : .failed,
            startedAt: startedAt,
            finishedAt: Date(),
            message: passed ? "MP3 输出已生成有效文件" : "未发现达到有效阈值的 MP3 文件",
            details: currentRecorderDetails(source: .microphone).merging(
                [
                    "backend": MP3Encoder.backendName,
                    "minimumFileBytes": "\(minimumBytes)",
                ],
                uniquingKeysWith: { _, new in new }),
            recordings: recordings
        )
    }

    @MainActor
    private func runTimerAutoStartStep(duration: TimeInterval) async -> QAStepResult {
        let name = "6.2 timer-auto-start"
        let startedAt = Date()
        let before = audioFiles()
        let manager = TimerTaskManager.shared
        let originalTasks = manager.tasks

        AppSettings.shared.audioSource = .microphone
        AppSettings.shared.outputFormat = .m4a
        manager.stopScheduler()

        let now = Date()
        let calendar = Calendar.current
        var task = TimerTask(
            enabled: true,
            hour: calendar.component(.hour, from: now),
            minute: calendar.component(.minute, from: now),
            repeatType: .none,
            actionType: .autoStart,
            reminderMinutes: 1
        )
        task.nextTriggerTime = Date().addingTimeInterval(-1.0)
        task.lastTriggerTime = nil

        manager.tasks = [task]
        guard manager.authorizeAutomaticRecordingForQAAutomation(task) else {
            manager.tasks = originalTasks
            return failedStep(
                name: name,
                startedAt: startedAt,
                message: "无法建立 QA 定时任务的进程内授权",
                details: ["taskID": task.id.uuidString]
            )
        }
        defer {
            manager.revokeAutomaticRecordingForQAAutomation(taskID: task.id)
            manager.tasks = originalTasks
        }
        manager.checkAndTriggerReminders()

        guard await waitForState(.recording, timeout: 12.0) else {
            await stopCurrentRecording()
            return failedStep(
                name: name,
                startedAt: startedAt,
                message: "定时自动录音未在超时时间内启动",
                details: ["taskID": task.id.uuidString]
            )
        }

        await sleep(seconds: duration)
        await stopCurrentRecording()

        let recordings = newRecordings(since: before)
        let minimumBytes = minimumRecordingBytes(for: .microphone)
        let passed = recordings.contains {
            $0.isValid(
                minimumBytes: minimumBytes,
                minimumDuration: minimumRecordingDuration(expected: duration),
                level: .nonSilent
            )
        }
        return QAStepResult(
            name: name,
            status: passed ? .passed : .failed,
            startedAt: startedAt,
            finishedAt: Date(),
            message: passed ? "定时任务自动启动并保存录音" : "定时任务启动后未生成有效录音",
            details: [
                "taskID": task.id.uuidString,
                "minimumFileBytes": "\(minimumBytes)",
            ],
            recordings: recordings
        )
    }

    private func runManualCoverageNotice() -> QAStepResult {
        let now = Date()
        return QAStepResult(
            name: "manual-remainder",
            status: .skipped,
            startedAt: now,
            finishedAt: now,
            message: "以下项目仍需人工或系统授权补测：菜单栏 UI、设置窗口 Tab、快捷键改绑与冲突、提醒弹窗点击、登录项、Finder 打开、录音中退出、强杀恢复、不可写目录、设备插拔、睡眠断言。",
            details: ["coverage": "自动覆盖约 80-90%，剩余为强交互或系统状态类场景"],
            recordings: []
        )
    }

    @MainActor
    private func stopCurrentRecording() async {
        if AudioRecorderManager.shared.isRecording {
            AudioRecorderManager.shared.stopRecording()
        }
        _ = await waitForState(.idle, timeout: 12.0)
    }

    @MainActor
    private func waitForState(_ expected: RecordingState, timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if AudioRecorderManager.shared.recordingState == expected {
                return true
            }
            await sleep(seconds: 0.2)
        }
        return AudioRecorderManager.shared.recordingState == expected
    }

    private func sleep(seconds: TimeInterval) async {
        let nanoseconds = UInt64(max(0.0, seconds) * 1_000_000_000)
        try? await Task.sleep(nanoseconds: nanoseconds)
    }

    private func playSystemAudioPrompt(_ label: String) {
        let url = fileManager.temporaryDirectory.appendingPathComponent(
            "meeting-recorder-qa-tone.wav")

        do {
            try writeToneFile(to: url)
            playAudioPrompts([url], label: label, volume: 0.8)
        } catch {
            LogManager.shared.warning("QA 测试音播放失败 | 场景: \(label), 错误: \(error.localizedDescription)")
        }
    }

    private func playAudioPrompts(
        _ urls: [URL],
        label: String,
        volume: Float = 1.0
    ) {
        var players: [AVAudioPlayer] = []

        do {
            for url in urls {
                let player = try AVAudioPlayer(contentsOf: url)
                player.volume = volume
                player.prepareToPlay()
                players.append(player)
            }

            players.forEach { $0.play() }
            qaAudioPlayers.append(contentsOf: players)
            qaAudioPlayer = players.last
        } catch {
            LogManager.shared.warning("QA 测试音播放失败 | 场景: \(label), 错误: \(error.localizedDescription)")
        }
    }

    private func writeToneFile(to url: URL) throws {
        let sampleRate = 48_000.0
        let duration = 3.0
        let frequency = 880.0
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!
        let frameCount = AVAudioFrameCount(sampleRate * duration)
        let file = try AVAudioFile(forWriting: url, settings: format.settings)

        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
            let channel = buffer.floatChannelData?[0]
        else {
            throw NSError(
                domain: "QAAutomationRunner",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "无法创建 QA 测试音频缓冲"])
        }

        buffer.frameLength = frameCount
        for index in 0..<Int(frameCount) {
            let t = Double(index) / sampleRate
            channel[index] = Float(0.35 * sin(2.0 * Double.pi * frequency * t))
        }

        try file.write(from: buffer)
    }

    /// 系统声音场景会播放测试音，必须达到可听音量；麦克风场景无人说话，
    /// 只要求不是数字静音（采集链路断开时写出的全零数据），人声由真实录音集成测试验证。
    private func audioLevelRequirement(for source: AudioSource) -> QAAudioLevelRequirement {
        source == .microphone ? .nonSilent : .audible
    }

    private func minimumRecordingBytes(for source: AudioSource) -> Int64 {
        switch source {
        case .microphone:
            return 8_000
        case .systemAudio:
            return 12_000
        case .both:
            return 12_000
        }
    }

    private func minimumRecordingDuration(expected: TimeInterval) -> TimeInterval {
        max(1.0, expected * 0.5)
    }

    private func audioFiles() -> Set<URL> {
        let directory = AppSettings.shared.recordingsPath
        let urls =
            (try? fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            )) ?? []

        return Set(
            urls.filter {
                ["m4a", "mp3"].contains($0.pathExtension.lowercased())
            }
        )
    }

    private func newRecordings(since before: Set<URL>) -> [QARecording] {
        let after = audioFiles()
        return after.subtracting(before)
            .sorted { $0.path < $1.path }
            .map { url in
                let attributes = try? fileManager.attributesOfItem(atPath: url.path)
                let bytes = attributes?[.size] as? Int64 ?? 0
                let modifiedAt = attributes?[.modificationDate] as? Date
                let metrics = audioMetrics(for: url)
                return QARecording(
                    path: url.path,
                    bytes: bytes,
                    modifiedAt: modifiedAt,
                    extensionName: url.pathExtension.lowercased(),
                    durationSeconds: metrics.durationSeconds,
                    peakAmplitude: metrics.peakAmplitude,
                    rmsAmplitude: metrics.rmsAmplitude,
                    validationError: metrics.validationError
                )
            }
    }

    private func audioMetrics(for url: URL) -> QAAudioMetrics {
        do {
            let file = try AVAudioFile(
                forReading: url,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            let format = file.processingFormat
            guard format.sampleRate > 0, format.channelCount > 0 else {
                return QAAudioMetrics(validationError: "音频格式缺少有效采样率或声道")
            }

            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_192)!
            var sampleCount = 0
            var sumSquares = 0.0
            var peak = Float.zero

            while file.framePosition < file.length {
                buffer.frameLength = 0
                try file.read(into: buffer)
                guard buffer.frameLength > 0, let channels = buffer.floatChannelData else {
                    break
                }

                for channelIndex in 0..<Int(format.channelCount) {
                    let channel = channels[channelIndex]
                    for frameIndex in 0..<Int(buffer.frameLength) {
                        let value = channel[frameIndex]
                        peak = max(peak, abs(value))
                        sumSquares += Double(value * value)
                        sampleCount += 1
                    }
                }
            }

            guard sampleCount > 0 else {
                return QAAudioMetrics(validationError: "音频可解码，但没有 PCM 样本")
            }

            return QAAudioMetrics(
                durationSeconds: Double(file.length) / format.sampleRate,
                peakAmplitude: Double(peak),
                rmsAmplitude: sqrt(sumSquares / Double(sampleCount)),
                validationError: nil
            )
        } catch {
            return QAAudioMetrics(validationError: "音频解码失败: \(error.localizedDescription)")
        }
    }

    private func waitForNewRecordings(
        since before: Set<URL>,
        extensionName: String,
        minimumBytes: Int64,
        minimumDuration: TimeInterval,
        level: QAAudioLevelRequirement,
        timeout: TimeInterval
    ) async -> [QARecording] {
        let deadline = Date().addingTimeInterval(timeout)
        var recordings = newRecordings(since: before)

        while Date() < deadline {
            if recordings.contains(where: {
                $0.extensionName == extensionName
                    && $0.isValid(
                        minimumBytes: minimumBytes,
                        minimumDuration: minimumDuration,
                        level: level
                    )
            }) {
                return recordings
            }

            await sleep(seconds: 0.5)
            recordings = newRecordings(since: before)
        }

        return recordings
    }

    @MainActor
    private func currentRecorderDetails(source: AudioSource) -> [String: String] {
        let recorder = AudioRecorderManager.shared
        return [
            "source": source.rawValue,
            "state": recorder.recordingState.qaName,
            "frames": "\(recorder.framesCounter.withLock { $0 })",
            "droppedFrames": "\(recorder.droppedFrameCount)",
            "totalFrames": "\(recorder.totalFrameCount)",
            "durationSeconds": String(format: "%.1f", recorder.recordingDuration),
        ]
    }

    private func failedStep(
        name: String,
        startedAt: Date,
        message: String,
        details: [String: String] = [:]
    ) -> QAStepResult {
        QAStepResult(
            name: name,
            status: .failed,
            startedAt: startedAt,
            finishedAt: Date(),
            message: message,
            details: details,
            recordings: []
        )
    }

    private func skippedStep(
        name: String,
        startedAt: Date,
        message: String,
        details: [String: String] = [:]
    ) -> QAStepResult {
        QAStepResult(
            name: name,
            status: .skipped,
            startedAt: startedAt,
            finishedAt: Date(),
            message: message,
            details: details,
            recordings: []
        )
    }
}

private struct QAScenario: Decodable {
    let outputPath: String?
    let recordingsPath: String
    let recordSeconds: Double?
    let pauseSeconds: Double?
    let systemSourcePath: String?
    let microphoneSourcePath: String?
    private let audibleModeCheckValue: Bool?
    private let includeSettingsValue: Bool?
    private let includeMP3Value: Bool?
    private let includeSystemAudioValue: Bool?
    private let includeMixedAudioValue: Bool?
    private let includeTimerValue: Bool?

    enum CodingKeys: String, CodingKey {
        case outputPath
        case recordingsPath
        case recordSeconds
        case pauseSeconds
        case systemSourcePath
        case microphoneSourcePath
        case audibleModeCheckValue = "audibleModeCheck"
        case includeSettingsValue = "includeSettings"
        case includeMP3Value = "includeMP3"
        case includeSystemAudioValue = "includeSystemAudio"
        case includeMixedAudioValue = "includeMixedAudio"
        case includeTimerValue = "includeTimer"
    }

    var recordingsURL: URL {
        URL(fileURLWithPath: recordingsPath, isDirectory: true).standardizedFileURL
    }

    var recordDuration: TimeInterval {
        max(2.0, recordSeconds ?? 4.0)
    }

    var pauseDuration: TimeInterval {
        max(1.0, pauseSeconds ?? 1.0)
    }

    var audibleModeCheck: Bool {
        audibleModeCheckValue ?? false
    }

    var requiredSystemSourceURL: URL {
        URL(fileURLWithPath: systemSourcePath ?? "").standardizedFileURL
    }

    var requiredMicrophoneSourceURL: URL {
        URL(fileURLWithPath: microphoneSourcePath ?? "").standardizedFileURL
    }

    var includeSettings: Bool {
        includeSettingsValue ?? true
    }

    var includeMP3: Bool {
        includeMP3Value ?? true
    }

    var includeSystemAudio: Bool {
        includeSystemAudioValue ?? true
    }

    var includeMixedAudio: Bool {
        includeMixedAudioValue ?? true
    }

    var includeTimer: Bool {
        includeTimerValue ?? true
    }

    func outputURL(defaultBaseURL: URL) -> URL {
        if let outputPath {
            return URL(fileURLWithPath: outputPath).standardizedFileURL
        }
        return defaultBaseURL.appendingPathComponent("qa-result.json")
    }
}

private struct QASettingsSnapshot {
    let recordingsPath: URL
    let maxDurationHours: Int
    let maxDurationMinutes: Int
    let audioSource: AudioSource
    let outputFormat: OutputFormat
    let openFolderAfterRecording: Bool
    let dimIconWhenIdle: Bool
    let showDurationWhenRecording: Bool
    let iconStyle: IconStyle
    let selectedDeviceID: String
    let timerActionType: TimerActionType
    let timerReminderMinutes: Int
    let preventSleepDuringRecording: Bool
    let preventSleepWithSchedule: Bool
    let timerTasksData: Data?
    let recordingInProgress: Bool
    let recordingFilePath: String?
    let recordingStartTime: Double?

    @MainActor
    static func capture() -> QASettingsSnapshot {
        let settings = AppSettings.shared
        let defaults = UserDefaults.standard
        return QASettingsSnapshot(
            recordingsPath: settings.recordingsPath,
            maxDurationHours: settings.maxDurationHours,
            maxDurationMinutes: settings.maxDurationMinutes,
            audioSource: settings.audioSource,
            outputFormat: settings.outputFormat,
            openFolderAfterRecording: settings.openFolderAfterRecording,
            dimIconWhenIdle: settings.dimIconWhenIdle,
            showDurationWhenRecording: settings.showDurationWhenRecording,
            iconStyle: settings.iconStyle,
            selectedDeviceID: settings.selectedDeviceID,
            timerActionType: settings.timerActionType,
            timerReminderMinutes: settings.timerReminderMinutes,
            preventSleepDuringRecording: settings.preventSleepDuringRecording,
            preventSleepWithSchedule: settings.preventSleepWithSchedule,
            timerTasksData: defaults.data(forKey: "timerTasks"),
            recordingInProgress: defaults.bool(forKey: "recording_in_progress"),
            recordingFilePath: defaults.string(forKey: "recording_file_path"),
            recordingStartTime: defaults.object(forKey: "recording_start_time") as? Double
        )
    }

    @MainActor
    func restore() {
        let settings = AppSettings.shared
        settings.recordingsPath = recordingsPath
        settings.maxDurationHours = maxDurationHours
        settings.maxDurationMinutes = maxDurationMinutes
        settings.audioSource = audioSource
        settings.outputFormat = outputFormat
        settings.openFolderAfterRecording = openFolderAfterRecording
        settings.dimIconWhenIdle = dimIconWhenIdle
        settings.showDurationWhenRecording = showDurationWhenRecording
        settings.iconStyle = iconStyle
        settings.selectedDeviceID = selectedDeviceID
        settings.timerActionType = timerActionType
        settings.timerReminderMinutes = timerReminderMinutes
        settings.preventSleepDuringRecording = preventSleepDuringRecording
        settings.preventSleepWithSchedule = preventSleepWithSchedule

        let defaults = UserDefaults.standard
        if let timerTasksData {
            defaults.set(timerTasksData, forKey: "timerTasks")
        } else {
            defaults.removeObject(forKey: "timerTasks")
        }

        defaults.set(recordingInProgress, forKey: "recording_in_progress")
        if let recordingFilePath {
            defaults.set(recordingFilePath, forKey: "recording_file_path")
        } else {
            defaults.removeObject(forKey: "recording_file_path")
        }
        if let recordingStartTime {
            defaults.set(recordingStartTime, forKey: "recording_start_time")
        } else {
            defaults.removeObject(forKey: "recording_start_time")
        }
        defaults.synchronize()
    }
}

private struct QAReport: Codable {
    var scenarioPath: String
    var appVersion: String
    var buildVersion: String
    var bundleIdentifier: String
    var macOS: String
    var startedAt: Date
    var finishedAt: Date?
    var recordingsPath: String?
    var steps: [QAStepResult]
    var summary: QASummary

    static func bootstrap(scenarioURL: String) -> QAReport {
        let bundle = Bundle.main
        return QAReport(
            scenarioPath: scenarioURL,
            appVersion: bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown",
            buildVersion: bundle.infoDictionary?["CFBundleVersion"] as? String ?? "unknown",
            bundleIdentifier: bundle.bundleIdentifier ?? "unknown",
            macOS: ProcessInfo.processInfo.operatingSystemVersionString,
            startedAt: Date(),
            finishedAt: nil,
            recordingsPath: nil,
            steps: [],
            summary: QASummary(total: 0, passed: 0, failed: 0, skipped: 0)
        )
    }
}

private struct QASummary: Codable {
    var total: Int
    var passed: Int
    var failed: Int
    var skipped: Int

    init(total: Int, passed: Int, failed: Int, skipped: Int) {
        self.total = total
        self.passed = passed
        self.failed = failed
        self.skipped = skipped
    }

    init(steps: [QAStepResult]) {
        total = steps.count
        passed = steps.filter { $0.status == .passed }.count
        failed = steps.filter { $0.status == .failed }.count
        skipped = steps.filter { $0.status == .skipped }.count
    }
}

private struct QAStepResult: Codable {
    var name: String
    var status: QAStepStatus
    var startedAt: Date
    var finishedAt: Date
    var message: String
    var details: [String: String]
    var recordings: [QARecording]
}

private enum QAStepStatus: String, Codable {
    case passed
    case failed
    case skipped
}

private struct QARecording: Codable {
    var path: String
    var bytes: Int64
    var modifiedAt: Date?
    var extensionName: String
    var durationSeconds: Double?
    var peakAmplitude: Double?
    var rmsAmplitude: Double?
    var validationError: String?

    func isValid(
        minimumBytes: Int64,
        minimumDuration: TimeInterval,
        level: QAAudioLevelRequirement = .audible
    ) -> Bool {
        guard validationError == nil,
            bytes >= minimumBytes,
            let durationSeconds,
            durationSeconds >= minimumDuration,
            let peakAmplitude,
            peakAmplitude >= level.minimumPeak,
            let rmsAmplitude,
            rmsAmplitude >= level.minimumRMS
        else {
            return false
        }
        return true
    }
}

private struct QAAudioMetrics {
    var durationSeconds: Double? = nil
    var peakAmplitude: Double? = nil
    var rmsAmplitude: Double? = nil
    var validationError: String? = nil
}

private extension RecordingState {
    var qaName: String {
        switch self {
        case .idle: return "idle"
        case .starting: return "starting"
        case .recording: return "recording"
        case .paused: return "paused"
        case .stopping: return "stopping"
        }
    }
}

#endif

/// QA 录音的音量门槛。与 scripts/validate_qa_result.py、scripts/qa_artifact_check.sh 保持一致。
enum QAAudioLevelRequirement {
    /// 播放测试音或真人说话，必须可听（约 -60 dBFS 以上）。
    case audible
    /// 只排除数字静音（约 -86 dBFS 以下），任何真实麦克风的底噪都能通过。
    case nonSilent

    var minimumPeak: Double {
        switch self {
        case .audible: return 0.001
        case .nonSilent: return 0.00005
        }
    }

    var minimumRMS: Double {
        switch self {
        case .audible: return 0.0001
        case .nonSilent: return 0.000005
        }
    }
}
