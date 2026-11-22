import Foundation

/// Implementations support one concurrent read and one concurrent write.
/// A read should return nil only at EOF and at most maximumBytes otherwise.
/// Close is idempotent and must promptly unblock pending I/O.
public protocol SatmuxTransport: Sendable {
    func read(maximumBytes: Int) async throws -> Data?
    func write(_ data: Data) async throws
    func close() async
}

public final class SatmuxStream: Sendable {
    private let carrier: Carrier
    private let state: StreamState

    fileprivate init(carrier: Carrier, state: StreamState) {
        self.carrier = carrier
        self.state = state
    }

    /// Call this serially per stream. Larger payloads are split into wire frames.
    public func send(_ data: Data) async throws {
        try await carrier.send(state, data: data)
    }

    /// Call this serially per stream. Nil indicates EOF from the destination.
    public func receive() async throws -> Data? {
        try await carrier.receive(state)
    }

    /// Sends local EOF and continues to allow reads until the destination closes.
    public func finish() async throws {
        try await carrier.finish(state)
    }

    public func cancel() async {
        await carrier.cancel(state)
    }

    deinit {
        let carrier = carrier
        let state = state
        Task { await carrier.cancel(state) }
    }
}

// Mutable fields belong exclusively to the owning Carrier actor.
fileprivate final class StreamState: @unchecked Sendable {
    enum End {
        case eof
        case failed(SatmuxError)
    }

    let id: UInt32
    let compress: Bool
    var sawReply = false
    var sending = false
    var sentFIN = false
    var end: End?
    var buffered: [Data] = []
    var bufferedBytes = 0
    var receiver: (UUID, CheckedContinuation<Data?, Error>)?

    init(id: UInt32, port: UInt16) {
        self.id = id
        self.compress = port != 443
    }
}

