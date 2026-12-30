// Recorders.swift — what DS Control records itself, on every system (ONE-DEV 4.4): a note straight to disk, a workshop clip in
// memory, the level strip of both, and noticing that the microphone went. A system hands over only a `Microphone`.
//
// macOS: ds-pad/Memo.swift (an input-only Audio Queue, for both). Windows:
// WindowsDesk/WindowsControllerMicrophone.swift (WASAPI, or the controller's own over Bluetooth).
import DSBase
import DSConfig
import DSRuntime
import Foundation
import PAL

/// One recording's sound from the system: mono at the rate asked for, in blocks, on some thread of the source's.
package protocol MicrophoneFeed: AnyObject {
    /// False once the sound ended without `stop`: the microphone is gone.
    var running: Bool { get }
    /// How long its first sound may take before the microphone counts as gone.
    var firstSoundLimit: TimeInterval { get }
    /// Throws a `MicrophoneProblem`.
    func start() throws
    /// Nothing is taken after this returns.
    func stop()
}
extension MicrophoneFeed { package var firstSoundLimit: TimeInterval { NoteRecorder.silentLimit } }
package typealias Microphone<Sample> = (_ rate: Int, _ take: @escaping (UnsafeBufferPointer<Sample>) -> Void) -> any MicrophoneFeed

/// Why the sound did not start.
package enum MicrophoneProblem: Error, Equatable {
    /// There is none, or it takes no such format.
    case unavailable
    /// The system said no, in its words.
    case refused(String)
    /// The controller's microphone over Bluetooth needs the DualSense input chosen.
    case controllerOverBluetooth

    fileprivate static func text(_ error: Error, overBluetooth: String) -> String {
        switch error as? MicrophoneProblem {
        case .unavailable: L10n.t("app.microphone.unavailable.error")
        case .refused(let why): L10n.t("app.microphone.openFailed.error", ["error": why])
        case .controllerOverBluetooth: L10n.t(overBluetooth)
        case nil: L10n.t("app.microphone.openFailed.error", ["error": error.localizedDescription])
        }
    }
}

/// F1: tells once when a recording ends without having been stopped.
private final class MicrophoneWatch {
    private var timer: Cancellation?, lost: ((RecordingStop) -> Void)?
    func call(_ lost: @escaping (RecordingStop) -> Void) { self.lost = lost }
    func start(_ here: @escaping () -> Bool) {
        timer = AppEngine.loop.schedule(after: 0.5, repeating: 0.5) { [weak self] in
            guard let self, !here(), let lost = self.lost else { return }
            self.stop(); lost(.deviceLost)
        }
    }
    func stop() { timer?.cancel(); timer = nil; lost = nil }
}

/// A note's recording, straight to disk: what was written before a crash stays playable (`WAV.repair`).
package final class NoteRecorder: RecordingSource {
    /// No sound for this long while recording: the input is gone (a stalled one does not always say so).
    package static let silentLimit: TimeInterval = 3
    private struct Heard { var cells: [Int] = [], carry: (count: Int, top: Int16) = (0, 0), last: Date, any = false }
    private let microphone: Microphone<Int16>, heard = Lock(initialState: Heard(last: .distantPast))
    private let writer = DispatchQueue(label: "ds-control.memo.writer"), watching = MicrophoneWatch()
    private var feed: (any MicrophoneFeed)?, handle: FileHandle?, file: URL?
    package init(_ microphone: @escaping Microphone<Int16>) { self.microphone = microphone }

    package func start(to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: file.path, contents: WAV.header(dataBytes: 0)) else { throw MemoError(L10n.t("app.memo.createFile.error")) }
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        heard.withLock { $0 = Heard(last: AppEngine.clock.wallNow) }
        let feed = microphone(WAV.rate) { [heard, writer] samples in
            guard !samples.isEmpty else { return }
            let bytes = Data(buffer: samples)
            // The disk waits elsewhere than on the sound's thread.
            writer.async { try? handle.write(contentsOf: bytes) }
            let now = AppEngine.clock.wallNow
            heard.withLock { $0.cells += SoundPeaks.cells(UnsafeRawBufferPointer(samples), rate: WAV.rate, carry: &$0.carry); $0.last = now; $0.any = true }
        }
        do { try feed.start() } catch {
            // Nothing was recorded: no empty note is left behind.
            try? handle.close()
            try? FileManager.default.removeItem(at: file)
            throw MemoError(MicrophoneProblem.text(error, overBluetooth: "app.memo.bluetoothInput.error"))
        }
        self.feed = feed; self.handle = handle; self.file = file
        watching.start { [weak feed, heard] in
            guard let feed else { return true }
            let (last, any) = heard.withLock { ($0.last, $0.any) }
            return feed.running && AppEngine.clock.wallNow.timeIntervalSince(last) <= (any ? Self.silentLimit : feed.firstSoundLimit)
        }
    }
    package func stop() {
        watching.stop()
        feed?.stop(); feed = nil
        writer.sync {}
        try? handle?.close(); handle = nil
        if let file { WAV.repair(file) }
        file = nil
    }
    package func peaks(from: Int) -> [Int] { heard.withLock { from < $0.cells.count ? Array($0.cells[max(0, from)...]) : [] } }
    package func watch(_ lost: @escaping (RecordingStop) -> Void) { watching.call(lost) }
}

/// The workshop's recording, kept in memory: 48 kHz mono, at most `Assets.rawSeconds`.
package final class ClipRecorder: WorkshopRecording {
    private let microphone: Microphone<Float>, samples = Lock(initialState: [Float]()), watching = MicrophoneWatch()
    private var feed: (any MicrophoneFeed)?
    package init(_ microphone: @escaping Microphone<Float>) { self.microphone = microphone }

    package func start() throws {
        let cap = Int(Assets.rawSeconds * WorkshopAudio.rate)
        let feed = microphone(Int(WorkshopAudio.rate)) { [samples] block in
            samples.withLock { all in all += block.prefix(max(0, cap - all.count)) }
        }
        do { try feed.start() } catch { throw WorkshopError(MicrophoneProblem.text(error, overBluetooth: "app.workshop.bluetoothInput.error")) }
        self.feed = feed
        watching.start { [weak feed] in feed?.running ?? true }
    }
    package var seconds: Double? { Double(samples.withLock { $0.count }) / WorkshopAudio.rate }
    package func peaks(from: Int) -> [Int] {
        // Whole cells only: a cell sent half full would stay as it was then.
        let slice = samples.withLock { all -> [Float] in
            let start = max(0, from) * WorkshopAudio.cell, end = all.count / WorkshopAudio.cell * WorkshopAudio.cell
            return start < end ? Array(all[start..<end]) : []
        }
        return WorkshopAudio.summary(slice).peak
    }
    package func watch(_ lost: @escaping (RecordingStop) -> Void) { watching.call(lost) }
    package func stop() -> [Float] {
        watching.stop()
        feed?.stop(); feed = nil
        return samples.withLock { $0 }
    }
}
