import Foundation

public actor CarrierPool {
    public struct Configuration: Sendable {
        public let psk: Data
        public let carrierCount: Int
        public let startupTimeout: Duration

        public init(psk: Data, carrierCount: Int, startupTimeout: Duration = .seconds(15)) {
            self.psk = psk
            self.carrierCount = carrierCount
            self.startupTimeout = startupTimeout
        }
    }

    public struct Snapshot: Sendable {
        public let readyCarriers: Int
        public let roundTripMilliseconds: Double?
        public let uploadedBytes: UInt64
        public let downloadedBytes: UInt64
        public let failure: SatmuxError?

        public var authenticationFailed: Bool { failure == .authenticationFailed }
    }

    private let configuration: Configuration
    private let connect: @Sendable () async throws -> any SatmuxTransport
    private var generation: UUID?
    private var workers: [Task<Void, Never>] = []
    private var carriers: [Int: Carrier] = [:]
    private var failed: SatmuxError?
    private var finishedUpload: UInt64 = 0
    private var finishedDownload: UInt64 = 0
    private var tieBreaker = 0

    public init(
        configuration: Configuration,
        connect: @escaping @Sendable () async throws -> any SatmuxTransport
    ) {
        self.configuration = configuration
        self.connect = connect
    }

    /// Wait for one authenticated carrier. The remaining carriers warm in the background.
    public func start() async throws {
        guard !configuration.psk.isEmpty, (1...12).contains(configuration.carrierCount),
              configuration.startupTimeout > .zero else {
            throw SatmuxError.invalidConfiguration
        }
        let run: UUID
        if let generation {
            run = generation
        } else {
            run = UUID()
            generation = run
            failed = nil
            finishedUpload = 0
            finishedDownload = 0
            tieBreaker = 0
            let session = SatmuxWire.randomSessionID()
            workers = (0..<configuration.carrierCount).map { index in
                Task { await self.maintain(index: index, run: run, session: session) }
            }
        }

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: configuration.startupTimeout)
        do {
            while generation == run {
                try Task.checkCancellation()
                if let failed { throw failed }
                if !carriers.isEmpty { return }
                guard clock.now < deadline else { throw SatmuxError.connectionTimedOut }
                try await clock.sleep(for: .milliseconds(25))
            }
            throw SatmuxError.stopped
        } catch {
            if generation == run { await stop() }
            throw error
        }
    }

    public func open(host: String, port: UInt16) async throws -> SatmuxStream {
        if let failed { throw failed }
        guard let run = generation else { throw SatmuxError.stopped }

        let cursor = tieBreaker
        tieBreaker = (tieBreaker + 1) % 97
        var candidates: [(Int, Carrier, Carrier.Load)] = []
        for (index, carrier) in carriers {
            if let load = await carrier.load(), generation == run, carriers[index] === carrier {
                candidates.append((index, carrier, load))
            }
        }
        guard generation == run else { throw SatmuxError.stopped }
        if let failed { throw failed }
        candidates.sort { score($0.2, index: $0.0, cursor: cursor) < score($1.2, index: $1.0, cursor: cursor) }
        for (_, carrier, _) in candidates {
            do {
                return try await carrier.open(host: host, port: port)
            } catch SatmuxError.capacityExceeded {
                continue
            }
        }
        throw carriers.isEmpty ? SatmuxError.unavailable : SatmuxError.capacityExceeded
    }

    public func snapshot() async -> Snapshot {
        let run = generation
        let sample = carriers
        var statistics: [Int: Carrier.Statistics] = [:]
        for (index, carrier) in sample {
            statistics[index] = await carrier.statistics
        }

        var up = finishedUpload
        var down = finishedDownload
        var roundTrips: [Double] = []
        if generation == run {
            for (index, value) in statistics {
                guard let candidate = sample[index], carriers[index] === candidate else { continue }
                up &+= value.uploadedBytes
                down &+= value.downloadedBytes
                if let rtt = value.roundTripMilliseconds { roundTrips.append(rtt) }
            }
        }
        let average = roundTrips.isEmpty ? nil : roundTrips.reduce(0, +) / Double(roundTrips.count)
        return Snapshot(readyCarriers: carriers.count, roundTripMilliseconds: average,
                        uploadedBytes: up, downloadedBytes: down, failure: failed)
    }

    public func stop() async {
        guard generation != nil else { return }
        generation = nil
        let closing = Array(carriers.values)
        carriers.removeAll()
        let stopping = workers
        workers.removeAll()
        for worker in stopping { worker.cancel() }

        await withTaskGroup(of: Void.self) { group in
            for carrier in closing {
                group.addTask { await carrier.close(.stopped) }
            }
        }
        for worker in stopping { await worker.value }
    }

    private func score(_ load: Carrier.Load, index: Int, cursor: Int) -> (Int, Int, Int, Int, Int, Int) {
        let bucket = load.bytes < 4096 ? 0 : (load.bytes < 65_536 ? 1 : 2)
        return (bucket, load.inFlightOpens, Int(load.bytes / 4096),
                load.pendingWriteBytes, load.streamCount, (index + cursor) % 97)
    }

    private func maintain(index: Int, run: UUID, session: Data) async {
        var backoff = 1.0
        while generation == run, failed == nil, !Task.isCancelled {
            var transport: (any SatmuxTransport)?
            var carrier: Carrier?
            do {
                let socket = try await connect()
                transport = socket
                try Task.checkCancellation()
                try await authenticate(socket, psk: configuration.psk, session: session)
                try Task.checkCancellation()
                guard generation == run, failed == nil else {
                    await socket.close()
                    return
                }
                let ready = Carrier(transport: socket)
                carrier = ready
                carriers[index] = ready
                backoff = 1
                try await ready.run()
            } catch {
                if generation == run, let error = error as? SatmuxError,
                   error == .authenticationFailed || error == .certificateRejected {
                    markTerminal(error)
                }
            }
            if let carrier {
                await carrier.close(.unavailable)
                let statistics = await carrier.statistics
                if generation == run, carriers[index] === carrier {
                    carriers.removeValue(forKey: index)
                    finishedUpload &+= statistics.uploadedBytes
                    finishedDownload &+= statistics.downloadedBytes
                }
            } else {
                await transport?.close()
            }
            guard generation == run, failed == nil, !Task.isCancelled else { return }
            do {
                let jittered = backoff * Double.random(in: 0.9...1.2)
                try await Task.sleep(for: .seconds(jittered))
            } catch {
                return
            }
            backoff = min(backoff * 1.5, 8)
        }
    }

    private func markTerminal(_ error: SatmuxError) {
        failed = error
        for worker in workers { worker.cancel() }
        // Retain the workers and active carriers until their cleanup, so stop can await them.
        for carrier in carriers.values {
            Task { await carrier.close(error) }
        }
    }
}

