import Foundation
import Network
import NetworkExtension
import SatmuxCore

// The provider owns its mutable state on queue. System callbacks only enqueue work.
final class PacketTunnelProvider: NEPacketTunnelProvider, @unchecked Sendable {
    private struct Relay: Sendable {
        let profile: RelayProfile
        let ip: String
        let key: Data
    }

    private struct UnderlyingPath: Equatable {
        let available: Bool
        let interfaces: [String]
        let gateways: [Network.NWEndpoint]

        init(_ path: Network.NWPath) {
            available = path.status == .satisfied
            interfaces = path.availableInterfaces.filter {
                switch $0.type {
                case .wifi, .cellular, .wiredEthernet: return path.usesInterfaceType($0.type)
                default: return false
                }
            }.map(\.name).sorted()
            gateways = path.gateways
        }
    }

    private let queue = DispatchQueue(label: "net.satmux.tunnel")
    private var status = TunnelSnapshot()
    private var relay: Relay?
    private var pool: CarrierPool?
    private var poolTask: Task<Void, Never>?
    private var snapshotTask: Task<Void, Never>?
    private var bridge: FlowBridge?
    private var pathMonitor: NWPathMonitor?
    private var underlyingPath: UnderlyingPath?
    private var statusTimer: DispatchSourceTimer?
    private var reconnectDeadline: ContinuousClock.Instant?
    private var nextRebuild: ContinuousClock.Instant?
    private var startCompletion: ((Error?) -> Void)?
    private var startupWatchdog: DispatchWorkItem?
    private var stopCompletions = [() -> Void]()
    private var closingPools = [UUID: Task<Void, Never>]()
    private var runningSession: UUID?
    private var readingPackets = false
    private var uploadedOnRetiredPools: UInt64 = 0
    private var downloadedOnRetiredPools: UInt64 = 0

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        queue.async {
            guard self.status.state == .stopped || self.status.state == .failed else {
                completionHandler(TunnelIssue.invalidProfile)
                return
            }
            self.status = TunnelSnapshot(state: .connecting)
            self.runningSession = UUID()
            self.startCompletion = completionHandler
            self.watchStartup()
            self.uploadedOnRetiredPools = 0
            self.downloadedOnRetiredPools = 0
            do {
                guard let config = self.protocolConfiguration as? NETunnelProviderProtocol,
                      let ip = config.serverAddress, RelayProfile.isIP(ip),
                      let reference = config.providerConfiguration?[RelayProfile.credentialReferenceKey] as? Data else {
                    throw TunnelIssue.invalidProfile
                }
                let profile = try RelayProfile.decode(config.providerConfiguration)
                self.relay = Relay(profile: profile, ip: ip, key: try RelayKeychain.read(reference: reference))
                self.startPool()
            } catch {
                self.fail(error as? TunnelIssue ?? .invalidProfile)
            }
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        queue.async {
            self.stopCompletions.append(completionHandler)
            guard self.status.state != .stopping else { return }
            self.status.state = .stopping
            self.finishStart(TunnelIssue.cancelled)
            self.closeResources()
            let closing = Array(self.closingPools.values)
            Task {
                for pool in closing { await pool.value }
                self.queue.async {
                    self.status = TunnelSnapshot()
                    let completions = self.stopCompletions
                    self.stopCompletions.removeAll()
                    for complete in completions { complete() }
                }
            }
        }
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        queue.async {
            guard messageData == TunnelSnapshot.request else {
                completionHandler?(nil)
                return
            }
            completionHandler?(try? JSONEncoder().encode(self.status))
        }
    }

    private func watchStartup() {
        let watchdog = DispatchWorkItem { [weak self] in
            guard let self, self.status.state == .connecting else { return }
            self.fail(self.bridge == nil ? .unreachable : .routing)
        }
        startupWatchdog = watchdog
        queue.asyncAfter(deadline: .now() + .seconds(25), execute: watchdog)
    }

