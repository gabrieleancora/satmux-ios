import Darwin
import Foundation

enum RelayAddress {
    static func resolve(_ profile: RelayProfile) async throws -> String {
        if !profile.bootstrapIP.isEmpty { return profile.bootstrapIP }
        if RelayProfile.isIP(profile.endpoint) { return profile.endpoint }

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                do {
                    continuation.resume(returning: try numericAddress(profile.endpoint))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func numericAddress(_ hostname: String) throws -> String {
        var query = addrinfo()
        query.ai_family = AF_UNSPEC
        query.ai_socktype = SOCK_STREAM
        query.ai_protocol = IPPROTO_TCP

        var results: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(hostname, nil, &query, &results) == 0, let first = results else {
            throw TunnelIssue.nameResolution
        }
        defer { freeaddrinfo(first) }

        var address: UnsafeMutablePointer<addrinfo>? = first
        while let entry = address?.pointee {
            defer { address = entry.ai_next }
            guard entry.ai_family == AF_INET || entry.ai_family == AF_INET6 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(entry.ai_addr, entry.ai_addrlen, &host, socklen_t(host.count),
                           nil, 0, NI_NUMERICHOST) == 0 {
                let result = String(cString: host)
                if RelayProfile.isIP(result) { return result }
            }
        }
        throw TunnelIssue.nameResolution
    }
}
