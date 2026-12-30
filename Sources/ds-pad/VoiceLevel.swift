// VoiceLevel.swift — 实时人声响度(300–3400 Hz 频段),用来驱动灯条亮度
//
// 用 AudioQueue 以 10 毫秒为一块取音频(约 100 次/秒),这样能跟上说话的音节起伏。
// (AVAudioEngine 的 tap 在 macOS 上常被凑成约 100 毫秒一块,起伏会被平均掉,灯就不动。)
//
// 只在按住说话期间打开麦克风;松开即关闭。
// 首次使用 macOS 会弹出麦克风权限请求,给你运行命令的终端授权即可。

import AudioToolbox
import CoreAudio
import DSRuntime
import Foundation

/// AudioQueue 回调(C 函数指针,不能捕获上下文,通过 userData 找回对象)
private func voiceLevelCallback(_ userData: UnsafeMutableRawPointer?,
                                _ queue: AudioQueueRef,
                                _ buffer: AudioQueueBufferRef,
                                _ time: UnsafePointer<AudioTimeStamp>,
                                _ packetCount: UInt32,
                                _ packetDesc: UnsafePointer<AudioStreamPacketDescription>?) {
    guard let userData else { return }
    let me = Unmanaged<VoiceLevel>.fromOpaque(userData).takeUnretainedValue()
    me.process(buffer)
    AudioQueueEnqueueBuffer(queue, buffer, 0, nil)
}

extension AudioQueueRef {
    /// 只从这只麦克风录，不跟系统默认输入。启动前调用。
    func listen(to uid: String) -> OSStatus {
        var uid = uid as CFString
        return AudioQueueSetProperty(self, kAudioQueueProperty_CurrentDevice, &uid, UInt32(MemoryLayout<CFString>.size))
    }
}

final class VoiceLevel {
    static let shared = VoiceLevel()

    /// 响度怎么算在共用的 VoiceLoudness（DSRuntime）；这里只管 Mac 的麦克风。
    let loudness = VoiceLoudness()
    var micNameHint: String? = nil
    var onError: ((String) -> Void)?

    private static let sampleRate: Double = Double(VoiceLoudness.rate)
    private static let blockFrames: UInt32 = UInt32(VoiceLoudness.block)          // 10 毫秒一块

    private var queue: AudioQueueRef?
    private(set) var running = false

    var level: Float { loudness.level }

    // MARK: 设备

    static func inputDevices() -> [(id: AudioDeviceID, name: String)] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return [] }

        var result: [(AudioDeviceID, String)] = []
        for id in ids {
            // 只要有输入通道的设备
            var cfg = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                                 mScope: kAudioDevicePropertyScopeInput,
                                                 mElement: kAudioObjectPropertyElementMain)
            var cfgSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &cfg, 0, nil, &cfgSize) == noErr, cfgSize > 0 else { continue }
            let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(cfgSize), alignment: MemoryLayout<AudioBufferList>.alignment)
            defer { raw.deallocate() }
            guard AudioObjectGetPropertyData(id, &cfg, 0, nil, &cfgSize, raw) == noErr else { continue }
            let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
            let channels = list.reduce(0) { $0 + Int($1.mNumberChannels) }
            guard channels > 0 else { continue }

            var nameAddr = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName,
                                                      mScope: kAudioObjectPropertyScopeGlobal,
                                                      mElement: kAudioObjectPropertyElementMain)
            var nameRef: Unmanaged<CFString>?
            var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            if AudioObjectGetPropertyData(id, &nameAddr, 0, nil, &nameSize, &nameRef) == noErr, let nameRef {
                result.append((id, nameRef.takeRetainedValue() as String))
            }
        }
        return result
    }

    static func deviceUID(_ id: AudioDeviceID) -> CFString? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var ref: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &ref) == noErr, let ref else { return nil }
        return ref.takeRetainedValue()
    }

    // MARK: 启停

    @discardableResult
    func start() -> Bool {
        guard !running else { return true }
        var format = AudioStreamBasicDescription(
            mSampleRate: Self.sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsFloat | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)

        loudness.reset()

        var q: AudioQueueRef?
        let created = AudioQueueNewInput(&format, voiceLevelCallback,
                                         Unmanaged.passUnretained(self).toOpaque(),
                                         nil, nil, 0, &q)
        guard created == noErr, let q else {
            onError?(L10n.t("app.voiceLevel.createInput.error", ["created": created]))
            return false
        }

        // 只听手柄自己的麦克风（或 --mic 指定的那只），不跟系统默认输入：它可能忽然变成刚连上的耳机，
        // 一打开耳机就进通话模式。找不到就不听，灯条照常呼吸。
        let wanted: String?
        if DualSenseHID.connection.transport?.viaPlugin == true { wanted = MicrophoneLock.bluetoothUID }
        else if let hint = micNameHint, !hint.isEmpty {
            wanted = Self.inputDevices().first { $0.name.localizedCaseInsensitiveContains(hint) }.flatMap { Self.deviceUID($0.id) as String? }
        } else {
            wanted = MicrophoneLock.shared.cableInput?.uid
                ?? Self.inputDevices().lazy.filter { $0.name.localizedCaseInsensitiveContains("DualSense") }
                    .compactMap { Self.deviceUID($0.id) as String? }.first { $0 != MicrophoneLock.bluetoothUID }
        }
        guard let wanted else {
            AudioQueueDispose(q, true)
            onError?(L10n.t("app.voiceLevel.notFound.error", ["hint": micNameHint ?? "DualSense"])); return false
        }
        let bound = q.listen(to: wanted)
        guard bound == noErr else {
            AudioQueueDispose(q, true)
            onError?(L10n.t("app.voiceLevel.switchFailed.error", ["status": bound])); return false
        }

        for _ in 0..<4 {
            var buffer: AudioQueueBufferRef?
            if AudioQueueAllocateBuffer(q, Self.blockFrames * 4, &buffer) == noErr, let buffer {
                AudioQueueEnqueueBuffer(q, buffer, 0, nil)
            }
        }

        let started = AudioQueueStart(q, nil)
        guard started == noErr else {
            AudioQueueDispose(q, true)
            onError?(L10n.t("app.voiceLevel.startFailed.error", ["started": started]))
            return false
        }
        queue = q
        running = true
        return true
    }

    func stop() {
        guard running, let q = queue else { return }
        running = false
        queue = nil
        AudioQueueStop(q, true)
        AudioQueueDispose(q, true)
        loudness.reset()
    }

    // MARK: 处理(音频回调线程,每 10 毫秒一次)

    fileprivate func process(_ buffer: AudioQueueBufferRef) {
        let count = Int(buffer.pointee.mAudioDataByteSize) / MemoryLayout<Float>.size
        guard count > 0 else { return }
        let samples = buffer.pointee.mAudioData.assumingMemoryBound(to: Float.self)

        loudness.take(UnsafeBufferPointer(start: samples, count: count))
    }
}
