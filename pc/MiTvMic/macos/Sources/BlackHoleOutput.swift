import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation

struct BlackHoleDevice {
    static let name = "BlackHole 2ch"
    private static let uid = "BlackHole2ch_UID"
    let id: AudioDeviceID

    static func find() throws -> BlackHoleDevice {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = property(kAudioHardwarePropertyDevices)
        var byteCount: UInt32 = 0
        try check(AudioObjectGetPropertyDataSize(system, &address, 0, nil, &byteCount), "读取 Mac 音频设备")
        let count = Int(byteCount) / MemoryLayout<AudioDeviceID>.stride
        guard count > 0 else { throw MicError.audio("Mac 没有提供可用的音频设备") }
        var ids = [AudioDeviceID](repeating: 0, count: count)
        let status = ids.withUnsafeMutableBufferPointer {
            AudioObjectGetPropertyData(system, &address, 0, nil, &byteCount, $0.baseAddress!)
        }
        try check(status, "读取 Mac 音频设备")
        var uidAddress = property(kAudioDevicePropertyDeviceUID)
        for id in ids {
            var deviceUID: Unmanaged<CFString>?
            var size = UInt32(MemoryLayout.size(ofValue: deviceUID))
            if AudioObjectGetPropertyData(id, &uidAddress, 0, nil, &size, &deviceUID) == noErr,
               let deviceUID, deviceUID.takeRetainedValue() as String == uid {
                return BlackHoleDevice(id: id)
            }
        }
        throw MicError.audio("找不到 \(name)。请确认驱动已安装并出现在「系统设置 → 声音」中，或执行 brew install blackhole-2ch 安装")
    }

    func setDefaultInput() throws {
        var input = id
        var address = Self.property(kAudioHardwarePropertyDefaultInputDevice)
        try Self.check(
            AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
                                       UInt32(MemoryLayout<AudioDeviceID>.size), &input),
            "设置系统声音输入"
        )
    }

    func isDefaultInput() -> Bool {
        var current = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = Self.property(kAudioHardwarePropertyDefaultInputDevice)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &current)
        return status == noErr && current == id
    }

    private static func property(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    static func check(_ status: OSStatus, _ operation: String) throws {
        guard status == noErr else { throw MicError.audio("\(operation)失败（Core Audio \(status)）") }
    }
}

final class BlackHoleOutput {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let audioFormat: AVAudioFormat
    private let sourceFormat: StreamFormat
    private let slots = DispatchSemaphore(value: 5)
    private let device: BlackHoleDevice
    private let stateLock = NSLock()
    private var configurationChanged = false
    private var observer: NSObjectProtocol?
    private var preroll = 0

    init(device: BlackHoleDevice, sourceFormat: StreamFormat) throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(sourceFormat.rate), channels: 2) else {
            throw MicError.invalidFormat
        }
        self.device = device
        self.sourceFormat = sourceFormat
        audioFormat = format

        guard let unit = engine.outputNode.audioUnit else {
            throw MicError.audio("无法创建 BlackHole 的音频输出")
        }
        var deviceID = device.id
        try BlackHoleDevice.check(
            AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                                 0, &deviceID, UInt32(MemoryLayout<AudioDeviceID>.size)),
            "为接收音频选择 BlackHole 2ch"
        )
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.prepare()
        do {
            try engine.start()
        } catch {
            throw MicError.audio("无法启动 BlackHole 2ch 输出（\(error.localizedDescription)）")
        }
        do {
            try checkRoute()
        } catch {
            engine.stop()
            throw error
        }
        // AVAudioEngine 在设备/路由变化时可能停止或静音；标记后让上层重建输出。
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            self?.markConfigurationChanged()
        }
    }

    deinit {
        if let observer = observer {
            NotificationCenter.default.removeObserver(observer)
        }
        player.stop()
        engine.stop()
    }

    func enqueue(_ pcm: Data, control: SessionControl) throws {
        let deadline = DispatchTime.now() + .seconds(2)
        while slots.wait(timeout: .now() + .milliseconds(100)) == .timedOut {
            try control.check()
            try checkRoute()
            if DispatchTime.now() >= deadline { throw MicError.audio("BlackHole 2ch 停止处理音频") }
        }
        do {
            try control.check()
            try checkRoute()
        } catch {
            slots.signal()
            throw error
        }

        let frames = AVAudioFrameCount(pcm.count / sourceFormat.channels / sourceFormat.bytesPerSample)
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: audioFormat, frameCapacity: frames),
              let channels = buffer.floatChannelData else {
            slots.signal()
            throw MicError.audio("无法分配音频缓冲区")
        }
        buffer.frameLength = frames
        Self.unpack(pcm, format: sourceFormat, gain: control.gain, frames: Int(frames),
                    left: channels[0], right: channels[1])
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [slots] _ in slots.signal() }
        if preroll < 2 {
            preroll += 1
            if preroll == 2 { player.play() }
        }
    }

    private func markConfigurationChanged() {
        stateLock.lock()
        configurationChanged = true
        stateLock.unlock()
    }

    private func checkRoute() throws {
        stateLock.lock()
        let changed = configurationChanged
        stateLock.unlock()
        guard !changed else { throw MicError.audio("\(BlackHoleDevice.name) 音频路由已变化") }
        guard let unit = engine.outputNode.audioUnit else { throw MicError.audio("\(BlackHoleDevice.name) 已断开") }
        var current = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                                          0, &current, &size)
        guard status == noErr, current == device.id, engine.isRunning else {
            throw MicError.audio("\(BlackHoleDevice.name) 输出已中断")
        }
    }

    private static func unpack(_ data: Data, format: StreamFormat, gain: Float, frames: Int,
                               left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>) {
        let width = format.bytesPerSample
        let channelCount = format.channels
        data.withUnsafeBytes { storage in
            let pcm = storage.bindMemory(to: UInt8.self)
            func sample(_ offset: Int) -> Float {
                switch width {
                case 2:
                    let bits = UInt16(pcm[offset]) | UInt16(pcm[offset + 1]) << 8
                    return Float(Int16(bitPattern: bits)) / 32_768
                case 3:
                    let bits = UInt32(pcm[offset]) | UInt32(pcm[offset + 1]) << 8 | UInt32(pcm[offset + 2]) << 16
                    return Float(Int32(bitPattern: bits << 8)) / 2_147_483_648
                default:
                    let bits = UInt32(pcm[offset]) | UInt32(pcm[offset + 1]) << 8 |
                        UInt32(pcm[offset + 2]) << 16 | UInt32(pcm[offset + 3]) << 24
                    return Float(Int32(bitPattern: bits)) / 2_147_483_648
                }
            }
            for frame in 0..<frames {
                let offset = frame * channelCount * width
                var a = sample(offset)
                var b = a
                if channelCount == 2 {
                    b = sample(offset + width)
                } else if channelCount > 2 {
                    for channel in 1..<channelCount { a += sample(offset + channel * width) }
                    a /= Float(channelCount)
                    b = a
                }
                left[frame] = max(-1, min(1, a * gain))
                right[frame] = max(-1, min(1, b * gain))
            }
        }
    }
}
