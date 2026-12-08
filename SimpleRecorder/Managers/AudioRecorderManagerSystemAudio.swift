//
//  AudioRecorderManagerSystemAudio.swift
//  会议录音 Pro - 系统音频采集
//
//  职责范围：
//  - 仅系统音 / 麦克风+系统音混合 录音通路搭建
//  - Core Audio 进程 tap 的创建、启动与销毁（SystemAudioTapCapture）
//  - 系统音采样格式转换（tap 原始数据 → 48 kHz 单声道 AVAudioPCMBuffer）
//  - 弹性缓冲队列（对抗系统音和麦克风的时钟漂移）
//

import AVFoundation
import AppKit
import CoreAudio
import CoreMedia
import Foundation
import os

extension AudioRecorderManager {

    // MARK: - 仅系统音频录音配置
    @MainActor
    func setupSystemAudioOnlyRecording(startupGeneration: Int) async throws {
        setupRecordingMixer()
        try await startSystemAudioCapture(startupGeneration: startupGeneration)

        // 仅系统录音：设置增益为 1.0，并开启弹性缓冲以对抗时钟抖动
        isSystemAudioBuffering = true

        systemAudioSourceNode = AVAudioSourceNode(format: recordingFormat) {
            [weak self] _, _, frameCount, audioBufferList -> OSStatus in
            guard let self = self else { return noErr }
            return self.fillSystemAudioBuffer(audioBufferList, frameCount: frameCount)
        }

        if let sourceNode = systemAudioSourceNode {
            audioEngine.attach(sourceNode)
            audioEngine.connect(sourceNode, to: recordingMixer, format: recordingFormat)
            sourceNode.volume = 1.0
        }

        installRecordingTap()
    }

    // MARK: - 混合录音配置（麦克风 + 系统音频）
    @MainActor
    func setupMixedRecording(
        startupGeneration: Int,
        reuseSystemAudioCapture: Bool = false
    ) async throws {
        // 1. 手动选择的麦克风、替代麦克风或蓝牙输出时，使用独立采集链路；
        // 其余情况由 AVAudioEngine 输入节点采集系统默认输入。
        resolveRecordingInputDevice()
        let useIndependentMicrophoneCapture = shouldUseIndependentMicrophoneCapture()
        setupRecordingMixer()

        // 2. 混合录制：开启弹性缓冲以对齐异构时钟
        isSystemAudioBuffering = true

        // 3. 麦克风 -> Bus 0。麦克风保持 1.0，避免系统音存在时人声过轻。
        if useIndependentMicrophoneCapture {
            try setupIndependentMicrophoneCapture(toBus: 0)
        } else {
            let inputNode = audioEngine.inputNode
            let micFormat = inputNode.outputFormat(forBus: 0)
            guard micFormat.sampleRate > 0, micFormat.channelCount > 0 else {
                throw NSError(
                    domain: "AudioRecorder", code: -3,
                    userInfo: [NSLocalizedDescriptionKey: "当前麦克风输出格式不可用"])
            }
            LogManager.shared.info(
                "混合录音麦克风输出格式 | 采样率: \(micFormat.sampleRate)Hz, 声道: \(micFormat.channelCount)ch")
            captureRecordingStartupInputConfiguration(micFormat)
            audioEngine.connect(
                inputNode, to: recordingMixer, fromBus: 0, toBus: 0, format: micFormat)
            inputNode.volume = 1.0
            // 只读电平，用于静音告警。format 传 nil 让 tap 跟随节点自身格式，
            // 不与硬件格式协商冲突。清理路径已统一移除输入节点上的 tap。
            inputNode.installTap(onBus: 0, bufferSize: 4096, format: nil) {
                [weak self] buffer, _ in
                guard let self = self, self.isRecording, buffer.frameLength > 0 else { return }
                self.noteMonitoredAudioPeak(of: buffer)
            }
        }

        // 4. 启动系统音频采集。如果只是启动期重建 AVAudioEngine，
        // 复用已在运行的系统音频采集，避免不必要的停止和重建。
        if reuseSystemAudioCapture {
            guard systemAudioCapture != nil else {
                throw NSError(
                    domain: "AudioRecorder", code: -4,
                    userInfo: [NSLocalizedDescriptionKey: "无法复用系统音频采集链路"])
            }
            LogManager.shared.info("启动期重建混音引擎，复用已运行的系统音频采集")
        } else {
            try await startSystemAudioCapture(startupGeneration: startupGeneration)
        }

        // 5. 将系统音频包装为 SourceNode 接入混音器 Bus 1
        systemAudioSourceNode = AVAudioSourceNode(format: recordingFormat) {
            [weak self] _, _, frameCount, audioBufferList -> OSStatus in
            guard let self = self else { return noErr }
            return self.fillSystemAudioBuffer(audioBufferList, frameCount: frameCount)
        }

        if let sourceNode = systemAudioSourceNode {
            audioEngine.attach(sourceNode)
            audioEngine.connect(
                sourceNode, to: recordingMixer, fromBus: 0, toBus: 1, format: recordingFormat)
            // 6. 系统音也设为 0.7 增益，在轻量缓冲策略下 0.7 已足够安全
            sourceNode.volume = 0.7
            print("🎸 混合链路定向加固：Mic(v1.0), Sys(v0.7), 轻量弹性缓冲已开启")
        }

        installRecordingTap()
    }

