import CoreAudio
import Foundation

/// 判断麦克风采集是否走独立采集链路，而不是 AVAudioEngine 的输入节点。
enum RecordingInputRoutePolicy {
    /// 蓝牙和 AirPlay 输出与另一输入设备并用时，需要避开 AVAudioEngine 的隐式聚合设备。
    static func requiresIndependentCapture(outputTransportType: UInt32?) -> Bool {
        guard let outputTransportType else { return false }
        return outputTransportType == kAudioDeviceTransportTypeBluetooth
            || outputTransportType == kAudioDeviceTransportTypeBluetoothLE
            || outputTransportType == kAudioDeviceTransportTypeAirPlay
    }

    /// AVAudioEngine 输入节点只能采集系统默认输入。录音设备不是系统默认输入时
    /// （手动选择或自动替代），必须独立采集，应用不通过修改系统默认输入来迁就引擎。
    static func requiresIndependentCapture(
        outputTransportType: UInt32?,
        inputFollowsSystemDefault: Bool
    ) -> Bool {
        !inputFollowsSystemDefault
            || requiresIndependentCapture(outputTransportType: outputTransportType)
    }
}

enum RecordingStartupStabilityAction: Equatable {
    case finalize
    case wait
    case rebuild
    case fail
}

/// 启动门禁期间暂存的混音输出。门禁通过后按原顺序补写到文件开头，
/// 录音内容从采集链路开始出声算起，而不是从门禁通过算起。
struct RecordingStartupPreroll<Buffer> {
    private(set) var isCapturing = false
    private(set) var frameCount: Int64 = 0
    private var entries: [(buffer: Buffer, frameCount: Int64)] = []
    private let maximumFrameCount: Int64

    init(maximumFrameCount: Int64) {
        self.maximumFrameCount = maximumFrameCount
    }

    /// 每次启动尝试（含启动期重建采集链路）都从空暂存开始：
    /// 重建前的链路已被判定为不稳定，它产出的音频不进入文件。
    mutating func begin() {
        entries.removeAll()
        frameCount = 0
        isCapturing = true
    }

    /// 返回 false 表示当前不在暂存阶段，调用方应按正式录音处理这一帧。
    mutating func append(_ buffer: Buffer, frameCount bufferFrameCount: Int64) -> Bool {
        guard isCapturing else { return false }
        entries.append((buffer, bufferFrameCount))
        frameCount += bufferFrameCount
        while frameCount > maximumFrameCount, entries.count > 1 {
            frameCount -= entries.removeFirst().frameCount
        }
        return true
    }

    /// 结束暂存并交出全部内容。
    mutating func finish() -> [(buffer: Buffer, frameCount: Int64)] {
        let drained = entries
        discard()
        return drained
    }

    mutating func discard() {
        entries.removeAll()
        frameCount = 0
        isCapturing = false
    }
}

/// 录音启动阶段的稳定性门禁。只根据当前真实状态做决定，
/// 不把 AVAudioEngine 配置变化通知的次数当作失败条件。
enum RecordingStartupStabilityPolicy {
    static func inputDeviceIsStable(
        activeInputDeviceID: String?,
        currentDefaultInputDeviceID: String?
    ) -> Bool {
        guard let activeInputDeviceID, activeInputDeviceID != "default" else { return true }
        return activeInputDeviceID == currentDefaultInputDeviceID
    }

    static func action(
        engineIsRunning: Bool,
        inputConfigurationIsStable: Bool,
        hasObservedAudioFrames: Bool,
        minimumObservationReached: Bool,
        deadlineReached: Bool
    ) -> RecordingStartupStabilityAction {
        if engineIsRunning && inputConfigurationIsStable && hasObservedAudioFrames
            && minimumObservationReached
        {
            return .finalize
        }

        if deadlineReached {
            return .fail
        }

        if engineIsRunning && inputConfigurationIsStable {
            return .wait
        }

        return .rebuild
    }
}
