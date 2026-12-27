# Satmux validation record

## Linux checks

Validation host is x86-64 Fedora Linux, kernel 7.2.9, Python 3.14.10 and
OpenSSL 3.5.9. The protocol package was compiled with Swift 6.2.4 from
`docker.io/library/swift:6.2.4`. The kernel exposes CUBIC and Reno, so BBR
behavior was outside these tests.

```sh
python3 tests/interop/run.py
python3 tests/network/tcp_adapter.py
swift build --package-path ios/Packages/TCPAdapter
swift test --package-path ios/Packages/SatmuxCore --skip SatmuxInteropTests
python3 tests/interop/run.py --swift
```

With Podman and without a host Swift installation, the following runs the
same Swift checks. Python runs on the host and its loopback relay uses
ephemeral ports. The interoperability container shares that loopback and
mounts the source read-only. Unit tests run with an isolated network.

```sh
podman run --rm --network none --security-opt label=disable \
  -v "$PWD:/satmux:ro" docker.io/library/swift:6.2.4 \
  swift test --scratch-path /tmp/swift-tests \
  --package-path /satmux/ios/Packages/SatmuxCore --skip SatmuxInteropTests
python3 tests/interop/run.py --swift-container
```

| Group | Linux result |
| --- | --- |
| Pinned wire fixtures | Pass. Authentication labels and lengths, empty and fragmented frames, zlib boundaries, and PING/PONG match the Python reference. |
| Native Swift interoperability | Pass. The native core authenticates against the unmodified Python reference, transfers eight concurrent multi-frame payloads byte for byte with bounded per-flow windows, and rejects the wrong PSK. |
| Carrier lifecycle | Pass in controlled Swift transport tests. Carrier failure ends its streams, unrelated traffic survives, reconnect replaces the failed carrier without replay, and cancellation isolates one stream. |
| Relay stream semantics | Pass. Pipelined OPEN/DATA, raw and compressed multi-frame transfers, destination refusal, client FIN, and the upstream destination-EOF limitation are exercised. |
| Desktop proxy and origin TLS | Pass. Concurrent SOCKS5 transfers and HTTP CONNECT to a deterministic HTTPS origin work in both lab and TLS modes. The client rejects the wrong origin certificate identity. |
| Relay TLS | Pass. TLS 1.3, bad PSK, expired and untrusted certificates, wrong relay identity, and closure of a plaintext connection were exercised. |
| TCP adapter | Pass on Linux. Checksummed IPv4 and IPv6 handshakes, destination preservation, data, FIN, TIME_WAIT slot release, UDP error responses and restart. |
| Full resource and mobile transport validation | Pending. Linux exercises core buffer bounds. iOS process peak memory, CPU, energy, and Apple's Network.framework carrier TLS still require the signed build. |

The app and extension sources passed Swift 5-mode frontend parsing in Debug
and Release on Linux. The Xcode project references, plist files and shared
scheme passed structural checks. Run this syntax check with a Swift compiler.

```sh
swiftc -frontend -parse -swift-version 5 -DDEBUG \
  ios/Shared/*.swift ios/SatmuxApp/*.swift ios/SatmuxTunnel/*.swift
swiftc -frontend -parse -swift-version 5 \
  ios/Shared/*.swift ios/SatmuxApp/*.swift ios/SatmuxTunnel/*.swift
```

## Linux delay and loss measurements

`tests/network/lab.py` needs Linux unprivileged user namespaces,
`unshare`, `nsenter`, `ip`, `tc` with netem, and `ethtool`. It creates
two private network namespaces and shapes both directions on their veth link.
The 300 ms delay per direction gives roughly 600 ms RTT. At each direction
the 4.5 Mbps cap is shared by all carriers. The direct path to each HTTPS
origin crosses the same veth link. The relay-to-origin connection stays on
the relay host. Data is deterministic and its SHA-256 is checked.

```sh
for loss in 0 0.5 1; do
  python3 tests/network/lab.py --loss "$loss" --samples 2 \
    > "tests/network/results/linux-loss-${loss}.json"
done
```