    // MARK: - 系统音频采集启动
    @MainActor
    func startSystemAudioCapture(startupGeneration: Int) async throws {
        guard isCaptureSetupCurrent(startupGeneration) else { throw CancellationError() }

        let captureGeneration = nextSystemAudioCaptureGeneration()
        // 正常录音排除自己的音频，避免回声。QA 模式下需要捕获 runner 播放的测试音。
        #if QA_AUTOMATION
            let excludesOwnProcess = !QAAutomationRunner.isActive
        #else
            let excludesOwnProcess = true
        #endif

        let capture = SystemAudioTapCapture(
            queue: systemAudioSampleQueue,
            excludesOwnProcess: excludesOwnProcess
        ) { [weak self] bufferList, format in
            self?.handleSystemAudioTapBuffer(
                bufferList, format: format, captureGeneration: captureGeneration)
        }

        // 首次使用时系统会弹出「系统音频录制」授权框，用户做出选择前启动调用不返回，
        // 所以放到后台线程并限时等待。
        let statusBeforeStart = SystemAudioPermission.status
        let startedAt = ProcessInfo.processInfo.systemUptime
        try await capture.startInBackground(
            timeout: SystemAudioTapCapture.authorizationWaitTimeout)
        LogManager.shared.info(
            String(
                format: "系统音频采集启动调用返回 | 耗时: %.2fs, 启动前授权: %@, 启动后授权: %@",
                ProcessInfo.processInfo.systemUptime - startedAt,
                String(describing: statusBeforeStart),
                String(describing: SystemAudioPermission.status)))

        guard isCaptureSetupCurrent(startupGeneration) else {
            capture.stopInBackground()
            throw CancellationError()
        }

        // 被拒绝时所有调用都返回成功，只是数据全零，必须另行确认授权状态。
        if let status = SystemAudioPermission.status, status != .granted {
            capture.stopInBackground()
            throw SystemAudioTapCapture.CaptureError.notAuthorized
        }

        // 所有 await 和代次校验完成后再发布到全局状态，防止已取消的旧 Task
        // 覆盖新会话的采集对象。
        systemAudioCapture = capture
        LogManager.shared.info(
            "系统音频采集已启动 | 格式: \(capture.formatDescription), 排除本进程: \(excludesOwnProcess)")
    }

    /// 停止并释放当前的系统音频采集。销毁聚合设备会等待音频线程，放到后台执行。
    func stopSystemAudioCapture() {
        let capture = systemAudioCapture
        systemAudioCapture = nil
        capture?.stopInBackground()
    }

    // MARK: - 系统音频缓存重置

    func resetSystemAudioStateForResume() {
        performOnSystemAudioSampleQueueSynchronously {
            systemAudioQueueLock.lock()
            for buffer in systemAudioBufferQueue {
                returnBufferToPool(buffer)
            }
            systemAudioBufferQueue.removeAll()
            systemAudioBufferHeadIndex = 0
            systemAudioBufferReadOffset = 0
            isSystemAudioBuffering = (currentAudioSource == .both)
            cachedAudioConverter?.reset()
            cachedAudioConverter = nil
            lastSrcFormat = nil
            lastDstFormat = nil
            systemAudioQueueLock.unlock()
        }
    }

