import Foundation

/// What this Mac does for the app's work besides the controller and the window (DSApp's AppWork.swift).
extension WorkParts {
    static let thisMac: WorkParts = WorkParts(
        notes: .thisMac, clips: .thisMac, coilSounds: .thisMac, wheelPictures: .init(pick: { WheelImages.panel() }, app: { WheelImages.onThisMac($0) }),
        setup: .thisMac, microphoneLock: MicrophoneLock.shared, reminderVoices: { ReminderVoice.folder() })
}

extension NoteParts {
    static let thisMac: NoteParts = {
        let encoder: Part<(_ wav: URL, _ m4a: URL, _ done: @escaping (Error?) -> Void) -> Void>
        if #available(macOS 15, *) { encoder = .here({ MemoEncoder.m4a($0, $1, done: $2) }) } else { encoder = .absent(because: "the export to m4a came with macOS 15") }
        return NoteParts(
            microphone: { QueueMicrophone<Int16>(rate: $0, take: $1) }, player: { MemoPlayer() }, transcriber: { AppleTranscriber() }, encoder: encoder,
            tracker: { IssueTracker.run($0, $1, input: $2, directory: $3, done: $4) }, agents: { MemoTidyAgents.live() },
            launch: { agent, prompt, model, effort in
                MemoTidyAgents.live().launch(agent, prompt: prompt, model: model, effort: effort).map { .init(executable: $0.executable, arguments: $0.arguments, environment: $0.environment) }
            }, start: { try MemoTidyRunner.spawn($0, directory: $1, log: $2, exit: $3) })
    }()
}
