import Dispatch
import Foundation
import XCTest
@testable import SatmuxCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

final class SatmuxInteropTests: XCTestCase {
    private let key = Data(0..<32)

    func testNativeCoreAgainstPinnedRelay() async throws {
        let (relayPort, echoPort, refusedPort) = try ports()
        let pool = makePool(port: relayPort, key: key)
        try await pool.start()
        let progress = TransferProgress()
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    try await Self.exercise(pool: pool, echoPort: echoPort, refusedPort: refusedPort, progress: progress)
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(15))
                    XCTFail("Relay transfer stalled: \(progress.summary())")
                    throw SatmuxError.connectionTimedOut
                }
                defer { group.cancelAll() }
                _ = try await group.next()
            }
        } catch {
            await pool.stop()
            throw error
        }
        await pool.stop()
        let closed = await pool.snapshot()
        XCTAssertEqual(closed.readyCarriers, 0)
    }

    private static func exercise(
        pool: CarrierPool, echoPort: UInt16, refusedPort: UInt16, progress: TransferProgress
    ) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<8 {
                group.addTask {
                    progress.mark(index, "opening")
                    let stream = try await pool.open(host: "127.0.0.1", port: echoPort)
                    let bytes = Self.payload(for: index)
                    var actual = Data()
                    // Keep a 32 KiB window per flow while all eight flows exchange data.
                    // The separate slow-consumer test deliberately exceeds the receive budget.
                    for offset in stride(from: 0, to: bytes.count, by: 32_768) {
                        let end = min(offset + 32_768, bytes.count)
                        progress.mark(index, "send at \(offset)")
                        try await stream.send(Data(bytes[offset..<end]))
                        while actual.count < end {
                            progress.mark(index, "receive at \(actual.count)")
                            guard let chunk = try await stream.receive(),
                                  chunk.count <= end - actual.count else {
                                throw SatmuxError.protocolViolation
                            }
                            actual.append(chunk)
                        }
                    }
                    try await stream.finish()
                    progress.mark(index, "await EOF")
                    let eof = try await stream.receive()
                    progress.mark(index, "done")
                    XCTAssertNil(eof)
                    XCTAssertEqual(actual, bytes)
                }
            }
            try await group.waitForAll()
        }

        progress.mark(8, "await reset")
        let reset = try await pool.open(host: "127.0.0.1", port: refusedPort)
        do {
            _ = try await reset.receive()
            XCTFail("Expected the unavailable destination to reset")
        } catch let failure as SatmuxError {
            XCTAssertEqual(failure, .streamReset)
        }

        let snapshot = await pool.snapshot()
        XCTAssertGreaterThan(snapshot.readyCarriers, 0)
        XCTAssertGreaterThanOrEqual(snapshot.uploadedBytes, 8 * 150_000)
        XCTAssertGreaterThanOrEqual(snapshot.downloadedBytes, 8 * 150_000)
        XCTAssertNotNil(snapshot.roundTripMilliseconds)
    }

    func testPinnedRelayRejectsWrongKey() async throws {
        let (relayPort, _, _) = try ports()
        let pool = makePool(port: relayPort, key: Data(repeating: 0xaa, count: 32))
        do {
            try await pool.start()
            XCTFail("A wrong key must not produce an eligible carrier")
        } catch let failure as SatmuxError {
            XCTAssertEqual(failure, .authenticationFailed)
        }
        let snapshot = await pool.snapshot()
        XCTAssertEqual(snapshot.readyCarriers, 0)
        XCTAssertTrue(snapshot.authenticationFailed)
        await pool.stop()
    }

    private func ports() throws -> (UInt16, UInt16, UInt16) {
        let environment = ProcessInfo.processInfo.environment
        guard let relayPort = environment["SATMUX_INTEROP_PORT"].flatMap(UInt16.init),
              let echoPort = environment["SATMUX_ECHO_PORT"].flatMap(UInt16.init),
              let refusedPort = environment["SATMUX_REFUSED_PORT"].flatMap(UInt16.init) else {
            throw XCTSkip("Run the Python interop harness to start the pinned relay and echo origin.")
        }
        return (relayPort, echoPort, refusedPort)
    }

    private func makePool(port: UInt16, key: Data) -> CarrierPool {
        CarrierPool(configuration: .init(psk: key, carrierCount: 4, startupTimeout: .seconds(5))) {
            try LoopbackTransport(port: port)
        }
    }

    private static func payload(for index: Int) -> Data {
        if index.isMultiple(of: 2) {
            return Data(repeating: UInt8(65 + index), count: 150_000)
        }
        var seed = UInt64(index)
        return Data((0..<150_000).map { _ in
            seed = seed &* 6364136223846793005 &+ 1
            return UInt8(truncatingIfNeeded: seed >> 32)
        })
    }
}

private final class TransferProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var state: [Int: String] = [:]

    func mark(_ flow: Int, _ stage: String) {
        lock.withLock { state[flow] = stage }
    }

    func summary() -> String {
        lock.withLock { state.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", ") }
    }
}

private final class LoopbackTransport: SatmuxTransport, @unchecked Sendable {
    private let descriptor: Int32
    private let reader = DispatchQueue(label: "Interop reader")
    private let writer = DispatchQueue(label: "Interop writer")

    init(port: UInt16) throws {
        #if canImport(Darwin)
        let kind = SOCK_STREAM
        #else
        let kind = Int32(SOCK_STREAM.rawValue)
        #endif
        let socket = socket(AF_INET, kind, 0)
        guard socket >= 0 else { throw SatmuxError.unavailable }
        var enabled: Int32 = 1
        _ = setsockopt(socket, Int32(IPPROTO_TCP), TCP_NODELAY, &enabled,
                       socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        _ = setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
        #endif
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                connect(socket, address, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else {
            closeDescriptor(socket)
            throw SatmuxError.unavailable
        }
        self.descriptor = socket
    }

    deinit { closeDescriptor(descriptor) }

    func read(maximumBytes: Int) async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            reader.async {
                var data = Data(count: maximumBytes)
                let count = data.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
                    recv(self.descriptor, output.baseAddress, output.count, 0)
                }
                if count > 0 {
                    data.count = count
                    continuation.resume(returning: data)
                } else if count == 0 {
                    continuation.resume(returning: nil)
                } else {
                    continuation.resume(throwing: SatmuxError.unavailable)
                }
            }
        }
    }

    func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            writer.async {
                let sent = data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Bool in
                    var offset = 0
                    while offset < bytes.count {
                        #if canImport(Darwin)
                        let flags: Int32 = 0
                        #else
                        let flags = Int32(MSG_NOSIGNAL)
                        #endif
                        let count = send(self.descriptor, bytes.baseAddress?.advanced(by: offset),
                                         bytes.count - offset, flags)
                        guard count > 0 else { return false }
                        offset += count
                    }
                    return true
                }
                if sent { continuation.resume() }
                else { continuation.resume(throwing: SatmuxError.unavailable) }
            }
        }
    }

    func close() async {
        _ = shutdown(descriptor, Int32(SHUT_RDWR))
    }
}

private func closeDescriptor(_ descriptor: Int32) {
    #if canImport(Darwin)
    _ = Darwin.close(descriptor)
    #else
    _ = Glibc.close(descriptor)
    #endif
}