    private func startPool() {
        guard let relay, pool == nil, closingPools.isEmpty else { return }
        nextRebuild = nil
        let candidate = CarrierPool(configuration: .init(psk: relay.key, carrierCount: relay.profile.carrierCount)) {
            try await NetworkTransport.connect(
                host: relay.ip, port: relay.profile.port, tlsServerName: relay.profile.verifiedName,
                wifiOnly: relay.profile.wifiOnly
            )
        }
        pool = candidate
        poolTask = Task { [weak self, queue] in
            do {
                try await candidate.start()
                queue.async { [weak self] in self?.poolStarted(candidate) }
            } catch {
                queue.async { [weak self] in self?.poolFailed(candidate, error: error) }
            }
        }
    }

    private func poolStarted(_ candidate: CarrierPool) {
        guard pool === candidate, let relay else { return }
        poolTask = nil
        do {
            bridge = try FlowBridge(queue: queue, pool: candidate) { [weak self] packet, family in
                _ = self?.packetFlow.writePackets([packet], withProtocols: [NSNumber(value: family)])
            }
        } catch {
            fail(.adapter)
            return
        }

        if status.state == .connecting {
            // Authenticate first, then install settings and begin draining packetFlow.
            setTunnelNetworkSettings(networkSettings(relay)) { [weak self] error in
                guard let self else { return }
                self.queue.async {
                    guard self.pool === candidate, self.status.state == .connecting else { return }
                    if error != nil {
                        self.fail(.routing)
                        return
                    }
                    self.status.state = .connected
                    self.watchNetwork(wifiOnly: relay.profile.wifiOnly)
                    self.readPackets()
                    self.finishStart(nil)
                }
            }
        } else if status.state == .reconnecting {
            // Observe a live carrier before reporting the recovered state.
            sampleStatus()
        }
    }

    private func poolFailed(_ candidate: CarrierPool, error: Error) {
        guard pool === candidate else { return }
        let issue = issueForCarrier(error)
        if status.state == .connecting || issue == .authentication || issue == .certificate {
            fail(issue)
        } else {
            retirePool()
            // Retry within the recovery window after a failed pool startup.
            nextRebuild = ContinuousClock.now.advanced(by: .seconds(2))
        }
    }

