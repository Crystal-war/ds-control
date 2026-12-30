// VoiceLoudness.swift — how loud the voice is, 0…1, for the light bar that follows it while dictating. The sums were
// ds-pad's VoiceLevel.swift. Over USB both systems feed it 48 kHz mono from their own microphone (`VoiceLevel`,
// `WindowsVoiceLevel`); over Bluetooth it hears the sound `BluetoothCapture` decodes for the dictation anyway.
import DSBase
import DSConfig
import Foundation

package final class VoiceLoudness: @unchecked Sendable {
    package static let rate = 48_000, block = 480            // 10 ms: it follows the syllables

    /// Two poles, two zeros (RBJ); one of each kind keeps the band of speech, 300 to 3400 Hz.
    private struct Filter {
        private var b0: Float, b1: Float, b2: Float, a1: Float, a2: Float
        private var x1: Float = 0, x2: Float = 0, y1: Float = 0, y2: Float = 0
        init(above: Bool, _ frequency: Float) {
            let w = 2 * Float.pi * frequency / Float(VoiceLoudness.rate), c = cos(w), alpha = sin(w) / (2 * 0.7071), a0 = 1 + alpha
            let side = above ? (1 + c) / 2 / a0 : (1 - c) / 2 / a0
            b0 = side; b1 = (above ? -2 : 2) * side; b2 = side
            a1 = -2 * c / a0; a2 = (1 - alpha) / a0
        }
        mutating func pass(_ x: Float) -> Float {
            let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            x2 = x1; x1 = x; y2 = y1; y1 = y
            return y
        }
    }
    private struct State {
        var high = Filter(above: true, 300), low = Filter(above: false, 3400)
        var sum: Float = 0, count = 0, smoothed: Float = 0
        /// The room's own noise, kept from one dictation to the next.
        var noise: Float?
        var gate: Float = 8, range: Float = 20, fixed: (floor: Float, ceiling: Float)?
    }
    private let state = Lock(initialState: State())
    package init() {}

    package var level: Float { state.withLock { $0.smoothed } }

    /// `light.meter`: the gate and range above the noise floor; a floor or a ceiling switches to the fixed range.
    package func apply(_ light: Configuration.Light) {
        state.withLock {
            $0.gate = Float(light.gateDB); $0.range = Float(light.rangeDB)
            $0.fixed = light.floorDB == nil && light.ceilDB == nil ? nil : (Float(light.floorDB ?? -58), Float(light.ceilDB ?? -26))
        }
    }
    /// A recording begins or ended.
    package func reset() {
        state.withLock {
            $0.high = Filter(above: true, 300); $0.low = Filter(above: false, 3400)
            $0.sum = 0; $0.count = 0; $0.smoothed = 0
        }
    }

    package func take(_ samples: UnsafeBufferPointer<Float>) { state.withLock { s in for sample in samples { Self.add(sample, &s) } } }
    package func take(_ samples: UnsafeBufferPointer<Int16>) { state.withLock { s in for sample in samples { Self.add(Float(sample) / 32768, &s) } } }

    private static func add(_ sample: Float, _ s: inout State) {
        let y = s.low.pass(s.high.pass(sample))
        s.sum += y * y; s.count += 1
        guard s.count == block else { return }
        let db = 20 * log10(max((s.sum / Float(block)).squareRoot(), 1e-7)), norm: Float
        s.sum = 0; s.count = 0
        if let fixed = s.fixed {
            norm = (db - fixed.floor) / (fixed.ceiling - fixed.floor)
        } else {
            // Down to the pauses quickly, up while somebody speaks only by about 0.2 dB a second.
            // Digital silence is no room: a floor learned from it would keep the light full for minutes.
            let quiet = max(db, -75), noise = s.noise.map { quiet < $0 ? $0 + (quiet - $0) * 0.1 : $0 + 0.002 } ?? quiet
            s.noise = noise
            norm = (db - noise - s.gate) / s.range
        }
        let bounded = min(1, max(0, norm))
        s.smoothed += (bounded - s.smoothed) * (bounded > s.smoothed ? 0.9 : 0.25)
    }
}
