import Foundation
import SatmuxCore
import TCPAdapter

/// All adapter calls and flow mutations are confined to the tunnel queue.
final class FlowBridge {
    private final class Flow {
        let id: UInt64
        var stream: SatmuxStream?
        var openTask: Task<Void, Never>?
        var uploadTask: Task<Void, Never>?
        var downloadTask: Task<Void, Never>?
        var queuedUpload = [Data]()
        var uploadBytes = 0
        var delivery: Delivery?
        var upstreamClosed = false
        var localEOF = false
        var localFINSent = false
        var remoteEOFSince: ContinuousClock.Instant?

        var remoteEOF: Bool { remoteEOFSince != nil }

        init(_ id: UInt64) {
            self.id = id
        }
    }

    private struct Delivery {
        var remaining: Data
        var progress: ContinuousClock.Instant
        let response: CheckedContinuation<Void, Error>
    }

    private let queue: DispatchQueue
    private let pool: CarrierPool
    private var adapter: TCPPacketAdapter?
    private var timer: DispatchSourceTimer?
    private var flows = [UInt64: Flow]()
    private var uploadBytes = 0
    private let maxFlows = 128
    // One 19,520-byte lwIP receive window for each of the 128 flows fits in this budget.
    private let uploadLimit = 3 * 1024 * 1024
    private let streamUploadLimit = 64 * 1024

