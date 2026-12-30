// The USB voice coils, played by the program `ds-control-coils` (why: its main.swift). This side starts it and talks to it.

import Foundation
import VoiceCoil

public final class MacCoilHelper {
    struct Problem: Error, CustomStringConvertible { let description: String }
    /// Every write: a sound can be longer than a pipe holds, and the caller must not wait for it.
    private let writes = DispatchQueue(label: "ds-control.coil-helper.write", qos: .userInteractive)
    private let lock = NSLock()
    private var process: Process?, to: FileHandle?, from: FileHandle?   // under `lock`

    public init() {}

    /// In the App a bundle of its own; next to the program when it was only built (`swift run`).
    static var program: URL {
        let packaged = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/DS Control Coils.app/Contents/MacOS/ds-control-coils")
        if FileManager.default.isExecutableFile(atPath: packaged.path) { return packaged }
        return (Bundle.main.executableURL ?? Bundle.main.bundleURL).deletingLastPathComponent().appendingPathComponent("ds-control-coils")
    }

    /// Asks the helper; waits for Core Audio as long as it does. `start` and `running` are called on one queue.
    public var running: Bool { ask(.isRunning) == "1" }
    public func start() throws {
        try launch()
        guard let problem = ask(.start) else { end(); throw Problem(description: "ds-control-coils ended") }
        guard problem.isEmpty else { throw Problem(description: problem) }
    }
    /// Any thread; returns at once. Nothing is kept for a helper that is not there.
    public func send(_ command: SynthCommand) {
        switch command {
        case let .play(id, L, R, loop, bus): write(.play(id: id, L: L, R: R, loop: loop, bus))
        case let .stop(id): write(.stop(id: id))
        default: assertionFailure("CoilWire has no such request")
        }
    }

    private func launch() throws {
        if lock.withLock({ process?.isRunning == true }) { return }
        end()
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = Self.program
        process.standardInput = input; process.standardOutput = output; process.standardError = FileHandle.nullDevice
        // A helper that is gone must not take the App with it (SIGPIPE).
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        lock.withLock { self.process = process; to = input.fileHandleForWriting; from = output.fileHandleForReading }
    }
    /// Its stdin closes with the last handle, and it ends by itself.
    private func end() { lock.withLock { process = nil; to = nil; from = nil } }

    private func write(_ request: CoilWire.Request) {
        guard let to = lock.withLock({ to }) else { return }
        writes.async { try? to.write(contentsOf: CoilWire.frame(request)) }
    }
    private func ask(_ request: CoilWire.Request) -> String? {
        guard let from = lock.withLock({ from }) else { return nil }
        write(request)
        return CoilWire.text { count in
            var all = Data()
            while all.count < count {
                guard let more = try? from.read(upToCount: count - all.count), !more.isEmpty else { return nil }
                all.append(more)
            }
            return all
        }
    }
}