actor Carrier {
    struct Load {
        let bytes: Double
        let inFlightOpens: Int
        let pendingWriteBytes: Int
        let streamCount: Int
    }

    struct Statistics {
        var uploadedBytes: UInt64 = 0
        var downloadedBytes: UInt64 = 0
        var roundTripMilliseconds: Double?
    }

    private struct PendingWrite {
        let data: Data
        let streamID: UInt32?
        let continuation: CheckedContinuation<Void, Error>
    }

    private static let maximumStreams = 32
    private static let streamReadBudget = 128 * 1024
    private static let carrierReadBudget = 512 * 1024
    // Each active stream can wait on one complete outbound frame.
    private static let dataWriteBudget = maximumStreams * (SatmuxWire.maximumChunk + SatmuxFrameParser.headerSize)
    private static let controlWriteBudget = dataWriteBudget + 64 * 1024
    private static let maximumSend = 1024 * 1024
    private static let maximumPendingWrites = 128

    private let transport: any SatmuxTransport
    private let clock = ContinuousClock()
    private var streams: [UInt32: StreamState] = [:]
    private var nextID: UInt32 = 1
    private var inFlightOpens = 0
    private var closeError: SatmuxError?
    private var pendingWrites: [PendingWrite] = []
    private var pendingWriteBytes = 0
    private var bufferedReadBytes = 0
    private var writerRunning = false
    private var ping: (Data, ContinuousClock.Instant)?
    private var loadBytes: Double = 0
    private var loadTime = ContinuousClock.now
    private(set) var statistics = Statistics()

    init(transport: any SatmuxTransport) {
        self.transport = transport
    }

    func load() -> Load? {
        guard closeError == nil, nextID != 0, streams.count < Self.maximumStreams else {
            return nil
        }
        return Load(bytes: decayedLoad(at: clock.now), inFlightOpens: inFlightOpens,
                    pendingWriteBytes: pendingWriteBytes, streamCount: streams.count)
    }

    func open(host: String, port: UInt16) async throws -> SatmuxStream {
        try Task.checkCancellation()
        if let closeError { throw closeError }
        guard streams.count < Self.maximumStreams, nextID != 0 else {
            throw SatmuxError.capacityExceeded
        }
        let payload = try SatmuxWire.openPayload(host: host, port: port)
        let state = StreamState(id: nextID, port: port)
        nextID &+= 1
        streams[state.id] = state
        inFlightOpens += 1
        do {
            try await write(SatmuxFrame(kind: .open, streamID: state.id, payload: payload))
            try Task.checkCancellation()
        } catch SatmuxError.capacityExceeded {
            end(state, with: .failed(.capacityExceeded))
            throw SatmuxError.capacityExceeded
        } catch {
            await cancel(state)
            throw error
        }
        return SatmuxStream(carrier: self, state: state)
    }

    fileprivate func send(_ state: StreamState, data: Data) async throws {
        try checkWritable(state)
        guard !state.sending, data.count <= Self.maximumSend else {
            throw SatmuxError.capacityExceeded
        }
        state.sending = true
        defer { state.sending = false }

        var offset = data.startIndex
        while offset < data.endIndex {
            try Task.checkCancellation()
            try checkWritable(state)
            let end = min(data.endIndex, offset + SatmuxWire.maximumChunk)
            let frame = try SatmuxWire.encodeData(Data(data[offset..<end]), streamID: state.id,
                                                   allowCompression: state.compress)
            try await write(frame)
            statistics.uploadedBytes &+= UInt64(end - offset)
            offset = end
        }
    }

    fileprivate func finish(_ state: StreamState) async throws {
        try Task.checkCancellation()
        if state.sentFIN { return }
        if case .eof? = state.end { return }
        try checkWritable(state)
        guard !state.sending else { throw SatmuxError.capacityExceeded }
        state.sentFIN = true
        try await write(SatmuxFrame(kind: .fin, streamID: state.id))
    }

    fileprivate func receive(_ state: StreamState) async throws -> Data? {
        try Task.checkCancellation()
        if !state.buffered.isEmpty {
            let next = state.buffered.removeFirst()
            bufferedReadBytes -= next.count
            state.bufferedBytes -= next.count
            return next
        }
        if let end = state.end {
            switch end {
            case .eof: return nil
            case .failed(let error): throw error
            }
        }
        guard state.receiver == nil else { throw SatmuxError.capacityExceeded }
        let token = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                state.receiver = (token, continuation)
            }
        } onCancel: {
            Task { await self.cancelReceive(state, token: token) }
        }
    }

    private func cancelReceive(_ state: StreamState, token: UUID) {
        guard let (current, continuation) = state.receiver, current == token else { return }
        state.receiver = nil
        continuation.resume(throwing: CancellationError())
    }

    fileprivate func cancel(_ state: StreamState) async {
        if state.end != nil {
            discardBuffered(state)
            return
        }
        end(state, with: .failed(.cancelled))
        await reset(state.id)
    }

    func close(_ error: SatmuxError) async {
        guard closeError == nil else { return }
        closeError = error
        for state in Array(streams.values) {
            end(state, with: .failed(error))
        }
        let unsent = pendingWrites
        pendingWrites.removeAll()
        pendingWriteBytes = 0
        for write in unsent {
            write.continuation.resume(throwing: error)
        }
        await transport.close()
    }

    func run() async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await self.readLoop() }
            group.addTask { try await self.heartbeatLoop() }
            do {
                _ = try await group.next()
                await close(.unavailable)
            } catch {
                await close((error as? SatmuxError) ?? .unavailable)
                group.cancelAll()
                throw error
            }
            group.cancelAll()
        }
    }

    private func checkWritable(_ state: StreamState) throws {
        if let end = state.end {
            switch end {
            case .eof: throw SatmuxError.streamReset
            case .failed(let error): throw error
            }
        }
        if let closeError { throw closeError }
        guard !state.sentFIN, streams[state.id] === state else { throw SatmuxError.streamReset }
    }

    private func end(_ state: StreamState, with reason: StreamState.End) {
        guard state.end == nil else { return }
        state.end = reason

        if !state.sawReply { inFlightOpens -= 1 }
        streams.removeValue(forKey: state.id)
        let receiver = state.receiver?.1
        state.receiver = nil
        switch reason {
        case .eof:
            discardPendingData(streamID: state.id, error: .streamReset)
            receiver?.resume(returning: nil)
        case .failed(let error):
            discardPendingData(streamID: state.id, error: error)
            discardBuffered(state)
            receiver?.resume(throwing: error)
        }
    }

    private func discardBuffered(_ state: StreamState) {
        bufferedReadBytes -= state.bufferedBytes
        state.bufferedBytes = 0
        state.buffered.removeAll()
    }

    private func discardPendingData(streamID: UInt32, error: SatmuxError) {
        pendingWrites.removeAll { write in
            guard write.streamID == streamID else { return false }
            pendingWriteBytes -= write.data.count
            write.continuation.resume(throwing: error)
            return true
        }
    }

    private func reset(_ id: UInt32) async {
        guard closeError == nil else { return }
        do {
            try await write(SatmuxFrame(kind: .reset, streamID: id))
        } catch {
            // Continuing without a reset would leave an orphan destination connected.
            await close(.unavailable)
        }
    }

    private func write(_ frame: SatmuxFrame) async throws {
        if let closeError { throw closeError }
        let data = try frame.encode()
        let isData = frame.kind == .raw || frame.kind == .compressed
        let budget = isData ? Self.dataWriteBudget : Self.controlWriteBudget
        let queueLimit = isData ? Self.maximumPendingWrites - Self.maximumStreams : Self.maximumPendingWrites
        guard pendingWriteBytes + data.count <= budget, pendingWrites.count < queueLimit else {
            throw SatmuxError.capacityExceeded
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            pendingWrites.append(PendingWrite(data: data, streamID: isData ? frame.streamID : nil,
                                              continuation: continuation))
            pendingWriteBytes += data.count
            if !writerRunning {
                writerRunning = true
                Task { await self.writeLoop() }
            }
        }
    }

    private func writeLoop() async {
        defer { writerRunning = false }
        while closeError == nil, !pendingWrites.isEmpty {
            let write = pendingWrites.removeFirst()
            pendingWriteBytes -= write.data.count
            do {
                try await transport.write(write.data)
                if let closeError { throw closeError }
                recordLoad(write.data.count)
                write.continuation.resume()
            } catch {
                let failure = (error as? SatmuxError) ?? .unavailable
                write.continuation.resume(throwing: failure)
                await close(failure)
            }
        }
    }

    private func readLoop() async throws {
        var parser = SatmuxFrameParser()
        while closeError == nil {
            try Task.checkCancellation()
            guard let data = try await transport.read(maximumBytes: SatmuxWire.maximumChunk) else {
                try parser.finish()
                throw SatmuxError.unavailable
            }
            guard !data.isEmpty, data.count <= SatmuxWire.maximumChunk else {
                throw SatmuxError.protocolViolation
            }
            recordLoad(data.count)
            for frame in try parser.feed(data) {
                try await handle(frame)
            }
        }
    }

    private func handle(_ frame: SatmuxFrame) async throws {
        switch frame.kind {
        case .ping, .pong:
            guard frame.streamID == 0, frame.payload.count == 8 else {
                throw SatmuxError.protocolViolation
            }
            if frame.kind == .ping {
                try await write(SatmuxFrame(kind: .pong, streamID: 0, payload: frame.payload))
            } else if let (payload, started) = ping, payload == frame.payload {
                statistics.roundTripMilliseconds = seconds(from: started, to: clock.now) * 1000
                ping = nil
            }
            return
        case .open:
            throw SatmuxError.protocolViolation
        case .raw, .compressed, .fin, .reset:
            guard frame.streamID != 0 else { throw SatmuxError.protocolViolation }
        case nil:
            return
        }

        guard let stream = streams[frame.streamID] else { return }
        if !stream.sawReply {
            stream.sawReply = true
            inFlightOpens -= 1
        }
        switch frame.kind {
        case .raw, .compressed:
            do {
                let data = try SatmuxWire.decodeData(frame)
                if data.isEmpty { return }
                if let (_, receiver) = stream.receiver {
                    stream.receiver = nil
                    receiver.resume(returning: data)
                } else if stream.bufferedBytes + data.count <= Self.streamReadBudget,
                          bufferedReadBytes + data.count <= Self.carrierReadBudget,
                          stream.buffered.count < 128 {
                    stream.buffered.append(data)
                    stream.bufferedBytes += data.count
                    bufferedReadBytes += data.count
                } else {
                    throw SatmuxError.capacityExceeded
                }
                statistics.downloadedBytes &+= UInt64(data.count)
            } catch {
                end(stream, with: .failed((error as? SatmuxError) ?? .protocolViolation))
                await reset(stream.id)
            }
        case .fin, .reset:
            guard frame.payload.isEmpty else { throw SatmuxError.protocolViolation }
            end(stream, with: frame.kind == .fin ? .eof : .failed(.streamReset))
        default:
            break
        }
    }

    private func heartbeatLoop() async throws {
        while closeError == nil {
            if ping != nil { throw SatmuxError.connectionTimedOut }
            let payload = SatmuxWire.timestampPayload(Date().timeIntervalSince1970)
            let started = clock.now
            let deadline = started.advanced(by: .seconds(12))
            ping = (payload, started)
            let frame = SatmuxFrame(kind: .ping, streamID: 0, payload: payload)
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await self.write(frame) }
                group.addTask {
                    try await self.clock.sleep(until: deadline, tolerance: nil)
                    throw SatmuxError.connectionTimedOut
                }
                do {
                    _ = try await group.next()
                    group.cancelAll()
                } catch {
                    group.cancelAll()
                    // Closing also unblocks a transport write held by the pending heartbeat.
                    await close((error as? SatmuxError) ?? .unavailable)
                    throw error
                }
            }
            try await clock.sleep(until: deadline, tolerance: nil)
        }
    }

    private func recordLoad(_ bytes: Int) {
        let now = clock.now
        loadBytes = decayedLoad(at: now) + Double(bytes)
        loadTime = now
    }

    private func decayedLoad(at time: ContinuousClock.Instant) -> Double {
        loadBytes * pow(0.35, seconds(from: loadTime, to: time))
    }

    private func seconds(from start: ContinuousClock.Instant, to end: ContinuousClock.Instant) -> Double {
        let parts = start.duration(to: end).components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}
