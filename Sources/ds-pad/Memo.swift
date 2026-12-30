// Memo.swift — design VOICE R2–R4, R11, R12 on this Mac: the microphone, Apple's speech recognition, the player and the m4a
// encoder. The flow and the notes on disk are DSAudio's Memo.swift.

import AVFoundation
import Foundation
import Speech

extension MemoSession {
    @discardableResult func useThisMac() -> MemoSession { use(.thisMac) }
}

enum MemoEncoder {
    @available(macOS 15, *)
    static func m4a(_ wav: URL, _ m4a: URL, done: @escaping (Error?) -> Void) {
        Task {
            var failure: Error?
            do {
                guard let session = AVAssetExportSession(asset: AVURLAsset(url: wav), presetName: AVAssetExportPresetAppleM4A) else { throw MemoError(L10n.t("app.memo.exportM4A.error")) }
                try? FileManager.default.removeItem(at: m4a)
                try await session.export(to: m4a, as: .m4a)
            } catch { failure = error }
            AppEngine.loop.post { [failure] in done(failure) }
        }
    }
}

/// A sample the Audio Queue writes: the notes' 16-bit whole numbers, or floats.
protocol QueueSample { static var flags: AudioFormatFlags { get } }
extension Int16: QueueSample { static var flags: AudioFormatFlags { kLinearPCMFormatFlagIsSignedInteger } }
extension Float: QueueSample { static var flags: AudioFormatFlags { kLinearPCMFormatFlagIsFloat } }

/// One microphone, for everything DS Control records on this Mac: the given one, else the locked one (design R1), else
/// the system input when the lock is off.
///
/// An input-only Audio Queue, not AVAudioEngine: the engine pairs the input with the system output in one aggregate
/// device, so with Bluetooth headphones as the output macOS flips them into the headset profile (24 kHz, both ways)
/// and the engine stalls and stops on the change — recordings came out empty and the Mac's sound went muddy.
/// The queue converts to the rate asked for itself (the notes' 24 kHz mono 16-bit).
final class QueueMicrophone<Sample: QueueSample>: MicrophoneFeed {
    private let rate: Int, device: String?, take: (UnsafeBufferPointer<Sample>) -> Void
    private let thread = DispatchQueue(label: "ds-control.microphone.queue")
    private var queue: AudioQueueRef?
    init(rate: Int, device: String? = nil, take: @escaping (UnsafeBufferPointer<Sample>) -> Void) { self.rate = rate; self.device = device; self.take = take }

    func start() throws {
        // Design 4.2/5: Bluetooth capture moves into DS Control; until then the controller's microphone needs USB.
        if let link=DualSenseHID.connection.transport, link.viaPlugin, !MicrophoneLock.canStartDictation(link) { throw MicrophoneProblem.controllerOverBluetooth }
        let size = UInt32(MemoryLayout<Sample>.size)
        var format = AudioStreamBasicDescription(mSampleRate: Double(rate), mFormatID: kAudioFormatLinearPCM,
                                                 mFormatFlags: Sample.flags | kLinearPCMFormatFlagIsPacked,
                                                 mBytesPerPacket: size, mFramesPerPacket: 1, mBytesPerFrame: size, mChannelsPerFrame: 1, mBitsPerChannel: size * 8, mReserved: 0)
        var made: AudioQueueRef?
        let status = AudioQueueNewInputWithDispatchQueue(&made, &format, 0, thread) { [take] queue, buffer, _, _, _ in
            take(UnsafeRawBufferPointer(start: buffer.pointee.mAudioData, count: Int(buffer.pointee.mAudioDataByteSize)).bindMemory(to: Sample.self))
            AudioQueueEnqueueBuffer(queue, buffer, 0, nil)
        }
        guard status == noErr, let made else { throw MicrophoneProblem.unavailable }
        if let uid = device ?? MicrophoneLock.shared.lockedInput?.uid {
            let bound = made.listen(to: uid)
            guard bound == noErr else { AudioQueueDispose(made, true); throw MicrophoneProblem.refused(String(bound)) }
        }
        for _ in 0..<4 {
            var buffer: AudioQueueBufferRef?
            // 0.1 s per buffer; a named device is heard live by another computer, so 20 ms there.
            let frames = UInt32(device == nil ? rate / 10 : rate / 50)
            if AudioQueueAllocateBuffer(made, frames * size, &buffer) == noErr, let buffer { AudioQueueEnqueueBuffer(made, buffer, 0, nil) }
        }
        let started = AudioQueueStart(made, nil)
        guard started == noErr else { AudioQueueDispose(made, true); throw MicrophoneProblem.refused(String(started)) }
        queue = made
    }
    func stop() {
        if let queue { AudioQueueStop(queue, true); AudioQueueDispose(queue, true) }; queue = nil
        thread.sync {}
    }
    var running: Bool {
        guard let queue else { return false }
        var running: UInt32 = 0, size = UInt32(MemoryLayout<UInt32>.size)
        return AudioQueueGetProperty(queue, kAudioQueueProperty_IsRunning, &running, &size) != noErr || running != 0
    }
}

