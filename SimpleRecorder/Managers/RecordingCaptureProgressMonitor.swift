import Foundation

/// 以单调时钟分别观察渲染帧、独立麦克风输入帧和系统声音采集帧；静音采样仍算正常输入。
/// 系统声音源节点在没有数据时会填静音，混音帧照常增长，所以系统声音必须单独计数。
struct RecordingCaptureProgressMonitor {
    enum StalledSource: String {
        case renderedAudio = "录音渲染"
        case microphone = "独立麦克风输入"
        case systemAudio = "系统声音采集"
    }

    private struct Progress {
        var frames: Int64
        var lastProgressAt: TimeInterval

        mutating func isStalled(frames newFrames: Int64, now: TimeInterval, timeout: TimeInterval) -> Bool {
            if newFrames != frames {
                frames = newFrames
                lastProgressAt = now
            }
            return now - lastProgressAt >= timeout
        }
    }

    private let timeout: TimeInterval = 8
    private let startupGracePeriod: TimeInterval = 6
    private var rendered = Progress(frames: 0, lastProgressAt: 0)
    private var microphone: Progress?
    private var systemAudio: Progress?

    mutating func reset(
        renderedFrames: Int64,
        microphoneFrames: Int64?,
        systemAudioFrames: Int64? = nil,
        now: TimeInterval
    ) {
        rendered = Progress(frames: renderedFrames, lastProgressAt: now + startupGracePeriod)
        microphone = microphoneFrames.map {
            Progress(frames: $0, lastProgressAt: now + startupGracePeriod)
        }
        systemAudio = systemAudioFrames.map {
            Progress(frames: $0, lastProgressAt: now + startupGracePeriod)
        }
    }

    mutating func stalledSource(
        renderedFrames: Int64,
        microphoneFrames: Int64?,
        systemAudioFrames: Int64? = nil,
        now: TimeInterval
    ) -> StalledSource? {
        let renderStalled = rendered.isStalled(frames: renderedFrames, now: now, timeout: timeout)
        var microphoneStalled = false
        if let microphoneFrames {
            microphoneStalled = microphone?.isStalled(
                frames: microphoneFrames, now: now, timeout: timeout) ?? false
        }
        var systemAudioStalled = false
        if let systemAudioFrames {
            systemAudioStalled = systemAudio?.isStalled(
                frames: systemAudioFrames, now: now, timeout: timeout) ?? false
        }
        if microphoneStalled { return .microphone }
        if systemAudioStalled { return .systemAudio }
        return renderStalled ? .renderedAudio : nil
    }
}

/// 判断被监测的音频是否持续无声。断流监测只看帧数，静音帧照常增长；
/// 这里看电平，用来发现麦克风被静音、选错设备这类“在录但没声音”的情况。
struct RecordingSilenceMonitor {
    enum Event: Equatable {
        case none
        case silenceDetected
        case soundResumed
    }

    /// -80 dBFS。安静房间的麦克风底噪远高于此值，只有接近数字静音才算无声。
    static let silencePeakThreshold: Float = 0.0001
    static let warningDelay: TimeInterval = 60

    private var lastSoundAt: TimeInterval = 0
    private var hasWarned = false

    mutating func reset(now: TimeInterval) {
        lastSoundAt = now
        hasWarned = false
    }

    /// `peak` 是自上次调用以来的采样峰值。每段连续静音只报告一次，声音恢复后重新计时。
    mutating func evaluate(peak: Float, now: TimeInterval) -> Event {
        if peak >= Self.silencePeakThreshold {
            lastSoundAt = now
            guard hasWarned else { return .none }
            hasWarned = false
            return .soundResumed
        }
        guard !hasWarned, now - lastSoundAt >= Self.warningDelay else { return .none }
        hasWarned = true
        return .silenceDetected
    }
}