    init(queue: DispatchQueue, pool: CarrierPool, output: @escaping (Data, Int32) -> Void) throws {
        self.queue = queue
        self.pool = pool
        adapter = try TCPPacketAdapter(
            onPacket: output,
            onOpen: { [weak self] in self?.open($0, host: $1, port: $2) },
            onData: { [weak self] in self?.enqueueUpload($0, data: $1) },
            onEOF: { [weak self] in self?.localEOF($0) },
            onReset: { [weak self] in self?.drop($0, resetAdapter: false) }
        )

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(50), leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in self?.tick() }
        self.timer = timer
        timer.resume()
    }

    func input(_ packet: Data, family: Int32) {
        adapter?.input(packet, family: family)
    }

    func close() {
        timer?.cancel()
        timer = nil
        for id in Array(flows.keys) {
            drop(id, resetAdapter: true)
        }
        adapter?.close()
        adapter = nil
    }

    private func tick() {
        adapter?.tick()
        let now = ContinuousClock.now
        for flow in Array(flows.values) {
            if let eof = flow.remoteEOFSince, eof.duration(to: now) >= .seconds(30) {
                drop(flow.id, resetAdapter: true)
            } else if flow.delivery != nil {
                flush(flow)
            }
        }
    }

    private func open(_ id: UInt64, host: String, port: UInt16) {
        guard flows.count < maxFlows else {
            queue.async { [weak self] in self?.adapter?.reset(id) }
            return
        }
        let flow = Flow(id)
        flows[id] = flow
        flow.openTask = Task { [weak self, pool, queue] in
            do {
                let stream = try await pool.open(host: host, port: port)
                queue.async { [weak self] in
                    guard let self, let active = self.flows[id] else {
                        Task { await stream.cancel() }
                        return
                    }
                    active.openTask = nil
                    active.stream = stream
                    self.download(active, stream: stream)
                    self.upload(active)
                }
            } catch {
                queue.async { [weak self] in self?.drop(id, resetAdapter: true) }
            }
        }
    }

    private func enqueueUpload(_ id: UInt64, data: Data) {
        guard let flow = flows[id], !flow.upstreamClosed, !flow.remoteEOF, !data.isEmpty else { return }
        guard data.count <= streamUploadLimit - flow.uploadBytes,
              data.count <= uploadLimit - uploadBytes else {
            // The adapter can invoke this callback from inside its TCP input routine.
            queue.async { [weak self] in self?.drop(id, resetAdapter: true) }
            return
        }
        flow.uploadBytes += data.count
        uploadBytes += data.count
        flow.queuedUpload.append(data)
        upload(flow)
    }

    private func localEOF(_ id: UInt64) {
        guard let flow = flows[id] else { return }
        flow.localEOF = true
        upload(flow)
    }

    private func upload(_ flow: Flow) {
        guard flows[flow.id] === flow, let stream = flow.stream, flow.uploadTask == nil else { return }
        if flow.upstreamClosed || flow.remoteEOF {
            if flow.localEOF && flow.remoteEOF { retire(flow) }
            return
        }
        let id = flow.id
        let batch: Data
        if !flow.queuedUpload.isEmpty {
            var combined = Data()
            var count = 0
            for chunk in flow.queuedUpload {
                if !combined.isEmpty && combined.count + chunk.count > 16 * 1024 { break }
                combined.append(chunk)
                count += 1
            }
            flow.queuedUpload.removeFirst(count)
            batch = combined
        } else {
            batch = Data()
            guard flow.localEOF, !flow.localFINSent else { return }
        }

        flow.uploadTask = Task { [weak self, queue] in
            do {
                if batch.isEmpty {
                    try await stream.finish()
                } else {
                    try await stream.send(batch)
                }
                queue.async { [weak self] in
                    guard let self, let active = self.flows[id] else { return }
                    active.uploadTask = nil
                    if batch.isEmpty {
                        active.localFINSent = true
                        if active.remoteEOF { self.retire(active) }
                    } else {
                        active.uploadBytes -= batch.count
                        self.uploadBytes -= batch.count
                        self.adapter?.acknowledge(id, bytes: batch.count)
                        self.upload(active)
                    }
                }
            } catch SatmuxError.streamReset {
                queue.async { [weak self] in
                    guard let self, let active = self.flows[id] else { return }
                    // Remote FIN can end writes while previously received data is still draining.
                    // The download task decides whether to emit FIN or RST after delivering it.
                    active.uploadTask = nil
                    active.upstreamClosed = true
                    self.uploadBytes -= active.uploadBytes
                    active.uploadBytes = 0
                    active.queuedUpload.removeAll()
                    self.upload(active)
                }
            } catch {
                queue.async { [weak self] in self?.drop(id, resetAdapter: true) }
            }
        }
    }

    private func download(_ flow: Flow, stream: SatmuxStream) {
        let id = flow.id
        flow.downloadTask = Task { [weak self, queue] in
            do {
                while let data = try await stream.receive() {
                    if !data.isEmpty {
                        try await withCheckedThrowingContinuation { (response: CheckedContinuation<Void, Error>) in
                            queue.async { [weak self] in
                                guard let self, let active = self.flows[id] else {
                                    response.resume(throwing: CancellationError())
                                    return
                                }
                                active.delivery = Delivery(
                                    remaining: data, progress: .now, response: response
                                )
                                self.flush(active)
                            }
                        }
                    }
                }
                queue.async { [weak self] in
                    guard let self, let active = self.flows[id] else { return }
                    active.remoteEOFSince = .now
                    active.downloadTask = nil
                    self.adapter?.finish(id)
                    self.upload(active)
                }
            } catch {
                queue.async { [weak self] in self?.drop(id, resetAdapter: true) }
            }
        }
    }

    private func flush(_ flow: Flow) {
        guard flows[flow.id] === flow, var delivery = flow.delivery, let adapter else { return }
        let accepted = adapter.send(delivery.remaining, to: flow.id)
        guard flows[flow.id] === flow else { return }
        if accepted == delivery.remaining.count {
            flow.delivery = nil
            delivery.response.resume()
        } else if accepted > 0 {
            delivery.remaining.removeFirst(accepted)
            delivery.progress = .now
            flow.delivery = delivery
        } else if delivery.progress.duration(to: .now) >= .seconds(30) {
            drop(flow.id, resetAdapter: true)
        }
    }

    private func retire(_ flow: Flow) {
        guard flows[flow.id] === flow else { return }
        flows.removeValue(forKey: flow.id)
        uploadBytes -= flow.uploadBytes
    }

    private func drop(_ id: UInt64, resetAdapter: Bool) {
        guard let flow = flows.removeValue(forKey: id) else { return }
        uploadBytes -= flow.uploadBytes
        flow.openTask?.cancel()
        flow.uploadTask?.cancel()
        flow.downloadTask?.cancel()
        flow.delivery?.response.resume(throwing: CancellationError())
        flow.delivery = nil
        if let stream = flow.stream {
            Task { await stream.cancel() }
        }
        if resetAdapter {
            adapter?.reset(id)
        }
    }
}