/// Apple's on-device recognition (macOS 26+), Chinese with English mixed in.
struct AppleTranscriber: Transcriber {
    func transcribe(_ audio: URL, progress: @escaping (TranscribeProgress) -> Void, done: @escaping (Result<Transcript, Error>) -> Void) {
        guard #available(macOS 26, *) else { done(.failure(MemoError(L10n.t("app.memo.transcribe.system.error")))); return }
        progress(TranscribeProgress(stage: L10n.t("app.memo.transcribing.status"), fraction: nil))
        Task {
            let result: Result<Transcript, Error>
            do { result = .success(Transcript(text: try await Self.run(audio), engine: L10n.t("app.memo.engine.apple.name"))) } catch { result = .failure(error) }
            AppEngine.loop.post { done(result) }
        }
    }
    @available(macOS 26, *)
    private static func run(_ audio: URL) async throws -> String {
        if Bundle.main.object(forInfoDictionaryKey: "NSSpeechRecognitionUsageDescription") != nil, SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            _ = await withCheckedContinuation { done in SFSpeechRecognizer.requestAuthorization { done.resume(returning: $0) } }
        }
        let wanted = Locale(identifier: Configuration.live.dictation.memoLocale)   // CFG-CORE: dictation.memoLocale
        let module: any SpeechModule, collect: () async throws -> String
        if let locale = await SpeechTranscriber.supportedLocale(equivalentTo: wanted) {
            let transcriber = SpeechTranscriber(locale: locale, preset: .transcription); module = transcriber
            collect = { try await transcriber.results.reduce(into: "") { $0 += String($1.text.characters) } }
        } else if let locale = await DictationTranscriber.supportedLocale(equivalentTo: wanted) {
            let transcriber = DictationTranscriber(locale: locale, preset: .longDictation); module = transcriber
            collect = { try await transcriber.results.reduce(into: "") { $0 += String($1.text.characters) } }
        } else { throw MemoError(L10n.t("app.memo.transcribe.language.error")) }
        // With no sound at all the analyzer has nothing to finish and the results never end (11-30): say so instead.
        let file = try AVAudioFile(forReading: audio)
        guard file.length > 0 else { throw MemoError(L10n.t("app.memo.transcribe.empty.error")) }
        if let install = try await AssetInventory.assetInstallationRequest(supporting: [module]) { try await install.downloadAndInstall() }
        let analyzer = SpeechAnalyzer(modules: [module])
        async let text = collect()
        if let last = try await analyzer.analyzeSequence(from: file) { try await analyzer.finalizeAndFinish(through: last) } else { await analyzer.cancelAndFinishNow() }
        return try await text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Plays one note's recording (design VOICE R11). Native, so seeking needs nothing from the page's scheme handler.
final class MemoPlayer: MemoPlaying {
    private var player: AVAudioPlayer?
    var name: String?
    /// Set going and not paused: when the player has stopped by itself, back at 0, it played to the end.
    private var going = false
    /// Playback speed, kept from one note to the next.
    private(set) var rate: Float = 1
    func play(_ audio: URL, name: String) throws {
        if self.name != name || player == nil { player = try AVAudioPlayer(contentsOf: audio); player?.enableRate = true; player?.rate = rate; self.name = name }
        player?.play(); going = true
    }
    func setRate(_ rate: Float) { self.rate = min(max(rate, 0.5), 2); player?.rate = self.rate }
    func pause() { player?.pause(); going = false }
    func seek(_ seconds: Double) { if let player { player.currentTime = max(0, min(seconds, player.duration)); going = player.isPlaying } }
    func stop() { player?.stop(); player = nil; name = nil; going = false }
    var status: Any {
        guard let player, let name else { return ["rate": rate] }
        // Played out it stays at the end, as on Windows; playing again starts over.
        let playing = player.isPlaying, position = going && !playing && player.currentTime == 0 ? player.duration : player.currentTime
        return ["name": name, "rate": rate, "playing": playing, "position": (position * 1000).rounded() / 1000, "duration": player.duration]
    }
}
