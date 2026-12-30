// 经 USB 音频直驱 DualSense 音圈。
//
// XP-103：从 Sources/VoiceCoil 搬来（设备那一半进平台模块，design.md §1）；VoiceCoilSource 和 VoiceCoilError 留在 VoiceCoil。
// 搬的时候没有改一行逻辑。**这一步是在 Windows 上做的，这个文件没有在 Mac 上编译过。**
//
// 实测事实（macOS，USB）：
//   - 手柄是一个 4 输出声道、48 kHz 的音频设备。声道 1/2（下标 0/1）→ 耳机口或内置扬声器；
//     声道 3/4（下标 2/3）→ 左 / 右音圈。
//   - 只用 AUHAL 输出单元，不用 AVAudioEngine：默认输出一变（比如 AirPods 连上），引擎会离开手柄
//     跟过去（系统日志，2026-12-30）；它取 `outputNode` 时还会先碰一下默认设备。
//   - 设备主音量（element 0）不影响声道 3/4，触感路径不用碰音量。
//   - 音圈没感觉时，先查是否有程序发过「震动选择」0x02（见 OutputReport.swift），不是音量问题。

import AudioToolbox
import CoreAudio
import Foundation
import VoiceCoil

public final class VoiceCoilOutput {
    public private(set) var deviceID: AudioObjectID?
    public private(set) var sampleRate: Double = 48_000
    /// 手柄还在、采样率没变、输出单元在跑；否则调用方重新 `start()`。
    public var isRunning: Bool {
        guard let unit, let deviceID, AudioDevices.alive(deviceID), AudioDevices.sampleRate(deviceID) == sampleRate else { return false }
        var running: UInt32 = 0, size = UInt32(MemoryLayout<UInt32>.size)
        return AudioUnitGetProperty(unit, kAudioOutputUnitProperty_IsRunning, kAudioUnitScope_Global, 0, &running, &size) == noErr && running != 0
    }

    private var unit: AudioUnit?
    private let source: VoiceCoilSource

    public init(source: VoiceCoilSource) {
        self.source = source
    }
    deinit { stop() }

    /// 找设备、建 4 声道输出并启动。已在运行则先停。
    public func start() throws {
        stop()
        guard let device = AudioDevices.dualSenseOutput() else { throw VoiceCoilError.noDevice }
        let channels = AudioDevices.outputChannels(device)
        guard channels >= 4 else { throw VoiceCoilError.notEnoughChannels(channels) }
        guard let rate = AudioDevices.sampleRate(device), rate > 0 else { throw VoiceCoilError.formatUnavailable }

        var kind = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
                                             componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        var made: AudioUnit?
        guard let component = AudioComponentFindNext(nil, &kind), AudioComponentInstanceNew(component, &made) == noErr, let unit = made
        else { throw VoiceCoilError.formatUnavailable }
        var started = false
        defer { if !started { AudioUnitUninitialize(unit); AudioComponentInstanceDispose(unit) } }

        // 初始化之前就指定手柄：默认设备从头到尾不会被打开。
        var id = device
        let status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                          &id, UInt32(MemoryLayout<AudioObjectID>.size))
        guard status == noErr else { throw VoiceCoilError.setDeviceFailed(status) }
        // 每声道一个缓冲区；声道按顺序直通。
        var format = AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
        guard AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                                   &format, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)) == noErr
        else { throw VoiceCoilError.formatUnavailable }
        // `source` 由本对象持有，`stop()` 之后不再有回调。
        var callback = AURenderCallbackStruct(inputProc: voiceCoilRender, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        guard AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                   &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)) == noErr
        else { throw VoiceCoilError.formatUnavailable }
        let ready = AudioUnitInitialize(unit)
        guard ready == noErr else { throw VoiceCoilError.engineStart(String(ready)) }
        let going = AudioOutputUnitStart(unit)
        guard going == noErr else { throw VoiceCoilError.engineStart(String(going)) }
        started = true
        self.unit = unit
        self.deviceID = device
        self.sampleRate = rate
    }

    public func stop() {
        if let unit {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
        }
        unit = nil
        deviceID = nil
    }

    /// 音频线程。
    fileprivate func render(_ frames: Int, _ data: UnsafeMutablePointer<AudioBufferList>) {
        let buffers = UnsafeMutableAudioBufferListPointer(data)
        for b in buffers { if let bytes = b.mData { memset(bytes, 0, Int(b.mDataByteSize)) } }
        guard buffers.count >= 4,
              let audioLeft = buffers[0].mData?.assumingMemoryBound(to: Float.self), let audioRight = buffers[1].mData?.assumingMemoryBound(to: Float.self),
              let coilLeft = buffers[2].mData?.assumingMemoryBound(to: Float.self), let coilRight = buffers[3].mData?.assumingMemoryBound(to: Float.self)
        else { return }
        source.render(frames: frames, coilLeft: coilLeft, coilRight: coilRight, audioLeft: audioLeft, audioRight: audioRight)
    }
}

/// AUHAL 的渲染回调（C 函数指针，不能捕获上下文）。
private func voiceCoilRender(_ context: UnsafeMutableRawPointer, _ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                             _ time: UnsafePointer<AudioTimeStamp>, _ bus: UInt32, _ frames: UInt32,
                             _ data: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
    if let data { Unmanaged<VoiceCoilOutput>.fromOpaque(context).takeUnretainedValue().render(Int(frames), data) }
    return noErr
}

/// Core Audio 设备查询。
public enum AudioDevices {
    /// 名称含「DualSense」且输出声道数 ≥ 4 的设备（USB 连接时才有）。
    public static func dualSenseOutput() -> AudioObjectID? {
        all().first { name($0).localizedCaseInsensitiveContains("dualsense") && outputChannels($0) >= 4 }
    }

    static func alive(_ id: AudioObjectID) -> Bool {
        var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsAlive, mScope: kAudioObjectPropertyScopeGlobal,
                                           mElement: kAudioObjectPropertyElementMain)
        var alive: UInt32 = 0, size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &alive) == noErr && alive != 0
    }

    static func sampleRate(_ id: AudioObjectID) -> Double? {
        var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal,
                                           mElement: kAudioObjectPropertyElementMain)
        var rate: Float64 = 0, size = UInt32(MemoryLayout<Float64>.size)
        return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &rate) == noErr ? rate : nil
    }

    static func all() -> [AudioObjectID] {
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
                                           mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    public static func name(_ id: AudioObjectID) -> String {
        var a = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal,
                                           mElement: kAudioObjectPropertyElementMain)
        // 坑：用泛型读 CFString 会 SIGTRAP，必须按 Unmanaged 读。
        var ref: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &ref) == noErr, let s = ref?.takeRetainedValue() else { return "" }
        return s as String
    }

    public static func outputChannels(_ id: AudioObjectID) -> Int {
        var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: kAudioDevicePropertyScopeOutput,
                                           mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, raw) == noErr else { return 0 }
        return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
            .reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}
