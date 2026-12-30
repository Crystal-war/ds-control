// Workshop.swift — Workshop's 语音剪辑 on this Mac: the microphone, the panels and the player. What it does with them is
// DSAudio's Workshop.swift.

import AppKit
import AVFoundation
import Foundation
import PlatformHost
import UniformTypeIdentifiers

// MARK: - The live hardware

enum MicrophoneAccess {
    /// Whether the system lets the App use the microphone (not asked yet counts as yes: starting asks).
    static var allowed: Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) { case .denied, .restricted: return false; default: return true }
    }
}

extension ClipParts {
    private static var player: AVAudioPlayer?
    static let thisMac: ClipParts = ClipParts(
        pick: {
            let panel = NSOpenPanel(); panel.canChooseFiles = true; panel.canChooseDirectories = false; panel.allowsMultipleSelection = true
            panel.allowedContentTypes = [.audio]; panel.prompt = L10n.t("app.workshop.import.action")
            return panel.runModal() == .OK ? panel.urls : []
        },
        dropped: {
            (NSPasteboard(name: .drag).readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        },
        outputs: PlatformHost.outputDevices,
        play: { clip, device in
            guard let player = try? AVAudioPlayer(data: WorkshopAudio.wav(clip)) else { return 0 }
            if let device {
                // Only one that is there: AVAudioPlayer does not say so when it is not.
                guard PlatformHost.outputDevices().contains(where: { $0.uid == device }) else { return 0 }
                player.currentDevice = device
            }
            Self.player = player
            return player.play() ? player.duration : 0
        },
        stop: { Self.player?.stop(); Self.player = nil },
        microphone: { QueueMicrophone<Float>(rate: $0, take: $1) })
}
