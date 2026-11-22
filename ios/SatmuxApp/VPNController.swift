import Combine
import Foundation
import NetworkExtension

@MainActor
final class VPNController: ObservableObject {
    @Published var profile = RelayProfile()
    @Published var portText = "8444"
    @Published var psk = ""
    @Published private(set) var hasStoredKey = false
    @Published private(set) var isBusy = false
    @Published private(set) var status = TunnelSnapshot()
    @Published private(set) var errorText: String?

    private var manager: NETunnelProviderManager?
    private var loaded = false
    private var lastStatus: NEVPNStatus = .invalid
    private var statusRequestVersion = 0
    private var pendingStatusRequest: Int?
    private var expectedDisconnect = false

    private var providerBundleIdentifier: String? {
        Bundle.main.bundleIdentifier.map { $0 + ".tunnel" }
    }

    var canRetryLoad: Bool {
        !loaded && !isBusy && errorText != nil
    }

    var canEdit: Bool {
        loaded && !isBusy && (status.state == .stopped || status.state == .failed)
    }

    var canDisconnect: Bool {
        !isBusy && (status.state == .connected || status.state == .connecting || status.state == .reconnecting)
    }

    var diagnostics: String {
        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
        let rtt = status.roundTripMilliseconds.map { String(format: "%.1f", $0) } ?? "unavailable"
        return """
        Satmux \(appVersion) (\(build))
        State: \(status.state.rawValue)
        Ready carriers: \(status.readyCarriers)
        Relay RTT in milliseconds: \(rtt)
        Uploaded payload bytes: \(status.uploadedBytes)
        Downloaded payload bytes: \(status.downloadedBytes)
        Error code: \(status.issueCode.map(String.init) ?? "none")
        """
    }

    func load() async {
        guard !loaded, !isBusy else { return }
        isBusy = true
        errorText = nil
        defer {
            isBusy = false
            refresh()
        }
        do {
            manager = try await loadOwnedManager()
            if let config = manager?.protocolConfiguration as? NETunnelProviderProtocol {
                if let saved = try? RelayProfile.decode(config.providerConfiguration) {
                    profile = saved
                    portText = String(profile.port)
                } else {
                    errorText = TunnelIssue.invalidProfile.message
                }
                hasStoredKey = config.providerConfiguration?[RelayProfile.credentialReferenceKey] is Data
            }
            loaded = true
        } catch {
            errorText = TunnelIssue.display(error)
        }
    }

    func connect() async {
        guard canEdit else { return }
        isBusy = true
        expectedDisconnect = false
        errorText = nil
        status = TunnelSnapshot(state: .connecting)
        defer { isBusy = false }

        do {
            guard let port = UInt16(portText), let bundleID = providerBundleIdentifier else {
                throw TunnelIssue.invalidProfile
            }
            let trimmed = CharacterSet.whitespacesAndNewlines
            var updated = profile
            updated.endpoint = updated.endpoint.trimmingCharacters(in: trimmed)
            updated.bootstrapIP = updated.bootstrapIP.trimmingCharacters(in: trimmed)
            updated.tlsName = updated.tlsName.trimmingCharacters(in: trimmed)
            updated.port = port
            try updated.validate()

            let relayIP = try await RelayAddress.resolve(updated)
            let existing = try await loadOwnedManager()
            try requireInactive(existing)
            let selected = existing ?? NETunnelProviderManager()
            let previous = selected.protocolConfiguration as? NETunnelProviderProtocol
            let previousReference = previous?.providerConfiguration?[RelayProfile.credentialReferenceKey] as? Data
            let newKey: Data?
            if psk.isEmpty {
                guard let previousReference else { throw TunnelIssue.invalidKey }
                _ = try await Task.detached(priority: .utility) {
                    try RelayKeychain.read(reference: previousReference)
                }.value
                newKey = nil
            } else {
                newKey = try RelayProfile.parsePSK(psk)
            }

            let settings = NETunnelProviderProtocol()
            settings.providerBundleIdentifier = bundleID
            settings.serverAddress = relayIP
            settings.includeAllNetworks = true
            settings.disconnectOnSleep = false
            let profileData = try JSONEncoder().encode(updated)

            // Keep the previous key until the new reference is committed to VPN preferences.
            let newReference = try await Task.detached(priority: .utility) {
                try newKey.map(RelayKeychain.add)
            }.value
            guard let committedReference = newReference ?? previousReference else {
                throw TunnelIssue.credentialUnavailable
            }
            settings.providerConfiguration = [
                RelayProfile.configurationKey: profileData,
                RelayProfile.credentialReferenceKey: committedReference
            ]
            selected.protocolConfiguration = settings
            selected.localizedDescription = "Satmux"
            selected.isEnabled = true
            selected.isOnDemandEnabled = false
            do {
                try await selected.saveToPreferences()
            } catch {
                if let newReference { try? RelayKeychain.delete(reference: newReference) }
                throw error
            }
            if newReference != nil, let previousReference {
                try? RelayKeychain.delete(reference: previousReference)
            }

            profile = updated
            portText = String(updated.port)
            psk.removeAll()
            hasStoredKey = true
            manager = selected
            try await selected.loadFromPreferences()
            guard let session = selected.connection as? NETunnelProviderSession else {
                throw TunnelIssue.invalidProfile
            }
            try session.startTunnel(options: nil)
            lastStatus = .connecting
        } catch {
            recordFailure(error)
        }
    }