    func resetSystemAudioConverterCacheSynchronously() {
        performOnSystemAudioSampleQueueSynchronously {
            systemAudioQueueLock.lock()
            cachedAudioConverter?.reset()
            cachedAudioConverter = nil
            lastSrcFormat = nil
            lastDstFormat = nil
            systemAudioQueueLock.unlock()
        }
    }

    private func performOnSystemAudioSampleQueueSynchronously(_ work: () -> Void) {
        if DispatchQueue.getSpecific(key: systemAudioSampleQueueKey) == true {
            work()
        } else {
            systemAudioSampleQueue.sync(execute: work)
        }
    }

    func nextSystemAudioCaptureGeneration() -> Int {
        systemAudioQueueLock.lock()
        systemAudioCaptureGeneration += 1
        let generation = systemAudioCaptureGeneration
        systemAudioQueueLock.unlock()
        return generation
    }

    func invalidateSystemAudioCaptureGeneration() {
        systemAudioQueueLock.lock()
        systemAudioCaptureGeneration += 1
        systemAudioQueueLock.unlock()
    }

    func isCurrentSystemAudioGeneration(_ generation: Int) -> Bool {
        systemAudioQueueLock.lock()
        let isCurrent = generation == systemAudioCaptureGeneration
        systemAudioQueueLock.unlock()
        return isCurrent
    }