The three Linux runs completed all 378 HTTPS requests with matching response
hashes. The single-carrier TLS desktop run was slower than direct for median
first byte in the fresh interactive bursts at all three loss levels. With
four carriers the warm TLS desktop run had lower fresh-burst median time to
first byte than direct in this test. At 1% loss several carrier setups had
worse bulk goodput than direct. The raw results retain these outcomes.
[0% loss](../../tests/network/results/linux-loss-0.json)
[0.5% loss](../../tests/network/results/linux-loss-0.5.json)
[1% loss](../../tests/network/results/linux-loss-1.json)

The harness reports a six-request interactive burst, a single bulk transfer,
cold desktop process plus carrier startup, and fresh versus reused origin
connections. It preserves per-request results, tail and median latency,
failure rate, goodput, and desktop process CPU and peak RSS. Sample counts
are small. Use repeated runs and representative device conditions for
product decisions. The Linux tests cannot select the mobile carrier default
or establish iOS performance.

## GitHub Actions iOS build

On 2026-12-27 the unsigned Release device build passed using macOS 15,
Xcode 16.4 (16F6), and the iOS 18.5 SDK at commit
`f0b84a272f6809024a639ea490f502e1224ff950`. The app and its embedded
Packet Tunnel extension both compiled and linked as arm64 Mach-O
executables. The [successful run](https://github.com/gabrieleancora/satmux-ios/actions/runs/52118241708)
uploaded the `Satmux-unsigned` IPA and build logs. The initial SDK build
exposed Darwin/lwIP IPv6 struct tag collisions, corrected in the private
lwIP port header without modifying the vendored sources.

The unsigned IPA is not installable on ordinary iOS devices. Signed
archive/export and physical-device tests remain unverified. Xcode
reported Swift concurrency warnings in FlowBridge, which should be
reviewed before migrating the target to Swift 6 language mode.
See [GitHub Actions build instructions](github-actions.md).

## Physical device and distribution gates

Xcode and the iOS SDK are unavailable on this Linux PC. Start on a Mac with a
development team that provisions the Packet Tunnel entitlement, and use a
physical iPhone or iPad. Record device model, OS, Xcode SDK, build, profile,
relay version, and network conditions with each result.

| Gate | Status and next action |
| --- | --- |
| Compile and sign | Unsigned arm64 SDK build passes in GitHub Actions. Configure valid development profiles for both targets, export a signed IPA, and install it on a registered device. |
| One-flow and background proof | Pending. Connect with one carrier, access a controlled HTTPS origin in Safari and a separate TCP app, then repeat after backgrounding and locking the phone. Correlate relay and origin traffic. |
| Resolver and route coverage | Pending. Confirm the system DoT destination traverses a Satmux stream over TCP 853, the outer relay socket stays off packetFlow, and IPv4, IPv6, IPv6-only and NAT64 paths follow documented policy. Repeat after Wi-Fi changes. |
| Unsupported UDP and platform fit | Pending. Capture QUIC attempts and TCP fallback, check UDP-dependent apps, account for system exceptions, and resolve the split-TCP interpretation of TN3120 before beta. |
| Recovery and credentials | Pending. Test loss and resumption, relay restart, expired reconnect window, repeated start/stop, Wi-Fi-only policy, startup before first unlock, and reset of profile and PSK. |
| Mobile TLS and limits | Pending. Repeat trust and PSK rejection with the actual extension, check small/large transfers under slow consumers and connection burst, record RAM, CPU, and energy. |
| Inflight evaluation | Pending. Check captive portal workflow and blocked relay port, then collect repeated direct, reference desktop, and iOS measurements with 1, 4, 8, and 12 carriers. |
| Distribution | Pending. Recheck current entitlement, privacy, VPN policy, and App Store review requirements before preparing any submission. |

No signed iOS build or physical-device test has run; the unsigned SDK build is verified in GitHub Actions. The TCP-only
design drops or rejects unsupported traffic, depending on the adapter and
packet type. Exact bypass, DNS and QUIC behavior remain device gates.
