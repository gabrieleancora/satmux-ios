import CSatmux
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

public enum SatmuxError: Error, Equatable, Sendable {
    case authenticationFailed
    case certificateRejected
    case connectionTimedOut
    case unavailable
    case stopped
    case streamReset
    case capacityExceeded
    case protocolViolation
    case invalidConfiguration
    case cancelled
}

public struct SatmuxFrame: Equatable, Sendable {
    public enum Kind: UInt8, Sendable {
        case open = 1
        case raw = 4
        case compressed = 5
        case fin = 6
        case reset = 7
        case ping = 8
        case pong = 9
    }

    public let type: UInt8
    public let streamID: UInt32
    public let payload: Data

    public var kind: Kind? { Kind(rawValue: type) }

    public init(type: UInt8, streamID: UInt32, payload: Data = Data()) {
        self.type = type
        self.streamID = streamID
        self.payload = payload
    }

    public init(kind: Kind, streamID: UInt32, payload: Data = Data()) {
        self.init(type: kind.rawValue, streamID: streamID, payload: payload)
    }

    public func encode() throws -> Data {
        guard let length = UInt16(exactly: payload.count) else {
            throw SatmuxError.protocolViolation
        }
        var data = Data([type])
        data.appendNetworkOrder(streamID)
        data.appendNetworkOrder(length)
        data.append(payload)
        return data
    }
}

public struct SatmuxFrameParser: Sendable {
    public static let headerSize = 7
    public static let maximumPayload = Int(UInt16.max)
    var remainder = Data()

    public init() {}

    /// Consume at most one bounded socket read. Retain only a single partial frame.
    public mutating func feed(_ data: Data) throws -> [SatmuxFrame] {
        guard data.count <= Self.maximumPayload else {
            throw SatmuxError.protocolViolation
        }
        remainder.append(data)
        var frames: [SatmuxFrame] = []
        var cursor = remainder.startIndex
        while remainder.endIndex - cursor >= Self.headerSize {
            let length = Int(remainder.readNetworkOrder(UInt16.self, at: cursor + 5))
            let next = cursor + Self.headerSize + length
            guard next <= remainder.endIndex else { break }
            frames.append(SatmuxFrame(
                type: remainder[cursor],
                streamID: remainder.readNetworkOrder(UInt32.self, at: cursor + 1),
                payload: Data(remainder[(cursor + Self.headerSize)..<next])
            ))
            cursor = next
        }
        if cursor != remainder.startIndex {
            remainder = Data(remainder[cursor...])
        }
        return frames
    }

    public func finish() throws {
        guard remainder.isEmpty else { throw SatmuxError.protocolViolation }
    }
}

public enum SatmuxWire {
    public static let maximumChunk = 16_384

    public static func openPayload(host: String, port: UInt16) throws -> Data {
        var payload = Data(host.utf8)
        guard (1...255).contains(payload.count), !payload.contains(0), port != 0 else {
            throw SatmuxError.invalidConfiguration
        }
        payload.append(0)
        payload.appendNetworkOrder(port)
        return payload
    }

