import DSAudio
import DSConfig
import PAL
import XCTest
@testable import DSRuntime
@testable import DSTesting

/// The capture session (Sources/ds-pad/BluetoothCapture.swift) over a fake device and region.
final class BluetoothCaptureTests: XCTestCase {
    final class Fake {
        var calls: [String] = [], receipt = HIDCode.success, pulled: UInt64 = 0
        private let written = NSLock(); private var _frames = 0
        var frames: Int { written.lock(); defer { written.unlock() }; return _frames }
        var port: BluetoothCapture.Port {
            .init(open: { self.calls.append("open"); return self.receipt },
                  reopen: { self.calls.append("reopen"); return HIDCode.success },
                  close: { self.calls.append("close") },
                  begin: { self.calls.append("begin"); return 100 },
                  pulled: { self.pulled },
                  write: { _, n in self.written.lock(); self._frames += Int(n); self.written.unlock() })
        }
    }
    let clock = ConnectionClock(), fake = Fake()
    var capture: BluetoothCapture!, ready = 0, ended: [Bool] = []

    override func setUp() {
        capture = BluetoothCapture(port: fake.port, decoder: PadMicDecoder(), scheduler: clock.scheduler)
        capture.onReady = { self.ready += 1 }; capture.onEnded = { self.ended.append($0) }
        capture.need(true)   // MIC-GATE: DS Control is recording, as in every test that does not say otherwise
    }

    /// Luna 2026-12-30: over Bluetooth the light follows the voice too, from the frames that come for the dictation: it opens
    /// and sends nothing of its own.
    func testTheLightHearsTheFramesThatComeAnyway() {
        var heard = 0
        capture.listen { heard += $0.count }
        capture.available = true; XCTAssertFalse(capture.hearing)
        capture.lease(true); let calls = fake.calls
        capture.packet(MicPacket.make(counter: 1)); capture.packet(MicPacket.make(counter: 2))
        XCTAssertGreaterThan(heard, 0); XCTAssertEqual(heard, fake.frames, "what the dictation gets"); XCTAssertTrue(capture.hearing)
        XCTAssertEqual(fake.calls, calls)
        capture.listen(nil); let before = heard
        capture.packet(MicPacket.make(counter: 3)); XCTAssertEqual(heard, before); XCTAssertGreaterThan(fake.frames, heard)
        capture.lease(false); XCTAssertFalse(capture.hearing)
    }

    /// MIC-GATE (hardware 2026-12-08): System Settings' Sound pane kept the system input open for a day, so the
    /// controller sent 100 microphone frames a second and its control reports fell to 33 a second. A lease alone
    /// opens nothing; the microphone opens when DS Control itself starts to record, and closes a moment after it stops.
    func testALeaseAloneOpensNothingUntilDSControlItselfRecords() {
        capture.need(false); clock.advance(BluetoothCapture.needTail)
        capture.available = true; capture.lease(true)
        XCTAssertEqual(fake.calls, [], "a program watching the system input"); XCTAssertEqual(capture.state, .idle)
        clock.advance(60); XCTAssertEqual(fake.calls, [])
        capture.need(true)
        XCTAssertEqual(fake.calls, ["open", "begin"]); XCTAssertEqual(capture.state, .preparing)
        capture.need(false); XCTAssertEqual(capture.state, .preparing, "the last frames are still on their way")
        clock.advance(BluetoothCapture.needTail)
        XCTAssertEqual(fake.calls.last, "close"); XCTAssertEqual(capture.state, .idle)
        capture.lease(false); capture.lease(true); XCTAssertEqual(capture.state, .idle, "the watcher came back: still nothing")
    }

    func testRecordingAgainWithinTheTailKeepsTheMicrophoneOpen() {
        capture.available = true; capture.lease(true)
        capture.need(false); clock.advance(BluetoothCapture.needTail / 2); capture.need(true)
        clock.advance(5 * BluetoothCapture.needTail)
        XCTAssertFalse(fake.calls.contains("close")); XCTAssertEqual(fake.calls.filter { $0 == "open" }.count, 1)
    }

    /// The other Mac gates its own recording; what it asks for is opened as before.
    func testTheOtherMacsRequestIsNotGatedHere() {
        capture.need(false); clock.advance(BluetoothCapture.needTail)
        capture.available = true; capture.remoteLease(true)
        XCTAssertEqual(fake.calls, ["open", "begin"])
        capture.lease(true); capture.remoteLease(false)
        XCTAssertEqual(fake.calls.last, "close", "this Mac's watcher does not keep it open"); XCTAssertEqual(capture.state, .idle)
    }

    func testANewRecordingTriesAgainAfterAGiveUp() {
        capture.available = true; capture.lease(true)
        clock.advance(5.5); XCTAssertEqual(capture.state, .idle, "given up: the microphone stayed silent")
        capture.need(false); clock.advance(BluetoothCapture.needTail); capture.need(true)
        XCTAssertEqual(fake.calls.filter { $0 == "open" }.count, 2); XCTAssertEqual(capture.state, .preparing)
    }