    func disconnect() {
        guard canDisconnect else { return }
        expectedDisconnect = true
        status.state = .stopping
        manager?.connection.stopVPNTunnel()
    }

    func reset() async {
        guard canEdit else { return }
        isBusy = true
        errorText = nil
        defer { isBusy = false }
        do {
            let owned = try await loadOwnedManager()
            try requireInactive(owned)
            try await owned?.removeFromPreferences()
            manager = nil
            hasStoredKey = false
            profile = RelayProfile()
            portText = String(profile.port)
            psk.removeAll()
            lastStatus = .invalid
            status = TunnelSnapshot()
            try RelayKeychain.deleteAll()
        } catch {
            recordFailure(error)
        }
    }

    func refresh() {
        guard let session = manager?.connection as? NETunnelProviderSession else { return }
        if isBusy { return }
        let current = session.status
        if current == .invalid || current == .disconnected {
            if lastStatus != .disconnected && lastStatus != .invalid {
                if expectedDisconnect || lastStatus == .disconnecting {
                    status = TunnelSnapshot()
                } else {
                    fetchDisconnectError(session)
                }
            }
            expectedDisconnect = false
            pendingStatusRequest = nil
            lastStatus = current
            return
        }
        lastStatus = current

        switch current {
        case .connecting: status.state = .connecting
        case .connected: status.state = .connected
        case .reasserting: status.state = .reconnecting
        case .disconnecting: status.state = .stopping
        default: return
        }
        if current == .connected || current == .reasserting {
            requestSnapshot(session)
        }
    }

    private func requireInactive(_ manager: NETunnelProviderManager?) throws {
        guard let status = manager?.connection.status else { return }
        guard status == .disconnected || status == .invalid else { throw TunnelIssue.activeVPN }
    }

    private func loadOwnedManager() async throws -> NETunnelProviderManager? {
        guard let bundleID = providerBundleIdentifier else { throw TunnelIssue.invalidProfile }
        let managers: [NETunnelProviderManager] = try await withCheckedThrowingContinuation { continuation in
            NETunnelProviderManager.loadAllFromPreferences { managers, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: managers ?? []) }
            }
        }
        return managers.first {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == bundleID
        }
    }

    private func fetchDisconnectError(_ session: NETunnelProviderSession) {
        status.state = .stopping
        session.fetchLastDisconnectError { [weak self] error in
            Task { @MainActor in
                guard let self, self.manager?.connection === session,
                      session.status == .disconnected || session.status == .invalid else { return }
                if let error {
                    self.recordFailure(error)
                } else {
                    self.status = TunnelSnapshot()
                }
            }
        }
    }

    private func requestSnapshot(_ session: NETunnelProviderSession) {
        guard pendingStatusRequest == nil else { return }
        statusRequestVersion += 1
        let request = statusRequestVersion
        pendingStatusRequest = request
        do {
            try session.sendProviderMessage(TunnelSnapshot.request) { [weak self] data in
                Task { @MainActor in
                    guard let self, self.pendingStatusRequest == request else { return }
                    self.pendingStatusRequest = nil
                    guard self.manager?.connection === session,
                          session.status == .connected || session.status == .reasserting,
                          let data, data.count <= 2048,
                          let snapshot = try? JSONDecoder().decode(TunnelSnapshot.self, from: data) else { return }
                    self.status = snapshot
                    self.errorText = snapshot.issueCode.flatMap(TunnelIssue.init(rawValue:))?.message
                }
            }
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(3))
                if self?.pendingStatusRequest == request {
                    self?.pendingStatusRequest = nil
                }
            }
        } catch {
            pendingStatusRequest = nil
        }
    }

    private func recordFailure(_ error: Error) {
        let value = error as NSError
        let code = value.domain == TunnelIssue.errorDomain ? value.code : nil
        status = TunnelSnapshot(state: .failed, issueCode: code)
        errorText = TunnelIssue.display(error)
    }
}
