/// The controller's own USB microphone for the other computer (DSApp's OtherMicrophone cuts it up and sends it).
enum HandoffMicrophone {
    private struct Failure: Error, CustomStringConvertible { let description: String }
    /// 48 kHz mono, off the main thread, until cancelled.
    static func open(_ take: @escaping ([Float]) -> Void) throws -> Cancellation {
        guard let device = MicrophoneLock.shared.cableInput else { throw Failure(description: L10n.t("app.handoffMicrophone.notFound.error")) }
        let microphone = QueueMicrophone<Float>(rate: 48000, device: device.uid) { take(Array($0)) }
        do { try microphone.start() } catch {
            if case .refused(let status)? = error as? MicrophoneProblem { throw Failure(description: L10n.t("app.handoffMicrophone.switchFailed.error", ["status": status])) }
            throw Failure(description: L10n.t("app.handoffMicrophone.noInput.error"))
        }
        return Cancellation { microphone.stop() }
    }
}
