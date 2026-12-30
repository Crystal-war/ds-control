// ds-control-coils: plays DS Control's sounds on the controller's USB voice coils, and does nothing else.
//
// Why a process of its own: macOS decides which app takes AirPods from a phone app by app, whatever devices it uses. One
// that only plays or only records stays below a phone that plays music; one that does both goes above it. The coil output
// is always open over USB, so it must not be in the app that records notes and listens for the light (Luna 2026-12-30).
//
// DS Control starts it, talks to it over stdin and stdout (`CoilWire`), and its end closes stdin, which ends this too.

import Foundation
import PlatformMac
import VoiceCoil

signal(SIGPIPE, SIG_IGN)
let synth = HapticSynth(), output = VoiceCoilOutput(source: synth)
let input = FileHandle.standardInput, answers = FileHandle.standardOutput

func read(_ count: Int) -> Data? {
    var all = Data()
    while all.count < count {
        guard let more = try? input.read(upToCount: count - all.count), !more.isEmpty else { return nil }
        all.append(more)
    }
    return all
}
func answer(_ text: String) { do { try answers.write(contentsOf: CoilWire.answer(text)) } catch { exit(0) } }

while let request = CoilWire.request(read) {
    switch request {
    case .isRunning: answer(output.isRunning ? "1" : "")
    case .start: do { try output.start(); answer("") } catch { answer("\(error)") }
    case let .play(id, L, R, loop, bus): synth.send(.play(id: id, L: L, R: R, loop: loop, bus))
    case let .stop(id): synth.send(.stop(id: id))
    }
}
output.stop()
exit(0)
