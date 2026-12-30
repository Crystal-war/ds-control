// BluetoothCapture.swift — the controller's Bluetooth microphone, owned by the App (design 4.2 and 5).
//
// The App is the controller's only HID reader and writer. Apps that record (豆包, 随手记, 语音备忘录) use the system
// device "DualSense Microphone" published by the HAL plug-in; the plug-in's IO reaches here as a lease through the
// root helper (AudioHelper.swift). MIC-GATE (maintainer 2026-12-08): the lease alone opens nothing. The microphone
// opens while the lease lasts and DS Control itself records (`need`, MicrophoneNeed.swift), or while the other Mac
// asks for it. A program that only watches the system input (System Settings' level meter held the device for a day)
// reads silence and no longer keeps 100 microphone frames a second on the link. While it is open:
//
//   Idle → Preparing   seize, audio configuration, microphone open (the write receipt)
//   Preparing          every microphone frame is decoded (Opus, with concealment) into the shared mic ring;
//                      no frame within a second → the open request is sent again, up to four times, then give up
//   → Capturing        CaptureReady, once: the open write succeeded, this session decoded a frame, and the plug-in
//                      delivered audio of this session to its clients (the HAL is really pulling)
//   → Idle             the lease ended: microphone closed, seize released
//
// Threads (BT-CAPTURE D1): the states above change on the main thread; `packet` comes on the HID thread for this
// Mac's controllers and decodes and writes there, under `lock`, so a busy main thread no longer leaves holes in the
// audio. Only the step to Capturing goes back to the main thread.
//
// The 7.5 ms link rhythm is not this capture's: ConnectionRuntime holds it while the App holds a Bluetooth controller.
//
// The voice-coil cues are not played here. They go through the same sender with the microphone bit on, so they
// work in every state; ConnectionRuntime plays the start cue on CaptureReady.
//
// XP-110: shared (DSRuntime, with the connection that owns it). The Opus decoder is injected (`MicFrameDecoder`; the App's is PadCodec's, in
// Sources/ds-pad/BluetoothCodec.swift); the device and the region are the `Port` as before (PAL: `HIDResult`,
// `VirtualAudioDevices`).

import Foundation
import PAL

/// Decodes the controller's microphone reports (Opus, with concealment of lost frames) into 48 kHz mono PCM.
/// Called under the capture's lock, one report at a time.
package protocol MicFrameDecoder: AnyObject {
    func reset()
    /// Decodes one report, handing each run of PCM to `sink`; how many frames were received and how many concealed.
    func push(_ report: [UInt8], _ sink: (UnsafePointer<Float>, UInt32) -> Void) -> (received: Int, concealed: Int)
}