    // MARK: - 处理系统音频样本
    /// 在 systemAudioSampleQueue 上执行（tap 的 IOProc 被调度到该队列）。
    func handleSystemAudioTapBuffer(
        _ bufferList: UnsafePointer<AudioBufferList>,
        format srcFormat: AVAudioFormat,
        captureGeneration: Int
    ) {
        // 如果已暂停，直接丢弃数据
        guard isCurrentSystemAudioGeneration(captureGeneration), !isPaused else { return }

        let source = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: bufferList))
        let bytesPerFrame = Int(srcFormat.streamDescription.pointee.mBytesPerFrame)
        guard bytesPerFrame > 0, let firstBuffer = source.first else { return }

        let frameCount = AVAudioFrameCount(Int(firstBuffer.mDataByteSize) / bytesPerFrame)
        guard frameCount > 0 else { return }
        // 只要 tap 持续回调就算系统声音采集存活；没有声音播放时回调照常到达，数据为全零。
        capturedSystemAudioFrameCount.withLock { $0 += Int64(frameCount) }
        let dstFormat = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!

        guard let tempBuffer = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: frameCount)
        else { return }
        tempBuffer.frameLength = frameCount
        let destination = UnsafeMutableAudioBufferListPointer(tempBuffer.mutableAudioBufferList)
        for index in 0..<min(source.count, destination.count) {
            guard let sourceData = source[index].mData, let destinationData = destination[index].mData
            else { continue }
            memcpy(
                destinationData, sourceData,
                min(Int(source[index].mDataByteSize), Int(destination[index].mDataByteSize)))
        }

        if srcFormat.isEqual(dstFormat) {
            self.enqueueSystemAudioBuffer(tempBuffer)
        } else {
            // 获取转换器（使用锁保护成员变量访问）
            var converter: AVAudioConverter?
            systemAudioQueueLock.lock()
            if let cached = cachedAudioConverter,
                let lastSrc = lastSrcFormat,
                let lastDst = lastDstFormat,
                lastSrc.isEqual(srcFormat) && lastDst.isEqual(dstFormat)
            {
                converter = cached
            } else {
                converter = AVAudioConverter(from: srcFormat, to: dstFormat)
                cachedAudioConverter = converter
                lastSrcFormat = srcFormat
                lastDstFormat = dstFormat
            }
            systemAudioQueueLock.unlock()

            guard let activeConverter = converter,
                let finalBuffer = AVAudioPCMBuffer(
                    pcmFormat: dstFormat,
                    frameCapacity: max(
                        AVAudioFrameCount(
                            ceil(Double(frameCount) * dstFormat.sampleRate / srcFormat.sampleRate)
                                + 32),
                        1))
            else { return }

            // 【性能重构】：AVAudioConverter 的 convert 运行在主采集线程，不再持有 systemAudioQueueLock。
            // 这样能够彻底消除由于采样率转换耗时导致的渲染线程（fillSystemAudioBuffer）阻塞，
            // 进而消除了由于锁竞争产生的“断续感”。
            var error: NSError?
            var hasProvided = false
            let conversionStatus = activeConverter.convert(to: finalBuffer, error: &error) {
                _, outStatus in
                if hasProvided {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                hasProvided = true
                outStatus.pointee = .haveData
                return tempBuffer
            }

            guard conversionStatus != .error,
                error == nil,
                finalBuffer.frameLength > 0
            else { return }
            self.enqueueSystemAudioBuffer(finalBuffer)

        }
    }

    // MARK: - 弹性缓冲：填充系统音频帧到 SourceNode
    func fillSystemAudioBuffer(
        _ audioBufferList: UnsafeMutablePointer<AudioBufferList>, frameCount: AVAudioFrameCount
    ) -> OSStatus {
        let ablPointer = UnsafeMutableAudioBufferListPointer(audioBufferList)

        // 默认填充静音
        for i in 0..<ablPointer.count {
            if let data = ablPointer[i].mData {
                memset(data, 0, Int(ablPointer[i].mDataByteSize))
            }
        }

        guard systemAudioQueueLock.try() else {
            return noErr
        }
        defer { systemAudioQueueLock.unlock() }

        // 【弹性滞后缓冲逻辑】
        if isSystemAudioBuffering {
            // 水位只要达到轻量级指标（3个包）就恢复输出，减少等待感
            if activeSystemAudioBufferCount() < systemAudioPreRollHighWaterMark {
                return noErr
            } else {
                isSystemAudioBuffering = false
            }
        }

        // 队列耗尽时输出静音（已 memset 0），但不重新进入缓冲态
        // isSystemAudioBuffering = true 仅在首次启动和暂停恢复时设置，
        // 避免运行中因瞬时耗尽反复触发"缓冲→等 3 包→恢复"循环导致断续
        if activeSystemAudioBufferCount() == 0 {
            return noErr
        }

        var framesCopied: AVAudioFrameCount = 0
        let sampleSize = MemoryLayout<Float>.size

        while framesCopied < frameCount && systemAudioBufferHeadIndex < systemAudioBufferQueue.count {
            let buffer = systemAudioBufferQueue[systemAudioBufferHeadIndex]
            guard buffer.frameLength > 0,
                systemAudioBufferReadOffset < buffer.frameLength
            else {
                // 防止异常空帧或过期偏移让渲染线程在同一个队首缓冲上原地循环。
                systemAudioBufferHeadIndex += 1
                systemAudioBufferReadOffset = 0
                continue
            }

            let framesAvailable = buffer.frameLength - systemAudioBufferReadOffset
            let framesLeft = frameCount - framesCopied
            let framesToCopy = min(framesLeft, framesAvailable)
            guard framesToCopy > 0 else { break }

            let srcPointer = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)

            for i in 0..<min(ablPointer.count, srcPointer.count) {
                let dstByteOffset = Int(framesCopied) * sampleSize
                let srcByteOffset = Int(systemAudioBufferReadOffset) * sampleSize
                let bytesToCopy = Int(framesToCopy) * sampleSize

                if let srcData = srcPointer[i].mData, let dstData = ablPointer[i].mData {
                    memcpy(
                        dstData.advanced(by: dstByteOffset), srcData.advanced(by: srcByteOffset),
                        bytesToCopy)
                }
            }

            framesCopied += framesToCopy
            systemAudioBufferReadOffset += framesToCopy

            if systemAudioBufferReadOffset >= buffer.frameLength {
                systemAudioBufferHeadIndex += 1
                systemAudioBufferReadOffset = 0
            }
        }

        return noErr
    }

    // MARK: - 缓冲队列入队/清空
    func enqueueSystemAudioBuffer(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0 else { return }

        var didDropOldBuffer = false

        systemAudioQueueLock.lock()
        compactSystemAudioBufferQueueIfNeeded()

        systemAudioBufferQueue.append(buffer)
        let overflow = activeSystemAudioBufferCount() - systemAudioQueueLimit
        if overflow > 0 {
            systemAudioBufferHeadIndex = min(
                systemAudioBufferQueue.count, systemAudioBufferHeadIndex + overflow)
            systemAudioBufferReadOffset = 0
            compactSystemAudioBufferQueueIfNeeded()
            didDropOldBuffer = true
        }
        systemAudioQueueLock.unlock()

        if didDropOldBuffer {
            LogManager.shared.warning("系统音频缓冲队列已满，丢弃旧数据 | 队列大小: \(systemAudioQueueLimit)")
        }
    }

    func clearSystemAudioBufferQueue() {
        systemAudioQueueLock.lock()
        systemAudioBufferQueue.removeAll()
        systemAudioBufferHeadIndex = 0
        systemAudioBufferReadOffset = 0
        systemAudioQueueLock.unlock()
    }

    func activeSystemAudioBufferCount() -> Int {
        max(0, systemAudioBufferQueue.count - systemAudioBufferHeadIndex)
    }

    func compactSystemAudioBufferQueueIfNeeded() {
        guard systemAudioBufferHeadIndex > 128,
            systemAudioBufferHeadIndex * 2 >= systemAudioBufferQueue.count
        else {
            return
        }

        systemAudioBufferQueue.removeFirst(systemAudioBufferHeadIndex)
        systemAudioBufferHeadIndex = 0
    }

}

