//
//  AudioRecorderManagerUI.swift
//  会议录音 Pro - 用户交互层
//
//  职责范围：
//  - 6 种 NSAlert 弹窗（权限、磁盘、目录、引擎、限时、错误）
//  - 磁盘空间检查
//  - 目录写入权限检查
//  - 录音中断的统一处理 + 用户提醒
//  - 时间格式化（时长展示）
//

import AVFoundation
import AppKit
import Foundation

extension AudioRecorderManager {

    // MARK: - 磁盘 & 权限检查

    func checkDiskSpace(at url: URL) -> Bool {
        do {
            let values = try url.resourceValues(forKeys: [
                .volumeAvailableCapacityForImportantUsageKey
            ])
            if let space = values.volumeAvailableCapacityForImportantUsage {
                let spaceMB = Double(space) / (1024 * 1024)
                let isEnough = space >= minimumDiskSpace
                if !isEnough {
                    LogManager.shared.warning(
                        "磁盘空间不足 | 可用: \(String(format: "%.1f", spaceMB))MB, 最小要求: \(minimumDiskSpaceText)")
                }
                return isEnough
            }
        } catch {
            LogManager.shared.warning("磁盘空间检查失败 | 错误: \(error.localizedDescription)")
            return true
        }
        return true
    }

    var minimumDiskSpaceText: String {
        let mb = Double(minimumDiskSpace) / (1024 * 1024)
        if mb >= 1024 {
            return String(format: "%.1fGB", mb / 1024)
        }
        return "\(Int(ceil(mb)))MB"
    }

    /// 检查目录是否可写（公开方法，用于启动时预检）
    func checkDirectoryWritable(at url: URL) -> Bool {
        let path = url.path
        if FileManager.default.fileExists(atPath: path) {
            return FileManager.default.isWritableFile(atPath: path)
        }
        return FileManager.default.isWritableFile(atPath: url.deletingLastPathComponent().path)
    }

    /// 检查录音目录权限（供应用启动时调用）
    /// - Returns: true 如果目录可写，false 如果不可写（会弹出提示）
    func checkRecordingDirectoryPermission() -> Bool {
        let recordingsPath = AppSettings.shared.recordingsPath
        if !checkDirectoryWritable(at: recordingsPath) {
            showDirectoryPermissionAlert()
            return false
        }
        return true
    }

    func checkTimeWarning() {
        // 已根据用户需求移除提前预警逻辑
    }

    // MARK: - UI Alerts

    func showRecordingLimitReachedAlert(duration: TimeInterval) {
        // 【关键修复】使用非阻塞式通知，避免阻塞主线程，确保后续定时任务能正常触发
        DispatchQueue.main.async { [weak self] in
            self?.notificationController.showRecordingCompletedNotification(duration: duration)
        }
    }

    func showTimeWarningNotification() {
        // 已根据用户需求移除提前预警弹窗
    }

