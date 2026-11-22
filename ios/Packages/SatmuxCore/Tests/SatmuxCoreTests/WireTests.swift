import Foundation
import XCTest
@testable import SatmuxCore

final class WireTests: XCTestCase {
    func testPinnedPythonAuthentication() throws {
        let fixture = try golden()
        let key = try fixture.bytes("psk")
        let nonce = try fixture.bytes("server_nonce")
        let session = try fixture.bytes("session_id")
        let hello = try SatmuxWire.clientHello(psk: key, nonce: nonce, sessionID: session)
        let proof = try SatmuxWire.serverProof(psk: key, nonce: nonce, sessionID: session)
        XCTAssertEqual(hello, try fixture.bytes("hello"))
        XCTAssertEqual(proof, try fixture.bytes("server_mac"))
        XCTAssertTrue(try SatmuxWire.validServerProof(proof, psk: key, nonce: nonce, sessionID: session))
        XCTAssertFalse(try SatmuxWire.validServerProof(proof, psk: Data([0]), nonce: nonce, sessionID: session))
        XCTAssertThrowsError(try SatmuxWire.clientHello(psk: key, nonce: Data(), sessionID: session))
    }

    func testPinnedPythonFramesAtEveryBoundary() throws {
        let fixture = try golden()
        let keys = ["open", "raw", "empty_raw", "compressed", "ping", "pong", "fin", "reset"]
        let encoded = try keys.reduce(into: Data()) { $0.append(try fixture.bytes($1)) }
        for cut in 0...encoded.count {
            var parser = SatmuxFrameParser()
            let frames = try parser.feed(encoded.prefix(cut)) + parser.feed(encoded.dropFirst(cut))
            try parser.finish()
            XCTAssertEqual(frames.count, keys.count)
            XCTAssertEqual(try frames.map { try $0.encode() }, try keys.map { try fixture.bytes($0) })
            XCTAssertEqual(try SatmuxWire.decodeData(frames[1]), Data("plain".utf8))
            XCTAssertEqual(try SatmuxWire.decodeData(frames[2]), Data())
            XCTAssertEqual(try SatmuxWire.decodeData(frames[3]), try fixture.bytes("compressed_plain"))
        }

        let open = SatmuxFrame(kind: .open, streamID: 0x01020304,
                               payload: try SatmuxWire.openPayload(host: "example.org", port: 443))
        XCTAssertEqual(try open.encode(), try fixture.bytes("open"))
        let ping = SatmuxFrame(kind: .ping, streamID: 0,
                               payload: SatmuxWire.timestampPayload(1_700_000_000.125))
        XCTAssertEqual(try ping.encode(), try fixture.bytes("ping"))
    }

    func testBoundsAndIndependentCompression() throws {
        let fullChunk = Data(repeating: 88, count: SatmuxWire.maximumChunk)
        let encoded = try SatmuxWire.encodeData(fullChunk, streamID: 1, allowCompression: true)
        XCTAssertEqual(encoded.kind, .compressed)
        XCTAssertEqual(try SatmuxWire.decodeData(encoded), fullChunk)
        XCTAssertEqual(try SatmuxWire.encodeData(fullChunk, streamID: 1, allowCompression: false).kind, .raw)

        // zlib.compress(b"x" * 16385) from the Python reference environment.
        let oversized = try XCTUnwrap(Data(hex: "789cedc13101000000c2a0da8b6f0c1fa000000000000000000000000000000080bb018664023b"))
        XCTAssertThrowsError(try SatmuxWire.decodeData(.init(kind: .compressed, streamID: 1, payload: oversized)))
        XCTAssertThrowsError(try SatmuxWire.decodeData(.init(kind: .compressed, streamID: 1, payload: encoded.payload + Data([0]))))
        XCTAssertThrowsError(try SatmuxWire.decodeData(.init(kind: .compressed, streamID: 1, payload: encoded.payload.dropLast())))
        XCTAssertThrowsError(try SatmuxWire.decodeData(.init(kind: .raw, streamID: 1, payload: fullChunk + Data([0]))))

        var parser = SatmuxFrameParser()
        _ = try parser.feed(try encoded.encode().dropLast())
        XCTAssertThrowsError(try parser.finish())
        XCTAssertThrowsError(try parser.feed(Data(repeating: 0, count: 65_536)))
        XCTAssertThrowsError(try SatmuxWire.openPayload(host: "example\0.org", port: 443))
    }

    private func golden() throws -> [String: String] {
        let workspace = (0..<6).reduce(URL(fileURLWithPath: #filePath)) { url, _ in
            url.deletingLastPathComponent()
        }
        let data = try Data(contentsOf: workspace.appendingPathComponent("tests/interop/golden.json"))
        return try JSONDecoder().decode([String: String].self, from: data)
    }
}

private extension Dictionary where Key == String, Value == String {
    func bytes(_ key: String) throws -> Data {
        try XCTUnwrap(Data(hex: try XCTUnwrap(self[key])))
    }
}

private extension Data {
    init?(hex: String) {
        let digits = Array(hex.utf8)
        guard digits.count.isMultiple(of: 2) else { return nil }
        self.init()
        for offset in stride(from: 0, to: digits.count, by: 2) {
            let pair = String(decoding: digits[offset..<(offset + 2)], as: UTF8.self)
            guard let value = UInt8(pair, radix: 16) else { return nil }
            append(value)
        }
    }
}