// MARK: - 系统音频录制授权

/// 「系统音频录制」授权状态。系统没有公开的查询接口，被拒绝时采集调用全部成功、数据全零，
/// 与「没有声音在播放」无法从内容区分，因此通过 TCC 框架查询。查询本身不会弹出授权框。
enum SystemAudioPermission {
    enum Status {
        case granted
        case denied
        case undetermined
    }

    private typealias PreflightFunction = @convention(c) (CFString, CFDictionary?) -> Int

    private static let preflight: PreflightFunction? = {
        guard
            let handle = dlopen(
                "/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW),
            let symbol = dlsym(handle, "TCCAccessPreflight")
        else {
            LogManager.shared.warning("系统音频录制授权查询接口不可用，启动采集时不再预先判断授权状态")
            return nil
        }
        return unsafeBitCast(symbol, to: PreflightFunction.self)
    }()

    /// 查询接口不可用时返回 nil，调用方按「未知」处理，不阻止录音。
    static var status: Status? {
        guard let preflight else { return nil }
        switch preflight("kTCCServiceAudioCapture" as CFString, nil) {
        case 0: return .granted
        case 1: return .denied
        default: return .undetermined
        }
    }

    static func openSystemSettings() {
        guard
            let url = URL(
                string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")
        else { return }
        NSWorkspace.shared.open(url)
    }
}

/// 切换到需要系统声音的录音来源前的授权引导。
/// 被拒绝后系统不会再次弹框，设置里也没有现成的开关，所以第一次弹框前先说明要点「允许」。
@MainActor
enum SystemAudioPermissionGuide {
    /// completion(true) 表示可以使用系统声音。
    static func ensureAuthorized(completion: @escaping (Bool) -> Void) {
        switch SystemAudioPermission.status {
        case .granted, nil:
            completion(true)
        case .denied:
            LogManager.shared.warning("系统音频录制权限已被拒绝，显示恢复指引")
            showDeniedAlert()
            completion(false)
        case .undetermined:
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "需要「系统音频录制」权限"
            alert.informativeText =
                "录制电脑里播放的声音需要这项权限，应用只录声音，不录屏幕画面。\n\n点「继续」后系统会弹出授权框，请点「允许」。如果点了「不允许」，之后需要到系统设置里手动添加应用才能恢复。"
            alert.alertStyle = .informational
            alert.addButton(withTitle: "继续")
            alert.addButton(withTitle: "取消")
            guard alert.runModal() == .alertFirstButtonReturn else {
                completion(false)
                return
            }
            LogManager.shared.info("触发系统音频录制授权")
            // 短暂启动一次采集来触发系统授权框，得到回答后立即停止。
            let probe = SystemAudioTapCapture(
                queue: DispatchQueue(label: "com.meetingrecorderpro.systemAudioPermissionProbe"),
                excludesOwnProcess: true
            ) { _, _ in }
            Task { @MainActor in
                try? await probe.startInBackground(
                    timeout: SystemAudioTapCapture.authorizationWaitTimeout)
                probe.stopInBackground()
                let status = SystemAudioPermission.status
                LogManager.shared.info("系统音频录制授权结果 | \(String(describing: status))")
                if status == .denied {
                    showDeniedAlert()
                }
                completion(status == .granted)
            }
        }
    }

    static func showDeniedAlert() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "没有「系统音频录制」权限"
        alert.informativeText =
            "会议录音 Pro 没有这项权限，无法录制系统声音。\n\n恢复方法：打开“系统设置 - 隐私与安全性 - 录屏与系统录音”，在页面下方「仅系统录音」的列表里点“+”，选择“会议录音 Pro”并打开开关。系统会要求重新启动应用。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "打开系统设置")
        alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn {
            SystemAudioPermission.openSystemSettings()
        }
    }
}

// MARK: - Core Audio 进程 tap 采集

/// 用 Core Audio 进程 tap 采集系统声音：全局单声道 tap + 只挂 tap 的私有聚合设备 + IOProc。
/// 只需要「系统音频录制」授权，不依赖具体输出设备，显示器睡眠和锁屏时继续出帧。
final class SystemAudioTapCapture {
    enum CaptureError: LocalizedError {
        case failed(stage: String, status: OSStatus)
        case formatUnavailable
        case authorizationTimedOut
        case notAuthorized
        case alreadyUsed

