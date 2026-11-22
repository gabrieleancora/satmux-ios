import Darwin
import Foundation

struct RelayProfile: Codable, Sendable {
    static let configurationKey = "satmuxProfile"
    static let credentialReferenceKey = "satmuxCredentialReference"

    var endpoint = ""
    var bootstrapIP = ""
    var port: UInt16 = 8444
    var tlsName = ""
    var carrierCount = 4
    var wifiOnly = true
    var developmentPlaintext = false

    var verifiedName: String? {
        developmentPlaintext ? nil : (tlsName.isEmpty ? endpoint : tlsName)
    }

    func validate() throws {
        guard Self.isIP(endpoint) || Self.isDNSName(endpoint) else {
            throw TunnelIssue.invalidEndpoint
        }
        guard bootstrapIP.isEmpty || Self.isIP(bootstrapIP) else {
            throw TunnelIssue.invalidBootstrap
        }
        guard port > 0, (1...12).contains(carrierCount) else {
            throw TunnelIssue.invalidProfile
        }
        if !developmentPlaintext {
            guard let verifiedName, Self.isDNSName(verifiedName) || Self.isIP(verifiedName) else {
                throw TunnelIssue.invalidTLSName
            }
        }
        #if !DEBUG
        guard !developmentPlaintext else { throw TunnelIssue.invalidProfile }
        #endif
    }

    static func isIP(_ value: String) -> Bool {
        var ipv4 = in_addr()
        var ipv6 = in6_addr()
        return inet_pton(AF_INET, value, &ipv4) == 1 || inet_pton(AF_INET6, value, &ipv6) == 1
    }

    private static func isDNSName(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 253 else { return false }
        return value.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            guard (1...63).contains(label.utf8.count), label.first != "-", label.last != "-" else {
                return false
            }
            return label.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
            }
        }
    }

    static func decode(_ configuration: [String: Any]?) throws -> RelayProfile {
        guard let data = configuration?[configurationKey] as? Data, data.count <= 4096,
              let profile = try? JSONDecoder().decode(RelayProfile.self, from: data) else {
            throw TunnelIssue.invalidProfile
        }
        try profile.validate()
        return profile
    }

    static func parsePSK(_ text: String) throws -> Data {
        var result = Data()
        var highNibble: UInt8?
        for byte in text.utf8 {
            if highNibble == nil && (byte == 32 || (9...13).contains(byte)) { continue }
            let digit: UInt8
            switch byte {
            case 48...57: digit = byte - 48
            case 65...70: digit = byte - 55
            case 97...102: digit = byte - 87
            default: throw TunnelIssue.invalidKey
            }
            if let high = highNibble {
                result.append(high * 16 + digit)
                highNibble = nil
            } else {
                highNibble = digit
            }
        }
        guard highNibble == nil, (1...4096).contains(result.count) else {
            throw TunnelIssue.invalidKey
        }
        return result
    }
}

enum TunnelIssue: Int, CustomNSError, LocalizedError {
    case invalidProfile = 1
    case invalidEndpoint
    case invalidBootstrap
    case invalidTLSName
    case invalidKey
    case credentialUnavailable
    case nameResolution
    case authentication
    case certificate
    case unreachable
    case routing
    case adapter
    case cancelled
    case reconnectExpired
    case activeVPN

    static let errorDomain = "Satmux.Tunnel"

    var errorCode: Int { rawValue }
    var errorUserInfo: [String: Any] { [NSLocalizedDescriptionKey: message] }
    var errorDescription: String? { message }

    var message: String {
        switch self {
        case .invalidProfile: return "Check the relay port, carrier count, and transport mode."
        case .invalidEndpoint: return "Enter a relay IP address or DNS hostname."
        case .invalidBootstrap: return "Enter an IPv4 or IPv6 address for the bootstrap IP."
        case .invalidTLSName: return "Enter the hostname or IP address covered by the relay certificate."
        case .invalidKey: return "Enter the relay’s pre-shared key as hexadecimal."
        case .credentialUnavailable: return "Unlock the device and re-enter the relay key. Check Keychain sharing if this persists."
        case .nameResolution: return "The relay hostname could not be resolved. Check Wi-Fi or enter a bootstrap IP."
        case .authentication: return "The relay rejected the pre-shared key. Check that the app and relay use the same key."
        case .certificate: return "The relay certificate failed verification. Check its name, expiration, and trust chain."
        case .unreachable: return "The relay did not respond. Check its address and port, and sign in to captive Wi-Fi first."
        case .routing: return "iOS could not install the VPN’s routes or DNS settings."
        case .adapter: return "The tunnel could not start its TCP adapter."
        case .cancelled: return "The VPN connection was stopped."
        case .reconnectExpired: return "The relay stayed unreachable during reconnect. Restore your network and connect again."
        case .activeVPN: return "Disconnect the current Satmux VPN before changing its profile."
        }
    }

    static func display(_ error: Error) -> String {
        let value = error as NSError
        if value.domain == errorDomain, let issue = Self(rawValue: value.code) {
            return issue.message
        }
        return "iOS could not complete the VPN operation. Check the VPN configuration and app signing."
    }
}

struct TunnelSnapshot: Codable {
    enum State: String, Codable {
        case connecting
        case connected
        case reconnecting
        case stopping
        case stopped
        case failed

        var title: String {
            switch self {
            case .connecting: return "Connecting"
            case .connected: return "Connected"
            case .reconnecting: return "Reconnecting"
            case .stopping: return "Disconnecting"
            case .stopped: return "Disconnected"
            case .failed: return "Connection failed"
            }
        }
    }

    static let request = Data("satmux-status-v1".utf8)
    var state: State = .stopped
    var readyCarriers = 0
    var roundTripMilliseconds: Double?
    var uploadedBytes: UInt64 = 0
    var downloadedBytes: UInt64 = 0
    var issueCode: Int?
}
