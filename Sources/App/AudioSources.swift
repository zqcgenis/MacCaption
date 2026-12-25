import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

enum InputKind: String, CaseIterable, Identifiable {
    case microphone
    case system

    var id: String { rawValue }
    var title: String { self == .microphone ? "麦克风" : "系统声音" }
}

protocol AudioSource: AnyObject {
    /// 16 kHz 单声道，在音频线程上回调。
    var onSamples: (([Float]) -> Void)? { get set }
    /// 设备变了（例如插拔耳机），需要重新启动。
    var onInterruption: (() -> Void)? { get set }
    func start() throws
    func stop()
}

struct AudioSourceError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// 麦克风。声音只在内存里停留几十秒，识别完就丢弃，从不写入硬盘。
final class MicrophoneSource: AudioSource {
    var onSamples: (([Float]) -> Void)?
    var onInterruption: (() -> Void)?

    private var engine: AVAudioEngine?
    private var observer: NSObjectProtocol?
    private var resampler = StreamResampler(inputRate: SpeechBuffer.rate)

    func start() throws {
        stop()
        // 每次都新建引擎：换过设备以后，旧引擎里的格式可能还是旧的。
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw AudioSourceError(message: "没有找到可用的麦克风")
        }
        resampler = StreamResampler(inputRate: Int(format.sampleRate.rounded()))
        input.installTap(onBus: 0, bufferSize: 4_096, format: format) { [weak self] buffer, _ in
            self?.receive(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw AudioSourceError(message: "麦克风启动失败：\(error.localizedDescription)")
        }
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in self?.onInterruption?() }
        self.engine = engine
    }

    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
    }

    private func receive(_ buffer: AVAudioPCMBuffer) {
        guard let channels = buffer.floatChannelData else { return }
        let frames = Int(buffer.frameLength), count = Int(buffer.format.channelCount)
        guard frames > 0, count > 0 else { return }
        var mono = [Float](repeating: 0, count: frames)
        for channel in 0..<count {
            let samples = channels[channel]
            for frame in 0..<frames { mono[frame] += samples[frame] }
        }
        if count > 1 { for frame in 0..<frames { mono[frame] /= Float(count) } }
        onSamples?(resampler.process(mono))
    }
}

/// Mac 正在播放的声音，例如 Zoom 网课或课程录像。用系统自带的音频接口，不需要录屏权限。
final class SystemAudioSource: AudioSource {
    var onSamples: (([Float]) -> Void)?
    var onInterruption: (() -> Void)?

    private let queue = DispatchQueue(label: "maccaption.system-audio", qos: .userInitiated)
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var device = AudioObjectID(kAudioObjectUnknown)
    private var procedure: AudioDeviceIOProcID?
    private var listener: AudioObjectPropertyListenerBlock?
    private var resampler = StreamResampler(inputRate: SpeechBuffer.rate)

    func start() throws {
        stop()
        do {
            try open()
        } catch {
            stop()
            throw error
        }
    }

    private func open() throws {
        // 监听所有程序的声音，不影响正常播放。
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        description.uuid = UUID()
        description.muteBehavior = .unmuted
        try check(AudioHardwareCreateProcessTap(description, &tap), "无法读取系统声音")

        let format = try read(tap, kAudioTapPropertyFormat, AudioStreamBasicDescription())
        guard format.mSampleRate > 0, format.mBitsPerChannel == 32,
            format.mFormatFlags & kAudioFormatFlagIsFloat != 0
        else { throw AudioSourceError(message: "不支持当前的系统声音格式") }

        let output = try read(
            AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice,
            AudioObjectID(kAudioObjectUnknown))
        let outputName = try read(output, kAudioDevicePropertyDeviceUID, "" as CFString) as String
        let settings: [String: Any] = [
            kAudioAggregateDeviceNameKey: "MacCaption 系统声音",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputName,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputName]],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapUIDKey: description.uuid.uuidString,
                ] as [String: Any]
            ],
        ]
        try check(
            AudioHardwareCreateAggregateDevice(settings as CFDictionary, &device), "无法建立系统声音通道")

        resampler = StreamResampler(inputRate: Int(format.mSampleRate.rounded()))
        try check(
            AudioDeviceCreateIOProcIDWithBlock(&procedure, device, queue) {
                [weak self] _, input, _, _, _ in
                self?.receive(input, format: format)
            }, "无法接收系统声音")
        try check(AudioDeviceStart(device, procedure), "系统声音启动失败")

        var address = Self.address(kAudioHardwarePropertyDefaultOutputDevice)
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.onInterruption?()
        }
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main, listener)
        self.listener = listener
    }

    func stop() {
        if let listener {
            var address = Self.address(kAudioHardwarePropertyDefaultOutputDevice)
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main, listener)
        }
        listener = nil
        if device != AudioObjectID(kAudioObjectUnknown) {
            AudioDeviceStop(device, procedure)
            if let procedure { AudioDeviceDestroyIOProcID(device, procedure) }
            AudioHardwareDestroyAggregateDevice(device)
        }
        if tap != AudioObjectID(kAudioObjectUnknown) { AudioHardwareDestroyProcessTap(tap) }
        procedure = nil
        device = AudioObjectID(kAudioObjectUnknown)
        tap = AudioObjectID(kAudioObjectUnknown)
    }

    private func receive(
        _ pointer: UnsafePointer<AudioBufferList>, format: AudioStreamBasicDescription
    ) {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: pointer))
        let channels = max(1, Int(format.mChannelsPerFrame))
        // 有的耳机会把自己的麦克风也排在前面，系统声音总在最后。
        let separate = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        var mono: [Float] = []
        for buffer in buffers.suffix(separate ? channels : 1) {
            guard let data = buffer.mData else { continue }
            let width = max(1, Int(buffer.mNumberChannels))
            let frames = Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * width)
            let values = data.assumingMemoryBound(to: Float.self)
            if mono.isEmpty { mono = [Float](repeating: 0, count: frames) }
            for frame in 0..<min(frames, mono.count) {
                for channel in 0..<width { mono[frame] += values[frame * width + channel] }
            }
        }
        guard !mono.isEmpty else { return }
        for frame in mono.indices { mono[frame] /= Float(channels) }
        onSamples?(resampler.process(mono))
    }

    // MARK: Core Audio 辅助

    private static func address(_ selector: AudioObjectPropertySelector)
        -> AudioObjectPropertyAddress
    {
        AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
    }

    private func read<Value>(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ initial: Value
    ) throws -> Value {
        var address = Self.address(selector)
        var value = initial
        var size = UInt32(MemoryLayout<Value>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0)
        }
        try check(status, "读取音频设备失败")
        return value
    }

    private func check(_ status: OSStatus, _ message: String) throws {
        guard status != noErr else { return }
        throw AudioSourceError(message: "\(message)（代码 \(status)）")
    }
}