package final class BluetoothCapture {
    package enum State: String { case idle, preparing, capturing }

    /// The device and shared-memory side, injected so tests drive it with fakes.
    package struct Port {
        package var open: () -> HIDResult         // seize, configure, open the microphone; the receipt
        package var reopen: () -> HIDResult       // the open request again
        package var close: () -> Void             // close the microphone, release the seize
        package var begin: () -> UInt64           // start a mic session in the shared region; its start time
        package var pulled: () -> UInt64          // when the plug-in last delivered mic audio
        package var write: (UnsafePointer<Float>, UInt32) -> Void
        package init(open: @escaping () -> HIDResult, reopen: @escaping () -> HIDResult, close: @escaping () -> Void,
                     begin: @escaping () -> UInt64, pulled: @escaping () -> UInt64, write: @escaping (UnsafePointer<Float>, UInt32) -> Void) {
            self.open = open; self.reopen = reopen; self.close = close; self.begin = begin; self.pulled = pulled; self.write = write
        }
    }

    package private(set) var state = State.idle
    /// The plug-in's clients on this Mac, and the other Mac while it drives the controller (multi-mac-forwarding.md):
    /// one capture serves both, so neither closes the microphone under the other.
    package private(set) var local = false, remote = false
    /// MIC-GATE: DS Control itself records now (a dictation it started, a note, the workshop), or did until `needTail` ago.
    package private(set) var needed = false
    /// How long the microphone stays after the App's own recording ended: the last frames are still on their way.
    package static let needTail = 0.5
    package var wanted: Bool { (local && needed) || remote }
    package var available = false { didSet { if available != oldValue { update() } } }
    package var onReady: () -> Void = {}
    package var onEnded: (_ wasReady: Bool) -> Void = { _ in }
    package var log: (String) -> Void = { _ in }
    package var received: Int { lock.withLock { live.received } }
    package var concealed: Int { lock.withLock { live.concealed } }
    /// The other Mac wants the frames too; read on the frames' thread.
    package var forwarding: Bool { lock.withLock { live.remote } }

    /// Also gives the sound that comes in anyway to the light, 48 kHz mono on the frames' thread; it opens and sends nothing.
    package func listen(_ take: ((UnsafeBufferPointer<Float>) -> Void)?) { lock.withLock { listener = take } }
    /// Sound is coming in now.
    package var hearing: Bool { lock.withLock { live.open && live.heard } }

    private let port: Port
    private let tasks: ConnectionTasks, needTasks: ConnectionTasks
    /// The frames' side of the session, with the decoder, under `lock`.
    private struct Live { var open = false, preparing = false, heard = false, remote = false, received = 0, concealed = 0 }
    private let lock = NSLock()
    private var live = Live()
    private var listener: ((UnsafeBufferPointer<Float>) -> Void)?   // under `lock`
    private let decoder: any MicFrameDecoder
    private var started: UInt64 = 0, reopens = 0, gaveUp = false   // main thread
    private var heard: Bool { lock.withLock { live.heard } }

    package init(port: Port, decoder: any MicFrameDecoder, scheduler: ConnectionScheduler = .live) {
        self.port = port; self.decoder = decoder; tasks = ConnectionTasks(scheduler); needTasks = ConnectionTasks(scheduler)
    }

    /// The plug-in's clients need the microphone (true) or no longer do.
    package func lease(_ on: Bool) { set(local: on, remote: remote, needed: needed) }
    /// The other Mac needs the microphone (true) or no longer does.
    package func remoteLease(_ on: Bool) { set(local: local, remote: on, needed: needed) }
    /// MIC-GATE: DS Control itself records (true) or stopped (false; the microphone stays for `needTail`).
    package func need(_ on: Bool) {
        needTasks.cancel()
        if on { set(local: local, remote: remote, needed: true) }
        else if needed { needTasks.add(Self.needTail) { [weak self] in
            guard let self else { return }
            self.set(local: self.local, remote: self.remote, needed: false)
        } }
    }
    private func set(local: Bool, remote: Bool, needed: Bool) {
        let newly = (local && !self.local) || (remote && !self.remote) || (needed && !self.needed)
        guard local != self.local || remote != self.remote || needed != self.needed else { return }
        self.local = local; self.remote = remote; self.needed = needed
        lock.withLock { live.remote = remote }
        // A new request tries again after a give-up: a client that keeps the device open would otherwise never get
        // the microphone back.
        if newly || !wanted { gaveUp = false }
        update()
    }

    /// The controller went away: its HID handle already closed the microphone. Nothing is written.
    package func deviceGone() {
        available = false
    }

    private func update() {
        if wanted && available && !gaveUp && state == .idle { begin() }
        else if (!wanted || !available) && state != .idle { end(write: available) }
    }

    private func begin() {
        let receipt = port.open()
        guard receipt == HIDCode.success else {
            log("蓝牙收音未开始：打开手柄麦克风失败 0x\(String(UInt32(bitPattern: receipt), radix: 16))")
            gaveUp = true; port.close(); return
        }
        reopens = 0
        lock.withLock {
            decoder.reset()
            live = Live(open: true, preparing: true, remote: remote)
            started = port.begin()
        }
        state = .preparing
        armReopen()
    }

    private func armReopen() {
        tasks.cancel()
        tasks.add(1.0) { [weak self] in
            guard let self, self.state == .preparing, !self.heard else { return }
            guard self.reopens < 4 else {
                self.log("蓝牙收音未开始：手柄麦克风没有声音数据")
                self.gaveUp = true; self.end(write: true); return
            }
            self.reopens += 1
            _ = self.port.reopen()
            self.armReopen()
        }
    }

    private func end(write: Bool) {
        let wasReady = state == .capturing
        lock.withLock { live.open = false; live.preparing = false }
        tasks.cancel(); state = .idle
        if write { port.close() }
        onEnded(wasReady)
    }

    /// A microphone input report (`BluetoothReport.isMicrophone`), on any thread.
    package func packet(_ bytes: [UInt8]) {
        lock.lock()
        guard live.open else { lock.unlock(); return }
        let result = decoder.push(bytes) { [port, listener] pcm, frames in
            port.write(pcm, frames)
            listener?(UnsafeBufferPointer(start: pcm, count: Int(frames)))
        }
        live.received += result.received; live.concealed += result.concealed
        if result.received > 0 { live.heard = true }
        let preparing = live.preparing
        lock.unlock()
        if preparing { onMainThread { [weak self] in self?.settle() } }
    }
    /// 48 kHz microphone PCM from a USB controller on another Mac (multi-mac-forwarding.md): no decoding.
    package func pcm(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        let preparing: Bool? = lock.withLock {
            guard live.open else { return nil }
            samples.withUnsafeBufferPointer { port.write($0.baseAddress!, UInt32($0.count)); listener?($0) }
            live.received += samples.count / 960; live.heard = true
            return live.preparing
        }
        if preparing == true { onMainThread { [weak self] in self?.settle() } }
    }
    /// Main thread.
    private func settle() {
        if state == .preparing, heard, port.pulled() > started {
            state = .capturing; tasks.cancel()
            lock.withLock { live.preparing = false }
            onReady()
        }
    }
}

/// Runs `work` now on the main thread, or soon on it from any other.
package func onMainThread(_ work: @escaping () -> Void) {
    AppEngine.loop.onEngine(work)
}