    func showMicrophonePermissionAlert() {
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = "麦克风访问受限"
            alert.informativeText =
                "检测到由于重新构建或签名变更，系统可能未能正确识别本应用的权限。\n\n解决办法：\n1. 请在“系统设置 - 隐私与安全性 - 麦克风”中，手动将“会议录音 Pro”的开关先关闭再重新开启。\n2. 若列表中没有本应用，请在终端执行 'tccutil reset Microphone com.meetingrecorderpro.app' 后重新运行。"
            alert.alertStyle = .warning
            alert.addButton(withTitle: "打开设置")
            alert.addButton(withTitle: "我知道了")
            if alert.runModal() == .alertFirstButtonReturn {
                if let url = URL(
                    string:
                        "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
                ) {
                    NSWorkspace.shared.open(url)
                }
            }
        }
    }

    func showDiskSpaceAlert() {
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = "磁盘空间不足"
            alert.informativeText = "请至少保留 \(self.minimumDiskSpaceText) 可用空间。"
            alert.alertStyle = .critical
            alert.addButton(withTitle: "确定")
            alert.runModal()
        }
    }

    func showDirectoryPermissionAlert() {
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = "目录权限不足"
            alert.informativeText = "当前录音目录不可写，请在设置中更换或修改权限。"
            alert.alertStyle = .critical
            alert.addButton(withTitle: "打开设置")
            alert.addButton(withTitle: "取消")
            if alert.runModal() == .alertFirstButtonReturn {
                NotificationCenter.default.post(name: .openSettingsWindow, object: nil)
            }
        }
    }

    /// 录音没有开始时用右上角非阻塞通知告知原因，不用模态框卡住主线程。
    func showRecordingStartFailedNotification(message: String) {
        DispatchQueue.main.async { [weak self] in
            self?.notificationController.showRecordingStartFailedNotification(message: message)
        }
    }

    func showRecordingSaveFailedAlert(message: String) {
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = "录音文件保存失败"
            alert.informativeText = message
            alert.alertStyle = .critical
            alert.addButton(withTitle: "知道了")
            alert.runModal()
        }
    }

    func showMP3ConversionFailedAlert(m4aURL: URL) {
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = "MP3 转换失败"
            alert.informativeText =
                "录音没有丢失，已保留为可播放的 M4A 文件：\n\(m4aURL.lastPathComponent)"
            alert.alertStyle = .warning
            alert.addButton(withTitle: "知道了")
            alert.runModal()
        }
    }

    func showAudioEngineResumeFailedAlert() {
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = "继续录音失败"
            alert.informativeText = "音频引擎无法恢复。请停止当前录音并重新开始。"
            alert.alertStyle = .warning
            alert.addButton(withTitle: "知道了")
            alert.runModal()
        }
    }

    // MARK: - 录音中断处理

    /// 统一的录音中断处理。
    /// - 采集侧中断（设备变化、断流、系统声音异常）：文件不关闭，重建采集后在同一个文件里继续，
    ///   中间空档补静音。
    /// - 磁盘不足、写入失败：文件已无法继续写入，保存后自动开始新一段录音。
    /// 用户主动停止（含到达时长上限）不经过这里。
    /// - Parameter reason: 中断原因
    func handleRecordingInterruption(reason: RecordingInterruptionReason) {
        // 正在停止说明用户已经主动结束，这时的设备或引擎变化不需要处理。
        guard recordingState == .recording || recordingState == .paused else {
            LogManager.shared.info("非录音状态，忽略中断处理 | 当前状态: \(recordingState)")
            return
        }

        guard reason.canContinueInSameFile else {
            // 文件写不下去时，正在进行的采集重连已没有意义。
            cancelCaptureReconnection()
            guard !isHandlingInterruption else {
                LogManager.shared.warning("中断处理正在进行中，忽略重复调用")
                return
            }
            isHandlingInterruption = true
            LogManager.shared.error(
                "录音中断 | 原因: \(reason.localizedDescription) | 保存后将自动开始新一段录音")
            saveInterruptedRecording { [weak self] in
                guard let self = self else { return }
                self.isHandlingInterruption = false
                self.scheduleAutomaticRestart(after: reason, attempt: 1)
            }
            return
        }

        // 防止重复处理：重连期间的设备回调由重连流程在重建时统一吸收。
        guard !isHandlingInterruption, !captureRebuildPendingOnResume else {
            LogManager.shared.warning("中断处理正在进行中，忽略重复调用")
            return
        }

        if recordingState == .paused {
            // 暂停时不替用户恢复录音：先释放失效的采集链路，继续时再重建。
            LogManager.shared.warning(
                "录音中断 | 原因: \(reason.localizedDescription) | 当前已暂停，继续录音时在同一文件内恢复采集")
            captureRebuildPendingOnResume = true
            captureReconnectionReason = reason
            tearDownCaptureForReconnection()
            return
        }

        isHandlingInterruption = true
        LogManager.shared.error(
            "录音中断 | 原因: \(reason.localizedDescription) | 文件保持打开，将在同一文件内恢复采集")
        beginCaptureReconnection(reason: reason)
    }

    // MARK: - 中断后在同一文件内重连采集

    /// 采集配置的异步步骤（系统声音授权、启动采集）用它确认自己没有过期：
    /// 录音启动期和中断后重连期共用同一个代次。
    func isCaptureSetupCurrent(_ generation: Int) -> Bool {
        guard recordingStartupGeneration == generation else { return false }
        return recordingState == .starting
            || (recordingState == .recording && isReconnectingCapture)
    }

    /// 拆除当前采集链路但保留文件写入器。系统声音采集流一并停止，重连时重新建立。
    func tearDownCaptureForReconnection() {
        prepareAudioEngineForNewRecording()
        if #available(macOS 13.0, *) {
            let stream = systemAudioStream
            systemAudioStream = nil
            systemAudioOutput = nil
            Task {
                try? await stream?.stopCapture()
            }
        }
    }

    /// - Parameter firstDelay: 第一次尝试前的等待时间；不传时按自动重试策略。
    ///   暂停后继续时设备早已稳定，传 0 立即重建。
    func beginCaptureReconnection(
        reason: RecordingInterruptionReason,
        firstDelay: TimeInterval? = nil
    ) {
        isReconnectingCapture = true
        captureReconnectionReason = reason
        captureReconnectionStartedAt = ProcessInfo.processInfo.systemUptime
        // 先关门禁再拆链路：此后 tap 不再推进帧计数，补静音的起点才是确定的。
        captureReconnectionGate.withLock { $0 = true }
        engineConfigurationEvaluationWorkItem?.cancel()
        engineConfigurationEvaluationWorkItem = nil
        engineConfigurationEvaluationGeneration += 1

        tearDownCaptureForReconnection()
        scheduleCaptureReconnection(reason: reason, attempt: 1, delayOverride: firstDelay)
    }

    private func scheduleCaptureReconnection(
        reason: RecordingInterruptionReason,
        attempt: Int,
        delayOverride: TimeInterval? = nil
    ) {
        captureReconnectionWorkItem?.cancel()
        recordingStartupGeneration += 1
        let generation = recordingStartupGeneration

        guard let policyDelay = RecordingAutomaticRestartPolicy.delay(forAttempt: attempt) else {
            failCaptureReconnection(reason: reason)
            return
        }
        let delay = delayOverride ?? policyDelay

        LogManager.shared.info(
            "将在 \(String(format: "%.0f", delay)) 秒后重建采集链路 | 第 \(attempt) 次尝试")
        let workItem = DispatchWorkItem { [weak self] in
            guard let self = self, self.isCaptureSetupCurrent(generation) else { return }
            self.captureReconnectionWorkItem = nil
            Task { @MainActor in
                await self.attemptCaptureReconnection(
                    reason: reason, attempt: attempt, generation: generation)
            }
        }
        captureReconnectionWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    @MainActor
    private func attemptCaptureReconnection(
        reason: RecordingInterruptionReason,
        attempt: Int,
        generation: Int
    ) async {
        guard isCaptureSetupCurrent(generation) else { return }

        startupObservedFrameCount.withLock { $0 = 0 }
        capturedMicrophoneFrameCount.withLock { $0 = 0 }
        let systemAudioFramesBefore = capturedSystemAudioFrameCount.withLock { $0 }

        do {
            switch currentAudioSource {
            case .microphone:
                try setupMicrophoneOnlyRecording()
            case .systemAudio:
                try await setupSystemAudioOnlyRecording(startupGeneration: generation)
            case .both:
                try await setupMixedRecording(startupGeneration: generation)
            }
            guard isCaptureSetupCurrent(generation) else { return }
            try audioEngine.start()
        } catch {
            guard isCaptureSetupCurrent(generation) else {
                LogManager.shared.info("忽略已取消的采集重连任务")
                return
            }
            LogManager.shared.warning(
                "重建采集链路失败 | 第 \(attempt) 次尝试, 错误: \(error.localizedDescription)")
            tearDownCaptureForReconnection()
            scheduleCaptureReconnection(reason: reason, attempt: attempt + 1)
            return
        }

        verifyCaptureReconnection(
            reason: reason,
            attempt: attempt,
            generation: generation,
            systemAudioFramesBefore: systemAudioFramesBefore,
            startedAt: ProcessInfo.processInfo.systemUptime
        )
    }

    /// 新链路必须真的在出帧才算恢复：引擎在运行、输入格式稳定、各路输入都有新增帧。
    private func verifyCaptureReconnection(
        reason: RecordingInterruptionReason,
        attempt: Int,
        generation: Int,
        systemAudioFramesBefore: Int64,
        startedAt: TimeInterval
    ) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self = self, self.isCaptureSetupCurrent(generation) else { return }

            let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
            let renderedFrames = self.startupObservedFrameCount.withLock { $0 }
            let microphoneReady = self.microphoneCaptureSession == nil
                || self.capturedMicrophoneFrameCount.withLock { $0 } > 0
            let systemAudioReady = self.currentAudioSource == .microphone
                || self.capturedSystemAudioFrameCount.withLock { $0 } > systemAudioFramesBefore
            let inputIsStable = self.currentAudioSource == .systemAudio
                || self.isRecordingStartupInputConfigurationStable()

            let action = RecordingStartupStabilityPolicy.action(
                engineIsRunning: self.audioEngine.isRunning,
                inputConfigurationIsStable: inputIsStable,
                hasObservedAudioFrames: renderedFrames > 0 && microphoneReady && systemAudioReady,
                minimumObservationReached: elapsed >= 0.6,
                deadlineReached: elapsed >= self.maximumStartupStabilizationDuration
            )

            switch action {
            case .finalize:
                self.completeCaptureReconnection(reason: reason, attempt: attempt)
            case .wait:
                self.verifyCaptureReconnection(
                    reason: reason,
                    attempt: attempt,
                    generation: generation,
                    systemAudioFramesBefore: systemAudioFramesBefore,
                    startedAt: startedAt
                )
            case .rebuild, .fail:
                LogManager.shared.warning(
                    "重建后的采集链路没有稳定出帧 | 第 \(attempt) 次尝试, 引擎运行: \(self.audioEngine.isRunning), 输入稳定: \(inputIsStable), 混音帧: \(renderedFrames), 麦克风就绪: \(microphoneReady), 系统声音就绪: \(systemAudioReady)")
                self.tearDownCaptureForReconnection()
                self.scheduleCaptureReconnection(reason: reason, attempt: attempt + 1)
            }
        }
    }

    private func completeCaptureReconnection(reason: RecordingInterruptionReason, attempt: Int) {
        let now = ProcessInfo.processInfo.systemUptime
        let gapDuration = now - (captureReconnectionStartedAt ?? now)
        let recordedDuration = accumulatedDuration
            + (currentSegmentStartTime.map { Date().timeIntervalSince($0) } ?? 0)
        let sampleRate = recordingFormat.sampleRate

        // 在门禁锁内排入静音、拨好帧计数并重新开放写入：
        // tap 线程取时间戳也要过这把锁，所以新音频一定排在静音之后。
        let silenceFrames = captureReconnectionGate.withLockUnchecked { reconnecting -> Int64 in
            let writtenFrames = enqueuedEndFrame.withLock { $0 }
            let frames = RecordingCaptureReconnectionPolicy.silenceFrameCount(
                writtenFrames: writtenFrames,
                gapDuration: gapDuration,
                recordedDuration: recordedDuration,
                sampleRate: sampleRate
            )
            enqueueSilenceToWriter(startFrame: writtenFrames, frameCount: frames)
            let nextFrame = writtenFrames + frames
            enqueuedEndFrame.withLock { $0 = nextFrame }
            framesCounter.withLock { $0 = nextFrame }
            setAcceptingAudioBuffers(true)
            reconnecting = false
            return frames
        }

        isReconnectingCapture = false
        captureReconnectionStartedAt = nil
        captureReconnectionReason = nil
        isHandlingInterruption = false
        engineConfigurationRecoveryAttempts = 0
        captureRecordingInputDeviceSnapshot()
        resetRecordingStartupStabilityState()
        resetAudioCaptureProgress()

        let silenceSeconds = Double(silenceFrames) / sampleRate
        LogManager.shared.info(
            "采集已恢复，录音在同一文件继续 | 原因: \(reason.localizedDescription), 中断时长: \(String(format: "%.1f", gapDuration))s, 补静音: \(String(format: "%.2f", silenceSeconds))s, 第 \(attempt) 次尝试")
        notificationController.showRecordingReconnectedNotification(
            reason: reason.localizedDescription,
            silenceSeconds: silenceSeconds,
            onStop: { [weak self] in
                LogManager.shared.info("用户在录音恢复提示中选择停止录音")
                self?.stopRecording()
            }
        )
    }

    /// 多次重连都失败：保存已经录到的内容，提示用户手动重新开始。
    private func failCaptureReconnection(reason: RecordingInterruptionReason) {
        LogManager.shared.error(
            "采集重连多次失败，保存已录内容并等待用户手动重新开始 | 原因: \(reason.localizedDescription)")
        captureReconnectionWorkItem?.cancel()
        captureReconnectionWorkItem = nil
        isReconnectingCapture = false
        captureReconnectionGate.withLock { $0 = false }
        captureReconnectionStartedAt = nil
        captureReconnectionReason = nil
        // 文件名里的时长按实际写入的内容计算，不含重连失败期间的空等。
        recordingDuration =
            Double(enqueuedEndFrame.withLock { $0 }) / recordingFormat.sampleRate

        saveInterruptedRecording { [weak self] in
            guard let self = self else { return }
            self.isHandlingInterruption = false
            self.showRecordingInterruptionAlert(reason: reason)
        }
    }

    /// 用户停止、暂停或退出保存时调用，让进行中或挂起的采集重连失效。
    func cancelCaptureReconnection() {
        let wasReconnecting = isReconnectingCapture
        captureReconnectionWorkItem?.cancel()
        captureReconnectionWorkItem = nil
        isReconnectingCapture = false
        captureReconnectionGate.withLock { $0 = false }
        captureReconnectionStartedAt = nil
        captureReconnectionReason = nil
        captureRebuildPendingOnResume = false
        guard wasReconnecting else { return }
        recordingStartupGeneration += 1
        isHandlingInterruption = false
        LogManager.shared.info("采集重连已取消 | 当前状态: \(recordingState)")
    }

    /// 中断保存完成后按策略延迟重启录音。设备路由刚变化时立即启动容易再次失败，
    /// 所以先等待，再逐次拉长间隔；用尽次数后回退为需要用户点击的中断提示。
    func scheduleAutomaticRestart(after reason: RecordingInterruptionReason, attempt: Int) {
        pendingAutomaticRestartWorkItem?.cancel()
        automaticRestartGeneration += 1
        let generation = automaticRestartGeneration

        guard let delay = RecordingAutomaticRestartPolicy.delay(forAttempt: attempt) else {
            LogManager.shared.error(
                "自动续录多次失败，等待用户手动重新开始 | 原因: \(reason.localizedDescription)")
            showRecordingInterruptionAlert(reason: reason)
            return
        }

        LogManager.shared.info(
            "将在 \(Int(delay)) 秒后自动开始新一段录音 | 第 \(attempt) 次尝试")
        let workItem = DispatchWorkItem { [weak self] in
            guard let self = self, self.automaticRestartGeneration == generation else { return }
            self.pendingAutomaticRestartWorkItem = nil

            guard self.recordingState == .idle, !self.isRecoveringInterruptedRecording else {
                LogManager.shared.info(
                    "自动续录已取消，录音状态已被其他操作改变 | 当前状态: \(self.recordingState)")
                return
            }
            guard self.startRecording() else {
                LogManager.shared.warning("自动续录启动请求被拒绝 | 第 \(attempt) 次尝试")
                self.scheduleAutomaticRestart(after: reason, attempt: attempt + 1)
                return
            }
            self.confirmAutomaticRestart(
                after: reason,
                attempt: attempt,
                generation: generation,
                remainingAttempts: TimerRecordingStartConfirmationPolicy.maxAttempts
            )
        }
        pendingAutomaticRestartWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    /// 启动是异步的（权限、系统声音、稳定门禁），只有真正进入 recording 才算续录成功。
    private func confirmAutomaticRestart(
        after reason: RecordingInterruptionReason,
        attempt: Int,
        generation: Int,
        remainingAttempts: Int
    ) {
        DispatchQueue.main.asyncAfter(
            deadline: .now() + TimerRecordingStartConfirmationPolicy.retryInterval
        ) { [weak self] in
            guard let self = self, self.automaticRestartGeneration == generation else { return }

            let observation: TimerRecordingStartObservation
            switch self.recordingState {
            case .idle: observation = .idle
            case .starting: observation = .starting
            case .recording, .paused, .stopping: observation = .recording
            }

            switch TimerRecordingStartConfirmationPolicy.decision(
                for: observation, remainingAttempts: remainingAttempts
            ) {
            case .confirmed:
                LogManager.shared.info("中断后已自动开始新一段录音 | 原因: \(reason.localizedDescription)")
                self.notificationController.showRecordingRestartedNotification(
                    reason: reason.localizedDescription,
                    onStop: { [weak self] in
                        LogManager.shared.info("用户在自动续录提示中选择停止录音")
                        self?.stopRecording()
                    }
                )
            case .wait:
                self.confirmAutomaticRestart(
                    after: reason,
                    attempt: attempt,
                    generation: generation,
                    remainingAttempts: remainingAttempts - 1
                )
            case .failed:
                LogManager.shared.warning("自动续录未能进入录音状态 | 第 \(attempt) 次尝试")
                self.scheduleAutomaticRestart(after: reason, attempt: attempt + 1)
            }
        }
    }

    /// 退出应用或用户主动保存时调用，让仍在等待的自动续录失效。
    func cancelPendingAutomaticRestart() {
        automaticRestartGeneration += 1
        pendingAutomaticRestartWorkItem?.cancel()
        pendingAutomaticRestartWorkItem = nil
    }

    /// 自动续录或采集重连用尽次数后，显示需要用户点击的中断提示
    /// - Parameter reason: 中断原因
    func showRecordingInterruptionAlert(reason: RecordingInterruptionReason) {
        // 非阻塞式通知，避免阻塞主线程，确保后续定时任务能正常触发
        notificationController.showRecordingInterruptedNotification(
            reason: reason.localizedDescription,
            onRestart: { [weak self] in
                guard let self = self else { return }
                LogManager.shared.info("用户选择重新开始录音")
                // 再次确认状态已重置
                if self.recordingState == .idle {
                    self.startRecording()
                } else {
                    LogManager.shared.warning(
                        "状态未完全重置，无法重新录音 | 当前状态: \(self.recordingState)"
                    )
                }
            }
        )
    }

    // MARK: - 时长格式化

    func formatDuration(_ duration: TimeInterval) -> String {
        let mins = Int(duration) / 60
        let secs = Int(duration) % 60
        return String(format: "%02d:%02d", mins, secs)
    }
}