private func authenticate(_ transport: any SatmuxTransport, psk: Data, session: Data) async throws {
    try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask {
            let nonce = try await readExactly(32, transport: transport, eof: .unavailable)
            try await transport.write(SatmuxWire.clientHello(psk: psk, nonce: nonce, sessionID: session))
            // The pinned relay signals a rejected PSK by closing without a server proof.
            let proof = try await readExactly(32, transport: transport, eof: .authenticationFailed)
            guard try SatmuxWire.validServerProof(proof, psk: psk, nonce: nonce, sessionID: session) else {
                throw SatmuxError.authenticationFailed
            }
        }
        group.addTask {
            try await Task.sleep(for: .seconds(10))
            throw SatmuxError.connectionTimedOut
        }
        do {
            _ = try await group.next()
            group.cancelAll()
        } catch {
            group.cancelAll()
            await transport.close()
            throw error
        }
    }
}

private func readExactly(
    _ count: Int, transport: any SatmuxTransport, eof: SatmuxError
) async throws -> Data {
    var data = Data()
    while data.count < count {
        try Task.checkCancellation()
        let remaining = count - data.count
        guard let next = try await transport.read(maximumBytes: remaining) else { throw eof }
        guard !next.isEmpty, next.count <= remaining else { throw SatmuxError.protocolViolation }
        data.append(next)
    }
    return data
}
