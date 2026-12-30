// DualSenseHID.swift — 直接用 HID 输出报告控制 USB / 蓝牙 DualSense
//
// 为什么不用 GameController 的 API:
//   · 灯条:系统可能占着灯条颜色,GCDeviceLight 不一定生效
//   · 自适应扳机:实测(logs/trigger-test.log)在 macOS 27 上 GCDualSenseAdaptiveTrigger 的
//     setMode… 调用后 mode/status 读回始终为 0,手感也没有变化;而 HID 直写四种效果都能感觉到。
//
// 报告的字节和合成在 DSRuntime 的 PadOutput.swift；这里是这台 Mac 上的那一只手柄，和它各处用的名字。

import AppKit
import Foundation
import PlatformMac   // MacCoilHelper
import VoiceCoil

// `HIDInputReport`, `HIDEndpoint` and `HIDSystem` are PAL's since XP-107 (Sources/PAL/HID.swift), with the system's
// own types taken out: a result is a `HIDResult` (on macOS the same 32 bits as `IOReturn`), a report's kind a
// `HIDReportKind`. Their macOS half (IOHIDManager on its own thread) is PlatformMac's MacHID.swift;
// `HIDSystem.live()` is DSRuntime's LiveControllers.swift.
// `HIDConnection` (choosing, holding and writing to one controller) is DSRuntime's since XP-107.

enum DualSenseHID {
    static var connection: HIDConnection = HIDConnection(system:.combined(.live(),Handoff.shared.pad.system))
    static let output: PadOutput = PadOutput.app(connection: { connection })
    static var makeHaptics: (ConnectionScheduler) -> HapticPlayback { get { output.makeHaptics } set { output.makeHaptics = newValue } }
    static var haptics: HapticPlayback { output.haptics }
    static var isUSB: Bool { ready && connection.transport == .usb }
    static var ready: Bool { output.ready }
    @discardableResult static func setup(verbose: Bool=true) -> Bool { connection.start(); return ready }
    @discardableResult static func commitHaptics(_ frame: HapticFrame) -> Bool { output.commitHaptics(frame) }
    static func clearTransientState() { output.clear() }
    static func blankReport() -> [UInt8] { PadOutput.blankReport() }
    @discardableResult static func routeSpeaker(_ route: SpeakerRoute) -> HIDResult { output.routeSpeaker(route) }
    @discardableResult static func setLightbar(r: UInt8, g: UInt8, b: UInt8) -> HIDResult { output.setLightbar(r: r, g: g, b: b) }

    /// This Mac's side of the controller (DSApp's AppParts.swift).
    static let parts: ControllerParts = ControllerParts(
        hid: { connection }, output: output, desk: { Desktop.control }, foreground: BundledForeground(),
        details: { HandBack.describe(NSWorkspace.shared.frontmostApplication) },
        coils: { _ in
            let helper = MacCoilHelper()
            return .init(start: { try helper.start() }, running: { helper.running }, send: { helper.send($0) })
        }, microphoneAllowed: { MicrophoneAccess.allowed }, peer: Handoff.thisMac)

    /// Where the parts of the program that stand alone get what they need. `main` calls it first; without it they are silent.
    static func wire() {
        parts.wire()
        HIDStats.diagnostics.stop = { SessionAvailability.shared.stopDiagnostics() }
        HIDStats.diagnostics.summary = { SessionAvailability.shared.diagnosticSummary }
        WorkParts.thisMac.wire()
    }
}

extension PhysicalConfirm.Environment {
    static var live: Self { .live(connection: { DualSenseHID.connection }, forwarding: { Handoff.shared.forwarding }) }
}

enum HIDTrigger {
    @discardableResult static func apply(_ effect: TriggerEffect, side: TriggerSide) -> HIDResult { DualSenseHID.output.apply(effect, side: side) }
}