    func testReadyNeedsADecodedFrameAndTheHALPullingThisSession() {
        capture.packet(MicPacket.make(counter: 1)); XCTAssertEqual(fake.frames, 0, "idle ignores the microphone")
        capture.lease(true); XCTAssertEqual(fake.calls, [], "no controller yet")
        capture.available = true
        XCTAssertEqual(fake.calls, ["open", "begin"]); XCTAssertEqual(capture.state, .preparing)
        fake.pulled = 50; capture.packet(MicPacket.make(counter: 1))
        XCTAssertGreaterThan(fake.frames, 0); XCTAssertEqual(ready, 0, "pulled before this session began")
        fake.pulled = 150; capture.packet(MicPacket.make(counter: 2))
        XCTAssertEqual(ready, 1); XCTAssertEqual(capture.state, .capturing)
        capture.packet(MicPacket.make(counter: 3)); XCTAssertEqual(ready, 1)
        clock.advance(10); XCTAssertFalse(fake.calls.contains("reopen"))
        capture.lease(false)
        XCTAssertEqual(fake.calls.last, "close"); XCTAssertEqual(ended, [true]); XCTAssertEqual(capture.state, .idle)
    }

    func testASilentMicrophoneIsReopenedFourTimesThenLeftUntilTheLeaseEnds() {
        capture.available = true; capture.lease(true)
        clock.advance(4.5)
        XCTAssertEqual(fake.calls.filter { $0 == "reopen" }.count, 4); XCTAssertEqual(capture.state, .preparing)
        clock.advance(1)
        XCTAssertEqual(capture.state, .idle); XCTAssertEqual(fake.calls.last, "close"); XCTAssertEqual(ended, [false])
        capture.available = false; capture.available = true
        XCTAssertEqual(fake.calls.filter { $0 == "open" }.count, 1, "given up for this lease")
        capture.lease(false); capture.lease(true)
        XCTAssertEqual(fake.calls.filter { $0 == "open" }.count, 2)
        XCTAssertEqual(clock.active, 1)
    }

    func testAFailedOpenReleasesAndWaitsForTheNextLease() {
        fake.receipt = HIDCode.exclusive
        capture.available = true; capture.lease(true)
        XCTAssertEqual(fake.calls, ["open", "close"]); XCTAssertEqual(capture.state, .idle); XCTAssertEqual(clock.active, 0)
        fake.receipt = HIDCode.success
        capture.lease(false); capture.lease(true); XCTAssertEqual(capture.state, .preparing)
    }

    func testAControllerThatLeftIsNotWrittenTo() {
        capture.available = true; capture.lease(true); fake.calls = []
        capture.deviceGone()
        XCTAssertEqual(fake.calls, []); XCTAssertEqual(capture.state, .idle); XCTAssertEqual(clock.active, 0)
        capture.available = true; XCTAssertEqual(fake.calls.last, "begin", "the lease still stands")
    }

    /// Hardware 2026-11-19: dictation on the other Mac closed the microphone under 豆包 on this one, which then
    /// heard silence. Both now lease the one capture; it closes only when neither needs it.
    func testThisMacAndTheOtherShareOneCapture() {
        capture.available = true
        capture.lease(true); capture.remoteLease(true)
        XCTAssertEqual(fake.calls.filter { $0 == "open" }.count, 1)
        capture.remoteLease(false); XCTAssertEqual(capture.state, .preparing, "this Mac still records")
        XCTAssertFalse(fake.calls.contains("close"))
        capture.remoteLease(true); capture.lease(false); XCTAssertNotEqual(capture.state, .idle, "the other Mac still records")
        capture.remoteLease(false)
        XCTAssertEqual(fake.calls.last, "close"); XCTAssertEqual(capture.state, .idle)
    }

    func testANewRequestTriesAgainAfterAGiveUpWhileAClientKeepsTheDeviceOpen() {
        capture.available = true; capture.lease(true)
        clock.advance(5.5); XCTAssertEqual(capture.state, .idle)
        capture.remoteLease(true)
        XCTAssertEqual(fake.calls.filter { $0 == "open" }.count, 2); XCTAssertEqual(capture.state, .preparing)
    }

    /// BT-CAPTURE D1: frames from the HID thread are decoded into the region while the main thread is held; readiness
    /// (and the state it changes) is the main thread's, and arrives once the main thread is free.
    func testFramesFromTheHIDThreadReachTheRegionWhileTheMainThreadIsBusy() {
        capture.lease(true); capture.available = true; fake.pulled = 150
        let done = DispatchSemaphore(value: 0); var written = 0, readyOffMain = 0
        Thread.detachNewThread { [self] in
            for n in 0..<20 { capture.packet(MicPacket.make(counter: UInt8(n))) }
            written = fake.frames; readyOffMain = ready; done.signal()
        }
        XCTAssertEqual(done.wait(timeout: .now() + 2), .success, "the main thread is held here the whole time")
        XCTAssertGreaterThan(written, 0); XCTAssertEqual(readyOffMain, 0, "never ready off the main thread")
        XCTAssertEqual(capture.state, .preparing)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(ready, 1); XCTAssertEqual(capture.state, .capturing)
        capture.lease(false); let after = fake.frames
        capture.packet(MicPacket.make(counter: 30)); XCTAssertEqual(fake.frames, after, "closed: nothing written")
    }
}