        var errorDescription: String? {
            switch self {
            case .failed(let stage, let status):
                return "系统声音采集启动失败（\(stage)，错误码 \(status)）"
            case .formatUnavailable:
                return "无法读取系统声音的音频格式"
            case .authorizationTimedOut:
                return "等待「系统音频录制」授权超时。请在系统弹出的授权框中点「允许」，然后重新开始录音"
            case .notAuthorized:
                return
                    "没有「系统音频录制」权限。请打开“系统设置 - 隐私与安全性 - 录屏与系统录音”，在「仅系统录音」下点“+”添加“会议录音 Pro”并打开开关，应用重新启动后再开始录音"
            case .alreadyUsed:
                return "系统声音采集对象不能重复启动"
            }
        }
    }

    typealias Handler = (UnsafePointer<AudioBufferList>, AVAudioFormat) -> Void

    /// 授权框无人点击时的最长等待时间。
    static let authorizationWaitTimeout: TimeInterval = 60

    private let queue: DispatchQueue
    private let excludesOwnProcess: Bool
    private let handler: Handler
    private let stateLock = NSLock()
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var isStarting = false
    private var hasStarted = false
    private var stopRequested = false
    private(set) var formatDescription = "未知"

    init(queue: DispatchQueue, excludesOwnProcess: Bool, handler: @escaping Handler) {
        self.queue = queue
        self.excludesOwnProcess = excludesOwnProcess
        self.handler = handler
    }