    private func networkSettings(_ relay: Relay) -> NEPacketTunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: relay.ip)
        settings.mtu = 1280

        let ipv4 = NEIPv4Settings(addresses: ["192.0.2.2"], subnetMasks: ["255.255.255.255"])
        ipv4.includedRoutes = [.default()]
        settings.ipv4Settings = ipv4

        let ipv6 = NEIPv6Settings(addresses: ["fd71:95b1:6a56::2"], networkPrefixLengths: [64])
        ipv6.includedRoutes = [.default()]
        settings.ipv6Settings = ipv6

        // Let iOS issue encrypted DNS queries over TCP; no DNS listener runs here.
        let dns = NEDNSOverTLSSettings(servers: ["1.1.1.1", "2606:4700:4700::1111"])
        dns.serverName = "one.one.one.one"
        dns.matchDomains = [""]
        settings.dnsSettings = dns
        return settings
    }

    private func readPackets() {
        guard !readingPackets, let session = runningSession,
              status.state == .connected || status.state == .reconnecting else { return }
        readingPackets = true
        packetFlow.readPackets { [weak self] packets, protocols in
            guard let self else { return }
            self.queue.async {
                self.readingPackets = false
                if let bridge = self.bridge, self.runningSession == session,
                   self.status.state == .connected || self.status.state == .reconnecting {
                    for (packet, family) in zip(packets, protocols) {
                        bridge.input(packet, family: family.int32Value)
                    }
                }
                self.readPackets()
            }
        }
    }

    private func watchNetwork(wifiOnly: Bool) {
        let monitor = wifiOnly ? NWPathMonitor(requiredInterfaceType: .wifi) : NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self, weak monitor] path in
            guard let self, let monitor, self.pathMonitor === monitor else { return }
            self.pathChanged(UnderlyingPath(path))
        }
        pathMonitor = monitor
        monitor.start(queue: queue)

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(500), leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in self?.updateRecovery() }
        statusTimer = timer
        timer.resume()
    }

    private func pathChanged(_ path: UnderlyingPath) {
        guard status.state == .connected || status.state == .reconnecting else { return }
        let previous = underlyingPath
        underlyingPath = path
        guard previous != path, previous != nil || !path.available else { return }
        beginRecovery()
        retirePool()
        if path.available {
            startPool()
        }
    }

    private func updateRecovery() {
        if let deadline = reconnectDeadline, ContinuousClock.now >= deadline {
            fail(.reconnectExpired)
            return
        }
        if status.state == .reconnecting, pool == nil, underlyingPath?.available == true,
           nextRebuild.map({ ContinuousClock.now >= $0 }) ?? true {
            startPool()
        }
        sampleStatus()
    }

    private func sampleStatus() {
        guard let pool, snapshotTask == nil else { return }
        snapshotTask = Task { [weak self, queue] in
            let sample = await pool.snapshot()
            queue.async { [weak self] in
                guard let self, self.pool === pool else { return }
                self.snapshotTask = nil
                self.status.readyCarriers = sample.readyCarriers
                self.status.roundTripMilliseconds = sample.roundTripMilliseconds
                self.status.uploadedBytes = self.uploadedOnRetiredPools + sample.uploadedBytes
                self.status.downloadedBytes = self.downloadedOnRetiredPools + sample.downloadedBytes
                if let failure = sample.failure {
                    self.fail(self.issueForCarrier(failure))
                } else if sample.readyCarriers == 0 && self.status.state == .connected {
                    self.beginRecovery()
                } else if sample.readyCarriers > 0 && self.status.state == .reconnecting &&
                            self.bridge != nil && self.underlyingPath?.available != false {
                    self.status.state = .connected
                    self.status.issueCode = nil
                    self.reconnectDeadline = nil
                    self.reasserting = false
                }
            }
        }
    }

    private func beginRecovery() {
        guard status.state != .reconnecting else { return }
        reconnectDeadline = ContinuousClock.now.advanced(by: .seconds(30))
        status.state = .reconnecting
        status.issueCode = TunnelIssue.unreachable.rawValue
        reasserting = true
    }

    private func retirePool() {
        bridge?.close()
        bridge = nil
        let starting = poolTask
        starting?.cancel()
        poolTask = nil
        snapshotTask?.cancel()
        snapshotTask = nil
        if let pool {
            self.pool = nil
            uploadedOnRetiredPools = status.uploadedBytes
            downloadedOnRetiredPools = status.downloadedBytes
            let id = UUID()
            let close = Task { [weak self, queue] in
                await pool.stop()
                await starting?.value
                queue.async { [weak self] in self?.finishedClosing(id) }
            }
            closingPools[id] = close
        }
        status.readyCarriers = 0
        status.roundTripMilliseconds = nil
    }

    private func finishedClosing(_ id: UUID) {
        closingPools.removeValue(forKey: id)
        if status.state == .connecting { startPool() }
    }

    private func fail(_ issue: TunnelIssue) {
        let starting = startCompletion != nil
        status.state = .failed
        status.issueCode = issue.rawValue
        closeResources()
        if starting {
            finishStart(issue)
        } else {
            cancelTunnelWithError(issue)
        }
    }

    private func finishStart(_ error: Error?) {
        startupWatchdog?.cancel()
        startupWatchdog = nil
        let completion = startCompletion
        startCompletion = nil
        completion?(error)
    }

    private func closeResources() {
        runningSession = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        statusTimer?.cancel()
        statusTimer = nil
        underlyingPath = nil
        reconnectDeadline = nil
        nextRebuild = nil
        reasserting = false
        retirePool()
        relay = nil
    }

    private func issueForCarrier(_ error: Error) -> TunnelIssue {
        switch error as? SatmuxError {
        case .authenticationFailed: return .authentication
        case .certificateRejected: return .certificate
        default: return .unreachable
        }
    }
}
