import Foundation
import XCTest
@testable import SatmuxCore

final class CarrierTests: XCTestCase {
    func testCarrierLossKeepsOtherStreamsAndReconnectsWithoutReplay() async throws {
        let key = Data(repeating: 42, count: 32)
        let registry = MemoryRelays(key: key)
        let pool = CarrierPool(configuration: .init(psk: key, carrierCount: 2)) {
            await registry.connect()
        }
        try await pool.start()
        do {
            try await waitUntil { await pool.snapshot().readyCarriers == 2 }
            let dropped = try await pool.open(host: "first.example", port: 81)
            let surviving = try await pool.open(host: "second.example", port: 81)
            let firstRelay = try await registry.relay(opening: "first.example")
            let secondRelay = try await registry.relay(opening: "second.example")
            XCTAssertFalse(firstRelay === secondRelay)

            let lostPayload = Data([1, 2, 3])
            try await dropped.send(lostPayload)
            let received = try await dropped.receive()
            XCTAssertEqual(received, lostPayload)
            await firstRelay.close()
            do {
                _ = try await dropped.receive()
                XCTFail("A failed carrier must fail its streams")
            } catch let failure as SatmuxError {
                XCTAssertEqual(failure, .unavailable)
            }

            let keptPayload = Data([4, 5, 6])
            try await surviving.send(keptPayload)
            let kept = try await surviving.receive()
            XCTAssertEqual(kept, keptPayload)
            try await waitUntil { await pool.snapshot().readyCarriers == 2 }
            let connections = await registry.connections
            XCTAssertEqual(connections.count, 3)
            let freshPayloads = await connections.last?.receivedData
            XCTAssertEqual(freshPayloads, [])
        } catch {
            await pool.stop()
            throw error
        }
        await pool.stop()
    }

    func testStreamCancellationAndOversizedDecodeAreIsolated() async throws {
        let key = Data(repeating: 42, count: 32)
        let registry = MemoryRelays(key: key)
        let pool = CarrierPool(configuration: .init(psk: key, carrierCount: 1)) {
            await registry.connect()
        }
        try await pool.start()
        do {
            let cancelled = try await pool.open(host: "cancel.example", port: 81)
            let malformed = try await pool.open(host: "malformed.example", port: 81)
            let slow = try await pool.open(host: "slow.example", port: 81)
            let kept = try await pool.open(host: "kept.example", port: 81)
            let relay = try await registry.relay(opening: "cancel.example")
            await cancelled.cancel()
            do {
                _ = try await cancelled.receive()
                XCTFail("Expected cancellation")
            } catch let failure as SatmuxError {
                XCTAssertEqual(failure, .cancelled)
            }

            try await relay.pushOversizedChunk(to: "malformed.example")
            do {
                _ = try await malformed.receive()
                XCTFail("Expected oversized chunk to fail its own stream")
            } catch let failure as SatmuxError {
                XCTAssertEqual(failure, .protocolViolation)
            }

            // Leave more than the per-stream budget unread while another stream progresses.
            try await relay.pushUnconsumedChunks(to: "slow.example")
            let bytes = Data([9, 8, 7])
            try await kept.send(bytes)
            let read = try await kept.receive()
            XCTAssertEqual(read, bytes)
            do {
                _ = try await slow.receive()
                XCTFail("Expected overflow to fail only the slow stream")
            } catch let failure as SatmuxError {
                XCTAssertEqual(failure, .capacityExceeded)
            }
            try await kept.finish()
            let eof = try await kept.receive()
            XCTAssertNil(eof)
        } catch {
            await pool.stop()
            throw error
        }
        await pool.stop()
    }

    private func waitUntil(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(7))
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { throw SatmuxError.connectionTimedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private actor MemoryRelays {
    let key: Data
    var connections: [MemoryRelay] = []

    init(key: Data) { self.key = key }

    func connect() -> MemoryRelay {
        let relay = MemoryRelay(key: key)
        connections.append(relay)
        return relay
    }

    func relay(opening host: String) async throws -> MemoryRelay {
        for relay in connections {
            if await relay.hasOpened(host) { return relay }
        }
        throw SatmuxError.protocolViolation
    }
}

private actor MemoryRelay: SatmuxTransport {
    private let key: Data
    private let nonce: Data
    private var buffer: Data
    private var receiver: (Int, CheckedContinuation<Data?, Error>)?
    private var isClosed = false
    private var authenticated = false
    private var parser = SatmuxFrameParser()
    private var hosts: [String: UInt32] = [:]
    private(set) var receivedData: [Data] = []

    init(key: Data) {
        self.key = key
        let nonce = Data(repeating: 9, count: 32)
        self.nonce = nonce
        buffer = nonce
    }

    func hasOpened(_ host: String) -> Bool { hosts[host] != nil }

    func pushOversizedChunk(to host: String) throws {
        guard let id = hosts[host] else { throw SatmuxError.protocolViolation }
        try enqueue(SatmuxFrame(kind: .raw, streamID: id,
                                payload: Data(repeating: 0, count: SatmuxWire.maximumChunk + 1)).encode())
    }

    func pushUnconsumedChunks(to host: String) throws {
        guard let id = hosts[host] else { throw SatmuxError.protocolViolation }
        let payload = Data(repeating: 0, count: SatmuxWire.maximumChunk)
        let frame = try SatmuxWire.encodeData(payload, streamID: id, allowCompression: true).encode()
        for _ in 0..<9 { enqueue(frame) }
    }

    func read(maximumBytes: Int) async throws -> Data? {
        // Vary boundaries, even for the handshake.
        let readSize = min(maximumBytes, 21)
        if !buffer.isEmpty { return dequeue(readSize) }
        if isClosed { return nil }
        return try await withCheckedThrowingContinuation { continuation in
            receiver = (readSize, continuation)
        }
    }

    func write(_ bytes: Data) throws {
        guard !isClosed else { throw SatmuxError.unavailable }
        if !authenticated {
            let session = Data(bytes.prefix(16))
            guard bytes == (try SatmuxWire.clientHello(psk: key, nonce: nonce, sessionID: session)) else {
                close()
                return
            }
            enqueue(try SatmuxWire.serverProof(psk: key, nonce: nonce, sessionID: session))
            authenticated = true
            return
        }

        for frame in try parser.feed(bytes) {
            switch frame.kind {
            case .open:
                let host = String(decoding: frame.payload.prefix { $0 != 0 }, as: UTF8.self)
                hosts[host] = frame.streamID
            case .ping:
                enqueue(try SatmuxFrame(kind: .pong, streamID: 0, payload: frame.payload).encode())
            case .raw, .compressed:
                receivedData.append(try SatmuxWire.decodeData(frame))
                enqueue(try frame.encode())
            case .fin:
                enqueue(try frame.encode())
            default:
                break
            }
        }
    }

    func close() {
        isClosed = true
        buffer.removeAll()
        let waiting = receiver
        receiver = nil
        waiting?.1.resume(returning: nil)
    }

    private func enqueue(_ bytes: Data) {
        buffer.append(bytes)
        if let (count, waiting) = receiver {
            receiver = nil
            waiting.resume(returning: dequeue(count))
        }
    }

    private func dequeue(_ count: Int) -> Data {
        let size = min(count, buffer.count)
        let data = Data(buffer.prefix(size))
        buffer.removeFirst(size)
        return data
    }
}
