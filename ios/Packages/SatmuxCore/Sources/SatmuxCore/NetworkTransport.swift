#if canImport(Network) && canImport(Security)
import Dispatch
import Foundation
import Network
import Security

public final class NetworkTransport: SatmuxTransport, @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue

    // Connection startup and EOF fields are confined to queue.
    private var startup: CheckedContinuation<Void, Error>?
    private var cancelled = false
    private var started = false
    private var readEnded = false

    private init(connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    /// Pass nil only for an explicitly enabled plaintext development profile.
    public static func connect(
        host: String, port: UInt16, tlsServerName: String?, wifiOnly: Bool = true
    ) async throws -> NetworkTransport {
        guard !host.isEmpty, let endpointPort = NWEndpoint.Port(rawValue: port), port != 0 else {
            throw SatmuxError.invalidConfiguration
        }

        let queue = DispatchQueue(label: "Satmux carrier")
        let verification = CertificateVerification()
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableFastOpen = false
        let tls: NWProtocolTLS.Options?
        if let tlsServerName {
            guard !tlsServerName.isEmpty, !tlsServerName.utf8.contains(0) else {
                throw SatmuxError.invalidConfiguration
            }

            let options = NWProtocolTLS.Options()
            let security = options.securityProtocolOptions
            sec_protocol_options_set_min_tls_protocol_version(security, .TLSv13)
            sec_protocol_options_set_tls_resumption_enabled(security, false)
            sec_protocol_options_set_tls_false_start_enabled(security, false)
            sec_protocol_options_set_peer_authentication_required(security, true)
            tlsServerName.withCString {
                sec_protocol_options_set_tls_server_name(security, $0)
            }
            sec_protocol_options_set_verify_block(security, { _, encryptedTrust, complete in
                let trust = sec_trust_copy_ref(encryptedTrust).takeRetainedValue()
                let policy = SecPolicyCreateSSL(true, tlsServerName as CFString)
                let trusted = SecTrustSetPolicies(trust, policy) == errSecSuccess &&
                    SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess &&
                    SecTrustEvaluateWithError(trust, nil)
                verification.rejected = !trusted
                complete(trusted)
            }, queue)
            tls = options
        } else {
            tls = nil
        }
        let parameters = NWParameters(tls: tls, tcp: tcp)
        if wifiOnly { parameters.requiredInterfaceType = .wifi }

        let connection = NWConnection(host: NWEndpoint.Host(host), port: endpointPort, using: parameters)
        let transport = NetworkTransport(connection: connection, queue: queue)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await transport.waitUntilReady(verification: verification) }
            group.addTask {
                try await Task.sleep(for: .seconds(12))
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
        return transport
    }

    public func read(maximumBytes: Int) async throws -> Data? {
        guard maximumBytes > 0 else { throw SatmuxError.invalidConfiguration }
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                if self.cancelled {
                    continuation.resume(throwing: SatmuxError.stopped)
                } else if self.readEnded {
                    continuation.resume(returning: nil)
                } else {
                    self.connection.receive(minimumIncompleteLength: 1, maximumLength: maximumBytes) {
                        data, _, finished, error in
                        if let error {
                            continuation.resume(throwing: error)
                        } else {
                            self.readEnded = finished
                            if let data, !data.isEmpty {
                                continuation.resume(returning: data)
                            } else if finished {
                                continuation.resume(returning: nil)
                            } else {
                                continuation.resume(throwing: SatmuxError.protocolViolation)
                            }
                        }
                    }
                }
            }
        }
    }

    public func write(_ data: Data) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                if self.cancelled {
                    continuation.resume(throwing: SatmuxError.stopped)
                } else {
                    self.connection.send(content: data, completion: .contentProcessed { error in
                        if let error { continuation.resume(throwing: error) }
                        else { continuation.resume() }
                    })
                }
            }
        }
    }

    public func close() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                self.cancelOnQueue()
                continuation.resume()
            }
        }
    }

    private func waitUntilReady(verification: CertificateVerification) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async {
                    if self.cancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    self.startup = continuation
                    self.connection.stateUpdateHandler = { [weak self] state in
                        guard let self, let startup = self.startup else { return }
                        switch state {
                        case .ready:
                            self.startup = nil
                            startup.resume()
                        case .failed:
                            self.startup = nil
                            startup.resume(throwing: verification.rejected
                                           ? SatmuxError.certificateRejected : SatmuxError.unavailable)
                        case .cancelled:
                            self.startup = nil
                            startup.resume(throwing: CancellationError())
                        default:
                            break
                        }
                    }
                    self.started = true
                    self.connection.start(queue: self.queue)
                }
            }
        } onCancel: {
            queue.async { self.cancelOnQueue() }
        }
    }

    private func cancelOnQueue() {
        guard !cancelled else { return }
        cancelled = true
        let pending = startup
        startup = nil
        if started { connection.cancel() }
        pending?.resume(throwing: CancellationError())
    }
}

// Accessed only on the connection's serial queue.
private final class CertificateVerification: @unchecked Sendable {
    var rejected = false
}
#endif
