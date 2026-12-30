import Foundation
import XCTest
@testable import VoiceCoil

final class CoilWireTests: XCTestCase {
    /// What the app says to the process that plays its USB sounds arrives whole and in order; a broken pipe ends it.
    func testRequestsArriveAsTheyWereSent() {
        var pipe = CoilWire.frame(.start) + CoilWire.frame(.isRunning)
            + CoilWire.frame(.play(id: "feedback", L: [0, 0.5, -1], R: [1, 0.25, 0], loop: true, .audio))
            + CoilWire.frame(.play(id: "", L: [], R: [], loop: false, .haptic))
            + CoilWire.frame(.stop(id: "feedback")) + CoilWire.frame(.stop(id: nil)) + CoilWire.answer("没有")
        func read(_ count: Int) -> Data? {
            guard pipe.count >= count else { return nil }
            defer { pipe = Data(pipe.dropFirst(count)) }
            return Data(pipe.prefix(count))
        }
        guard case .start? = CoilWire.request(read), case .isRunning? = CoilWire.request(read) else { return XCTFail("start, isRunning") }
        guard case let .play(id, L, R, loop, bus)? = CoilWire.request(read) else { return XCTFail("play") }
        XCTAssertEqual(id, "feedback"); XCTAssertEqual(L, [0, 0.5, -1]); XCTAssertEqual(R, [1, 0.25, 0]); XCTAssertTrue(loop); XCTAssertEqual(bus, .audio)
        guard case let .play(_, none, _, once, coils)? = CoilWire.request(read) else { return XCTFail("empty play") }
        XCTAssertEqual(none, []); XCTAssertFalse(once); XCTAssertEqual(coils, .haptic)
        guard case .stop("feedback")? = CoilWire.request(read), case .stop(nil)? = CoilWire.request(read) else { return XCTFail("stop") }
        XCTAssertEqual(CoilWire.text(read), "没有")
        XCTAssertNil(CoilWire.request(read), "the pipe ended")
        pipe = Data([255, 255, 255, 255, 0]); XCTAssertNil(CoilWire.request(read), "no such length")
    }
}