    /// 在后台线程启动并限时等待。超时后迟到的启动结果会被自动拆除。
    func startInBackground(timeout: TimeInterval) async throws {
        let didFinish = OSAllocatedUnfairLock(initialState: false)
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = Result { try self.start() }
                let isFirst = didFinish.withLock { finished -> Bool in
                    guard !finished else { return false }
                    finished = true
                    return true
                }
                if isFirst {
                    continuation.resume(with: result)
                } else {
                    self.stop()
                }
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout) {
                let isFirst = didFinish.withLock { finished -> Bool in
                    guard !finished else { return false }
                    finished = true
                    return true
                }
                if isFirst {
                    continuation.resume(throwing: CaptureError.authorizationTimedOut)
                }
            }
        }
    }

    func stopInBackground() {
        DispatchQueue.global(qos: .userInitiated).async { self.stop() }
    }

    /// 同步启动。首次使用时系统授权框得到回答之前不返回，不要在主线程调用。
    func start() throws {
        stateLock.lock()
        guard !isStarting, !hasStarted, !stopRequested else {
            stateLock.unlock()
            throw CaptureError.alreadyUsed
        }
        isStarting = true
        stateLock.unlock()

        do {
            try createAndStart()
        } catch {
            stateLock.lock()
            isStarting = false
            stateLock.unlock()
            tearDown()
            throw error
        }

        stateLock.lock()
        isStarting = false
        hasStarted = true
        let shouldStop = stopRequested
        stateLock.unlock()

        if shouldStop {
            tearDown()
            throw CancellationError()
        }
    }

    /// 启动尚未返回时只做标记，由 start() 在返回前自行拆除。
    func stop() {
        stateLock.lock()
        stopRequested = true
        let starting = isStarting
        stateLock.unlock()
        if !starting {
            tearDown()
        }
    }

    private func createAndStart() throws {
        var excludedProcesses: [AudioObjectID] = []
        if excludesOwnProcess {
            if let ownProcess = Self.ownProcessObject() {
                excludedProcesses = [ownProcess]
            } else {
                LogManager.shared.warning("无法取得本进程的音频对象，本次系统声音采集不排除应用自身的声音")
            }
        }

        let description = CATapDescription(monoGlobalTapButExcludeProcesses: excludedProcesses)
        description.uuid = UUID()
        description.name = "MeetingRecorderPro System Audio"
        description.isPrivate = true
        description.muteBehavior = .unmuted

        var newTapID = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateProcessTap(description, &newTapID)
        guard status == noErr, newTapID != kAudioObjectUnknown else {
            throw CaptureError.failed(stage: "创建 tap", status: status)
        }
        stateLock.lock()
        tapID = newTapID
        stateLock.unlock()

        var streamDescription = AudioStreamBasicDescription()
        var formatAddress = Self.globalAddress(kAudioTapPropertyFormat)
        var formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        status = AudioObjectGetPropertyData(
            newTapID, &formatAddress, 0, nil, &formatSize, &streamDescription)
        guard status == noErr, let format = AVAudioFormat(streamDescription: &streamDescription)
        else {
            throw CaptureError.formatUnavailable
        }
        formatDescription =
            "\(Int(format.sampleRate))Hz \(format.channelCount)ch"
            + (format.isInterleaved ? " 交错" : " 非交错")

        // 只挂 tap，不挂输出设备：采集不依赖具体输出设备，切换耳机或进入蓝牙通话模式时不需要重建。
        // 不使用 tapautostart：它会让设备等到有声音播放才开始回调，与断流监测冲突。
        let aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "MeetingRecorderPro System Audio",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: description.uuid.uuidString,
                    kAudioSubTapDriftCompensationKey: true,
                ]
            ],
        ]
        var newAggregateID = AudioObjectID(kAudioObjectUnknown)
        status = AudioHardwareCreateAggregateDevice(
            aggregateDescription as CFDictionary, &newAggregateID)
        guard status == noErr, newAggregateID != kAudioObjectUnknown else {
            throw CaptureError.failed(stage: "创建聚合设备", status: status)
        }
        stateLock.lock()
        aggregateID = newAggregateID
        stateLock.unlock()

        // 传入调度队列后回调在该队列上同步执行，与格式转换器的重置操作保持互斥。
        var newProcID: AudioDeviceIOProcID?
        let handler = self.handler
        status = AudioDeviceCreateIOProcIDWithBlock(&newProcID, newAggregateID, queue) {
            _, inputData, _, _, _ in
            handler(inputData, format)
        }
        guard status == noErr, let newProcID else {
            throw CaptureError.failed(stage: "创建 IOProc", status: status)
        }
        stateLock.lock()
        procID = newProcID
        stateLock.unlock()

        status = AudioDeviceStart(newAggregateID, newProcID)
        guard status == noErr else {
            throw CaptureError.failed(stage: "启动设备", status: status)
        }
    }

    private func tearDown() {
        stateLock.lock()
        let currentProcID = procID
        let currentAggregateID = aggregateID
        let currentTapID = tapID
        procID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
        stateLock.unlock()

        if let currentProcID, currentAggregateID != kAudioObjectUnknown {
            AudioDeviceStop(currentAggregateID, currentProcID)
            AudioDeviceDestroyIOProcID(currentAggregateID, currentProcID)
        }
        if currentAggregateID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(currentAggregateID)
        }
        if currentTapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(currentTapID)
        }
    }

    private static func globalAddress(_ selector: AudioObjectPropertySelector)
        -> AudioObjectPropertyAddress
    {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
    }

    private static func ownProcessObject() -> AudioObjectID? {
        var address = globalAddress(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = getpid()
        var processObject = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address,
            UInt32(MemoryLayout<pid_t>.size), &pid, &size, &processObject)
        guard status == noErr, processObject != kAudioObjectUnknown else { return nil }
        return processObject
    }
}
