# Satmux architecture and platform decision

## Remote stream tunnel prototype

The SwiftUI app owns the relay profile, shared Keychain credential, and
`NETunnelProviderManager` configuration. The extension owns routing, packet
processing, TCP adaptation, and warm TLS carriers. Its lifecycle is independent
of the UI. Origin TLS stays between the local application and the origin.

The packet adapter terminates the device-side TCP connection and maps its byte
stream to a remote Satmux OPEN. The ground relay dials the original destination
IP. Incoming stream bytes generate return TCP packets in the extension.
The embedded lwIP 2.2.1 stack supplies TCP state, retransmission, windows,
and checksums. [TCP adapter and dependency pin](../../ios/Packages/TCPAdapter/README.md) It takes IP input directly and has no localhost proxy listener. The
provider uses supported Network Extension settings for encrypted DNS instead
of parsing DNS packets or reconstructing destination names.

Apple's TN3120 supports a remote VPN on an insecure network and describes
packets as normally crossing the tunnel for injection at the server. It
explicitly excludes a local proxy listener, general DNS interception and
routing claimed traffic away from the remote VPN through another interface.
Satmux sends the traffic it supports through the configured ground relay,
but the relay reopens a TCP connection rather than injecting original IP
packets. This leaves the split-TCP architecture's fit with Apple guidance
**pending**. Treat the source as a device-development prototype. If the
architecture cannot satisfy that gate, the alternative is a coordinated
packet-native protocol and relay, which changes wire compatibility and may
lose split-TCP latency benefits.
[Apple TN3120](https://developer.apple.com/documentation/technotes/tn3120-expected-use-cases-for-network-extension-packet-tunnel-providers)
[Apple TN3134](https://developer.apple.com/documentation/technotes/tn3134-network-extension-provider-deployment)

## Routing and recovery

The prototype installs IPv4 and IPv6 default routes and configures
`NEDNSOverTLSSettings` with a resolver hostname and bootstrap addresses. The
initial carrier connects to a numeric relay bootstrap IP while validating
the separate TLS identity. If a relay hostname is entered without an explicit
bootstrap address, the app resolves it before installing the tunnel. The
extension requires underlying Wi-Fi by default, and rebuilds affected carriers
on a path change. Carrier or path loss ends the affected streams without
replaying application bytes. After losing all carriers, the extension keeps
its routes during a 30-second reconnect window, then exits if it cannot
recover. Device captures must establish resolver routing, family coverage,
relay exemptions, NAT64 behavior, and traffic behavior when the extension
exits. Apple's system routing exceptions still apply.
[Encrypted DNS settings](https://developer.apple.com/documentation/networkextension/nednsovertlssettings)
[Apple VPN routing behavior](https://developer.apple.com/documentation/networkextension/routing-your-vpn-network-traffic)

The service carries TCP only. UDP, QUIC, UDP-dependent apps, and a confirmed
browser fallback experience are outside the verified coverage. Connect only
after completing captive portal sign-in. Route installation and an
authenticated carrier are startup prerequisites. Live provider snapshots
report bounded aggregate metrics to the UI.

## Bounds and failure isolation

The core supports 1–12 carriers and selects among authenticated carriers
using recent byte load and in-flight opens, with four as the experimental
default. Each stream stays on its selected carrier and immediately queues OPEN.
Capacity is 32 active streams per carrier. Each carrier buffers up to 512 KiB
of incoming data with a 128 KiB per-stream ceiling. Outgoing queue allocation
allows one maximum wire data frame per stream and reserves control capacity.
The packet bridge caps in-flight flows at 128 and pending uploads at 64 KiB
per flow and 3 MiB in aggregate. It releases receive-window credit after the
carrier has consumed the upload. A slow or overloaded stream can be reset
independently. An origin that has finished and is still waiting for device EOF
releases its bridge flow after 30 seconds. Liveness uses 12-second PING intervals and reconnect backoff
with jitter. The limits are engineering defaults. Physical device memory and
energy measurements remain required before tuning or releasing a beta.

The core isolates stream and carrier failures. The reference destination EOF
releases both sides of its TCP stream, which limits origin half-close
semantics. The desktop launchers wrap the pinned reference without altering
these semantics. The relay's TLS frontend restricts its backend listener to
loopback. It caps established carriers through the listener, but the pinned
backend is intended for a user-operated relay with trusted PSK holders. Its
backend still has the upstream resource and destination policies.
