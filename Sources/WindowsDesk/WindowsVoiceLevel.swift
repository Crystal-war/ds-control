// The voice's loudness for the light bar on Windows: the system's default microphone (the controller's own, over USB) while
// dictation runs. The sums are `VoiceLoudness` (DSRuntime). Over Bluetooth the light hears
// the sound that is decoded for the dictation (DesktopFeedback), as on a Mac.
import DSBase
import DSRuntime
import Foundation
import PlatformWindows

package final class WindowsVoiceLevel: @unchecked Sendable {
    package let loudness = VoiceLoudness()
    /// Opening a microphone takes a moment: never on the engine.
    private let queue = DispatchQueue(label: "ds-control.voice-level", qos: .userInitiated)
    private var microphone: WindowsMicrophone?               // `queue`'s
    private let open = Lock(initialState: false)
    /// nil while the microphone is not open (yet, or at all): the light breathes.
    package var level: Float? { open.withLock { $0 } ? loudness.level : nil }

    package func start() {
        queue.async { [self] in
            guard microphone == nil else { return }
            loudness.reset()
            let loudness = loudness, made = WindowsMicrophone(rate: VoiceLoudness.rate) { loudness.take($0) }
            do { try made.start(); microphone = made; open.withLock { $0 = true } } catch { print("语音灯光：麦克风打不开（\(error)）") }
        }
    }
    package func stop() { queue.async { [self] in open.withLock { $0 = false }; microphone?.stop(); microphone = nil; loudness.reset() } }
}
