// What an app and the process that plays its sounds say to each other over two pipes (macOS: `MacCoilHelper` and
// `ds-control-coils`). Both come from one build and run on one computer, so numbers are in its own byte order.
//
// To the player: a length, a kind, the rest. Back, to `isRunning` and `start` only: a length and a text.

import Foundation

public enum CoilWire {
    public enum Request {
        /// Answered "1" or "".
        case isRunning
        /// Answered "" when the output runs, else why it does not.
        case start
        case play(id: String, L: [Float], R: [Float], loop: Bool, Bus)
        case stop(id: String?)
    }
    /// More than any sound; a longer frame is a broken pipe.
    static let limit = 256 << 20

    public static func frame(_ request: Request) -> Data {
        var body = Data()
        switch request {
        case .isRunning: body.append(0)
        case .start: body.append(1)
        case let .play(id, L, R, loop, bus):
            let name = Array(id.utf8.prefix(255)), count = min(L.count, R.count)
            body.append(contentsOf: [2, (loop ? 1 : 0) | (bus == .audio ? 2 : 0), UInt8(name.count)])
            body.append(contentsOf: name)
            for side in [L, R] { side.prefix(count).withUnsafeBytes { body.append(contentsOf: $0) } }
        case let .stop(id):
            body.append(contentsOf: [3, id == nil ? 0 : 1])
            if let id { body.append(contentsOf: Array(id.utf8)) }
        }
        return framed(body)
    }
    public static func answer(_ text: String) -> Data { framed(Data(text.utf8)) }

    /// `read` gives exactly that many bytes, or nil when the pipe has ended. Nil too for what is not a request.
    public static func request(_ read: (Int) -> Data?) -> Request? {
        guard let body = body(read).map({ [UInt8]($0) }), let kind = body.first else { return nil }
        switch kind {
        case 0: return .isRunning
        case 1: return .start
        case 2:
            guard body.count >= 3 else { return nil }
            let from = 3 + Int(body[2]), bytes = body.count - from
            guard bytes >= 0, bytes % 8 == 0 else { return nil }
            func side(_ start: Int) -> [Float] {
                [Float](unsafeUninitializedCapacity: bytes / 8) { floats, count in
                    body.withUnsafeBytes { UnsafeMutableRawBufferPointer(floats).copyMemory(from: UnsafeRawBufferPointer(rebasing: $0[start..<start + bytes / 2])) }
                    count = bytes / 8
                }
            }
            return .play(id: String(decoding: body[3..<from], as: UTF8.self), L: side(from), R: side(from + bytes / 2),
                         loop: body[1] & 1 != 0, body[1] & 2 != 0 ? .audio : .haptic)
        case 3:
            guard body.count >= 2 else { return nil }
            return .stop(id: body[1] == 0 ? nil : String(decoding: body[2...], as: UTF8.self))
        default: return nil
        }
    }
    public static func text(_ read: (Int) -> Data?) -> String? { body(read).map { String(decoding: $0, as: UTF8.self) } }

    private static func framed(_ body: Data) -> Data {
        var frame = withUnsafeBytes(of: UInt32(body.count)) { Data($0) }
        frame.append(body)
        return frame
    }
    private static func body(_ read: (Int) -> Data?) -> Data? {
        guard let head = read(4), head.count == 4 else { return nil }
        let count = Int(head.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
        guard count <= limit else { return nil }
        return count == 0 ? Data() : read(count)
    }
}