    public static func encodeData(
        _ data: Data, streamID: UInt32, allowCompression: Bool
    ) throws -> SatmuxFrame {
        guard data.count <= maximumChunk else { throw SatmuxError.protocolViolation }
        if allowCompression, data.count >= 128 {
            var compressed = Data(count: data.count)
            var length = compressed.count
            let result = data.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
                compressed.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
                    satmux_deflate(input.bindMemory(to: UInt8.self).baseAddress, data.count,
                                   output.bindMemory(to: UInt8.self).baseAddress, &length)
                }
            }
            if result == 0, length + 8 < data.count {
                compressed.count = length
                return SatmuxFrame(kind: .compressed, streamID: streamID, payload: compressed)
            }
        }
        return SatmuxFrame(kind: .raw, streamID: streamID, payload: data)
    }

    public static func decodeData(_ frame: SatmuxFrame) throws -> Data {
        guard frame.payload.count <= maximumChunk else { throw SatmuxError.protocolViolation }
        if frame.kind == .raw { return frame.payload }
        guard frame.kind == .compressed, !frame.payload.isEmpty else {
            throw SatmuxError.protocolViolation
        }

        // The additional byte distinguishes a valid full chunk from excess output.
        var decoded = Data(count: maximumChunk + 1)
        var length = decoded.count
        let result = frame.payload.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
            decoded.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
                satmux_inflate(input.bindMemory(to: UInt8.self).baseAddress, frame.payload.count,
                               output.bindMemory(to: UInt8.self).baseAddress, &length)
            }
        }
        guard result == 0, length <= maximumChunk else { throw SatmuxError.protocolViolation }
        decoded.count = length
        return decoded
    }

    public static func timestampPayload(_ timestamp: Double) -> Data {
        var data = Data()
        data.appendNetworkOrder(timestamp.bitPattern)
        return data
    }

    public static func clientHello(psk: Data, nonce: Data, sessionID: Data) throws -> Data {
        sessionID + (try authenticationCode(psk: psk, nonce: nonce, sessionID: sessionID, server: false))
    }

    public static func serverProof(psk: Data, nonce: Data, sessionID: Data) throws -> Data {
        try authenticationCode(psk: psk, nonce: nonce, sessionID: sessionID, server: true)
    }

    static func validServerProof(_ proof: Data, psk: Data, nonce: Data, sessionID: Data) throws -> Bool {
        #if canImport(CryptoKit)
        let message = try authenticationMessage(psk: psk, nonce: nonce, sessionID: sessionID, server: true)
        return HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: message,
                                                       using: SymmetricKey(data: psk))
        #else
        let expected = try authenticationCode(psk: psk, nonce: nonce, sessionID: sessionID, server: true)
        guard proof.count == expected.count else { return false }
        return proof.withUnsafeBytes { (received: UnsafeRawBufferPointer) in
            expected.withUnsafeBytes { (actual: UnsafeRawBufferPointer) in
                satmux_constant_time_equal(received.bindMemory(to: UInt8.self).baseAddress,
                                           actual.bindMemory(to: UInt8.self).baseAddress,
                                           proof.count) != 0
            }
        }
        #endif
    }

    static func randomSessionID() -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<16).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    private static func authenticationMessage(
        psk: Data, nonce: Data, sessionID: Data, server: Bool
    ) throws -> Data {
        guard !psk.isEmpty, nonce.count == 32, sessionID.count == 16 else {
            throw SatmuxError.invalidConfiguration
        }
        let domain = server ? "ORB-MUX-V3-OK" : "ORB-MUX-V3"
        return Data(domain.utf8) + nonce + sessionID
    }

    private static func authenticationCode(
        psk: Data, nonce: Data, sessionID: Data, server: Bool
    ) throws -> Data {
        let message = try authenticationMessage(psk: psk, nonce: nonce, sessionID: sessionID, server: server)
        #if canImport(CryptoKit)
        return Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: psk)))
        #else
        var result = Data(count: 32)
        let status = psk.withUnsafeBytes { (key: UnsafeRawBufferPointer) in
            message.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
                result.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
                    satmux_hmac_sha256(key.bindMemory(to: UInt8.self).baseAddress, psk.count,
                                       input.bindMemory(to: UInt8.self).baseAddress, message.count,
                                       output.bindMemory(to: UInt8.self).baseAddress)
                }
            }
        }
        guard status == 0 else { throw SatmuxError.unavailable }
        return result
        #endif
    }
}

private extension Data {
    mutating func appendNetworkOrder<Integer: FixedWidthInteger>(_ value: Integer) {
        var encoded = value.bigEndian
        Swift.withUnsafeBytes(of: &encoded) { append(contentsOf: $0) }
    }

    func readNetworkOrder<Integer: FixedWidthInteger>(_ type: Integer.Type, at offset: Int) -> Integer {
        var result: Integer = 0
        for index in offset..<(offset + MemoryLayout<Integer>.size) {
            result = (result << 8) | Integer(self[index])
        }
        return result
    }
}
