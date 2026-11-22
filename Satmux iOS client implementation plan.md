Build a native iPhone and iPad Satmux client that routes supported TCP traffic through a user-operated ground relay. Start with a wire-compatible prototype, then add the protections and device validation needed for a distributable beta. Preserve end-to-end HTTPS between apps and origins.

This is an implementation handoff for a coding agent. The primary deliverable is working source, reproducible build instructions, and test evidence. The architecture below is proposed; the first milestone must validate its iOS-specific assumptions before substantial UI work.

Repository: [Th0rgal/satmux](https://github.com/Th0rgal/satmux). Planning baseline: 11 November 2026. Pin an actual upstream commit at implementation start; do not treat the moving main branch or this plan as an authoritative protocol specification.

# Scope and defaults

| Decision | Default |
| - | - |
| Platform | Native Swift app and Network Extension; iOS and iPadOS 17 or later, subject to dependency validation |
| Routing | Device VPN for supported TCP traffic, within documented iOS routing exceptions |
| Core | Swift package for Satmux framing and carrier management; embedded userspace TCP stack for packet adaptation |
| Relay compatibility | Prove compatibility with the pinned Python server before introducing any protocol changes |
| Product | User supplies relay endpoint and PSK; no server provisioning or subscriptions |
| Carrier count | Configurable 1–12; start with 4 as an experimental mobile default and benchmark 1, 4, 8, and 12 |
| DNS | Prefer OS-configured encrypted DNS routed through the tunnel; validate this in milestone 0 |
| Distribution | Device development build first; beta readiness later; no automatic publishing |
| HTTPS | Preserve origin TLS; no root certificate installation or interception |

Exclude Ground-TLS fetch, arbitrary UDP, QUIC forwarding, per-app VPN selection, macOS shell integration, transparent content compression for HTTPS, and a custom browser from the first release. Never advertise complete protocol coverage or guaranteed acceleration. A TCP-only client may interrupt UDP-dependent apps.

The upstream project provides separate stream and ground-fetch paths. Its headline ground-fetch behavior does not describe transparent HTTPS tunneling. [Source](https://github.com/Th0rgal/satmux)

# Architecture and platform gate

The app owns configuration and starts a tunnel through NETunnelProviderManager. The extension owns packet processing, stream state, and remote carriers; it must continue independently of the app UI.

| Component | Responsibility |
| - | - |
| App | Connection controls, relay profile, credential entry, status, redacted diagnostics |
| PacketTunnelProvider | Configure routes and DNS; read and write packetFlow; coordinate startup and shutdown |
| TCP adapter | Convert IP packets into ordered TCP byte streams and synthesize TCP responses |
| SatmuxCore | Authentication, incremental frame parsing, multiplexing, compression, carrier scheduling |
| Relay transport | Long-lived TCP connections; authenticated TLS wrapper for beta distribution |
| Ground relay | Open destination TCP connections and return data using the existing Satmux stream protocol |

Connect the TCP adapter directly to SatmuxCore through callbacks or an embedded interface. Do not run a localhost SOCKS or HTTP listener inside the extension. Do not embed Python or invoke desktop scripts.

Apple supports custom packet-tunnel VPNs, but its guidance explicitly rejects using the provider as a local proxy listener or general DNS interceptor. The proposed packet-to-stream adapter is an engineering approach to validate, not an Apple endorsement or a guarantee of App Store approval. Verify that claimed traffic actually traverses the remote relay and document the fit with current guidance. If the design fails this gate, stop the device-wide implementation and propose a packet-native client plus relay extension, explaining that it changes compatibility and may lose the split-TCP latency benefit. Do not silently substitute a different VPN.

Sources: [Packet tunnel API](https://developer.apple.com/documentation/networkextension/nepackettunnelprovider), [expected use cases](https://developer.apple.com/documentation/technotes/tn3120-expected-use-cases-for-network-extension-packet-tunnel-providers), [deployment constraints](https://developer.apple.com/documentation/technotes/tn3134-network-extension-provider-deployment).

# Milestone 0 Resolve the expensive uncertainties

Complete these checks before building the full product:

1. Inspect repository instructions, pin the upstream SHA, and record the license. Read the full client and server implementation and extract an executable interoperability specification.

2. Confirm access to macOS, a compatible Xcode SDK, signing for a Packet Tunnel extension, and a physical iPhone. A Linux environment can support protocol fixtures and relay tests; it cannot validate the iOS extension. Continue portable work if these resources are missing, but report device gates as pending.

3. Select a maintained userspace TCP stack that supports direct packet input and stream callbacks, IPv4 and IPv6, flow control, and iOS arm64. Evaluate license compatibility, build size, memory, and cancellation. Pin the dependency. Do not write TCP from scratch. Reject dependencies that require hosting a proxy listener or private APIs.

4. Build a minimal signed extension that relays one TCP flow through one carrier to a test origin. Prove a response reaches Safari or a separate test app, then repeat with the controlling app backgrounded.

5. Test OS-configured DNS-over-HTTPS or DNS-over-TLS with bootstrap resolver addresses. Verify with captures that resolver traffic uses the remote carriers, that it does not recurse during relay connection, and that the selected deployment target supports the configuration.

6. Check the packet-to-stream approach against Apple's current documented use cases and record the conclusion separately from technical execution results.

Exit artifacts: architecture decision record, pinned dependencies, baseline protocol notes, one-flow proof, DNS-routing evidence, and an explicit pass/pending/fail for each gate. If encrypted DNS cannot work through supported settings, evaluate a narrow remote DNS/UDP relay extension as a separate change; do not invent an in-extension general DNS proxy.

Sources: [tunnel DNS settings](https://developer.apple.com/documentation/networkextension/netunnelnetworksettings/dnssettings), [encrypted DNS settings](https://developer.apple.com/documentation/networkextension/nednsoverhttpssettings).

# Milestone 1 Implement and verify the protocol core

Create a platform-independent SatmuxCore Swift package. Separate the byte transport from framing so tests can use deterministic in-memory streams and production can use Network.framework.

The following values are starting points observed in the current source. Recheck every item at the pinned commit and produce Python-generated golden fixtures.

| Element | Starting specification |
| - | - |
| Frame header | Network byte order, type uint8, stream ID uint32, payload length uint16; 7 bytes |
| OPEN | Type 1; UTF-8 host, NUL separator, uint16 destination port |
| Raw data | Type 4 |
| Compressed data | Type 5; independent zlib payloads |
| FIN and RST | Types 6 and 7 |
| PING and PONG | Types 8 and 9; 8-byte timestamp payload |
| Deferred fetch types | 10 and 11; not emitted by the first client |
| Typical data chunk | 16 KiB; enforce explicit encoded and decoded bounds |

Derive the complete authentication transcript, domain-separation strings, nonce and session lengths, PSK representation, and server verification from the source. Use platform HMAC-SHA256 and secure randomness. Do not infer PSK parsing from an example command.

Implement incremental parsing for arbitrary socket boundaries, ordered serialized writes per carrier, explicit stream ownership, cancellation, errors, and timeouts. Maintain bounded buffers. Specify a policy for unknown types, unknown stream IDs, duplicate opens, malformed lengths, and stream ID exhaustion. Prevent an individual stream cancellation from tearing down unrelated streams.

Create differential fixtures against the Python implementation for authentication, frame byte order, compression, PING/PONG, empty payloads, and error handling. Test fragmented and coalesced reads, truncated frames, decompression limits, invalid authentication, and allocation bounds.

Exit: the native core transfers byte-identical data against an unmodified pinned relay, including payloads larger than a frame and concurrent independent streams.

[Protocol source](https://github.com/Th0rgal/satmux/blob/main/satmux.py)

# Milestone 2 Implement carriers and stream lifecycle

Maintain a configurable carrier pool. Each logical stream stays on its assigned carrier until it closes. Port the upstream load-based selection behavior before tuning for mobile use; reserve capacity for new interactive streams without starving existing transfers.

Authenticate carriers before making them eligible. Send OPEN followed by initial client data in order without waiting for a separate remote open acknowledgment. Use TCP_NODELAY where supported. This pipelines stream establishment over an already warm carrier; it does not eliminate initial carrier setup or origin TLS round trips.

Use monotonic clocks for internal deadlines and load decay while preserving wire-compatible timestamp encoding. Add PING/PONG liveness checks, jittered reconnect backoff, a maximum reconnect rate, and explicit handling for authentication failures. Never retry bad credentials indefinitely.

Backpressure must propagate from the carrier to the TCP adapter's receive window. Define per-stream, per-carrier, and total memory budgets from device measurements; bound queued opens and concurrent streams. Avoid holding a global lock across a network await.

On carrier loss, fail its streams and establish fresh carriers. Never replay application bytes or silently move established streams to a replacement carrier. Test early DATA after OPEN, destination connection refusal, delayed connection setup, EOF in each direction, cancellation, and reset races.

Audit upstream FIN semantics explicitly. If the pinned server closes a stream on destination EOF instead of preserving a full half-close, document and test that compatibility limitation. Do not claim generic TCP equivalence; a semantics repair needs a coordinated server change.

Exit: many simultaneous streams work under backpressure; one carrier failure has bounded impact; no byte duplication, reordered stream data, or unbounded memory growth.

# Milestone 3 Integrate the iOS tunnel

Implement startTunnel and stopTunnel with exactly-once completion and cleanup. Model connecting, connected, reconnecting, stopping, stopped, and failed states explicitly. Start packet consumption and install routing settings in a documented order; do not show connected merely because a socket opened.

Use only supported Network Extension and Network.framework APIs. Keep relay connections on the underlying network and prove they do not feed back into packetFlow. Prefer a configurable bootstrap IP plus a separately verified TLS hostname to avoid DNS dependency loops. Re-resolve and refresh endpoint state safely after network changes.

Route IPv4 and IPv6 deliberately. The first complete beta must either tunnel both or explicitly prevent unsupported-family bypass for claimed traffic, with device evidence. An IPv4-only lab prototype must be labeled as such. Do not rely on stripping AAAA answers. Cover IPv6-only and NAT64 access in testing before claiming support.

Configure DNS through the validated OS settings path. Do not use fake DNS mappings or TLS SNI extraction to reconstruct hostnames in the first version. The TCP adapter normally supplies a destination IP; Satmux can open that IP while the original app retains its own TLS hostname and certificate validation.

Define unsupported UDP behavior. For the TCP-only prototype, avoid direct UDP bypass and use appropriate unreachable behavior where supported and consistent with the platform design. Test browser QUIC-to-TCP fallback; it is not guaranteed for arbitrary apps. Record apps and protocols that cannot operate. If handling unsupported traffic requires violating the platform gate, revisit the design instead of adding a hidden workaround.

On a path change, invalidate affected carriers and rebuild them; fail interrupted streams cleanly. Default to Wi-Fi for inflight use and do not silently move bulk transfers to cellular. Keep the UI usable while connectivity is unavailable.

Do not promise a kill switch. Define whether loss of every carrier keeps routing active during a bounded reconnect window, and what happens when the extension exits. Verify actual bypass behavior and document system exceptions. Captive portal login must work before connecting, with a clear disconnect path to return to the portal.

Exit: Safari HTTPS and a separate TCP test app work through the relay with the controlling UI suspended; DNS, IPv6, route-loop, and reconnect tests pass.

[Apple routing behavior and exceptions](https://developer.apple.com/documentation/networkextension/routing-your-vpn-network-traffic)

# Milestone 4 Build the app and credential handling

Provide a small SwiftUI interface:

- Relay hostname or bootstrap IP, port, TLS server name where needed, PSK, and advanced carrier count.

- Connect/disconnect with actionable authentication, certificate, unreachable-server, and captive-portal errors.

- Current state, ready carrier count, measured relay RTT, and transferred bytes.

- Explicit TCP-only coverage information and a redacted diagnostics export.

Use NETunnelProviderManager to save, reload, start, and stop the configuration. Reconcile with existing OS state when the app opens. Store the PSK in a shared Keychain access group available to the extension; store a reference rather than the secret in provider configuration. Choose accessibility that supports post-unlock background use and document behavior before the first unlock after reboot.

Use an App Group only for necessary nonsecret configuration and bounded diagnostics. Do not log PSKs, authentication transcripts, payloads, URLs, or destination history by default. Remove credentials and the app-owned VPN configuration through an explicit reset action.

Keep business logic out of SwiftUI. Use provider messaging or shared state for bounded status snapshots. Do not depend on the app process staying alive to forward traffic.

Exit: a user can configure a relay, reconnect after relaunch, diagnose failures, and remove the configuration without developer tools.

# Milestone 5 Secure the relay transport for beta use

Keep wire-compatible laboratory testing distinct from a distributable secure VPN. In the inspected source, ordinary streams are sent as raw or compressed data with encrypt=False; the authentication handshake is not authenticated encryption for every frame. Origin HTTPS still protects its payload, but that does not protect all tunneled traffic or framing.

For beta use, put the existing Satmux protocol inside authenticated TLS, using a TLS-capable endpoint or TLS terminator on the user-operated relay. Preserve PSK authentication inside that channel. Prefer TLS 1.3, validate the server identity, and reject invalid certificates. Do not invent new cryptography, copy the custom ground-fetch cipher into a new feature, or silently fall back to plaintext.

This requires a relay deployment change even if satmux.py remains unchanged. Terminate TLS on the ground host and restrict the plaintext backend to loopback. Ensure BBR applies to the actual outward-facing carrier sockets; configuring only the loopback backend does not accomplish that. Document setup, certificate renewal, and port configuration.

Keep plaintext compatibility transport restricted to an explicit development build/profile. Disable TLS early application data unless replay semantics are deliberately designed and tested. The extra TLS setup is amortized by warm carriers; measure cold startup separately.

Exit: certificate and authentication failures fail closed; captured carrier traffic does not reveal tunneled plaintext; the deployment recipe works with the pinned relay.

[Transport behavior to audit](https://github.com/Th0rgal/satmux/blob/main/satmux.py)

# Milestone 6 Validate correctness and performance

Build a repeatable harness using the pinned relay, deterministic HTTP and TLS origins, an echo service, and network impairment at the carrier path. Configure roughly 600 ms round-trip latency, not 600 ms in each direction. Exercise 0%, 0.5%, and 1% packet loss and a 4–5 Mbps aggregate cap shared across carriers. These are test conditions, not promises about every airline.

| Test group | Required evidence |
| - | - |
| Wire compatibility | Golden fixtures and native client against the unmodified relay |
| TCP correctness | Upload/download hashes, simultaneous streams, resets, early data, half-close limitations |
| TLS preservation | Real origin certificate validation; invalid origin certificates still rejected |
| Resource limits | Slow consumer, decompression abuse, connection flood, sustained transfer, measured peak memory |
| DNS and routing | No relay loop, resolver traffic through tunnel, IPv4/IPv6 policy, documented system exceptions |
| Lifecycle | App backgrounding, screen lock, Wi-Fi loss, relay restart, reconnect, user disconnect, repeated start/stop |
| UDP coverage | Browser fallback behavior and explicit unsupported-app results |
| Carrier isolation | Drop one carrier while others carry traffic; verify affected-stream cleanup |
| Security | Invalid PSK, wrong server identity, expired/untrusted certificate, no plaintext fallback |
| Inflight usability | Captive portal before connect, blocked relay port, high latency, intermittent service |

Use real-device testing for the extension, background behavior, network changes, energy, and memory termination. Report device model, OS, SDK, build, and test conditions. Simulator tests alone do not satisfy device acceptance.

Compare direct access, the reference desktop client, and the iOS client against the same origins and path. Separate cold-carrier startup from warm-carrier requests and cold-origin TLS from reused connections. Measure median and tail time to first byte, completion time, failure rate, goodput, CPU, memory, and energy across repeated runs. Include both interactive bursts and bulk transfers.

Choose the mobile carrier default from measured tradeoffs. Require byte correctness and stable resources before optimizing. Do not set a universal speedup target or attribute ground-fetch compression results to transparent HTTPS. If performance regresses, preserve the raw results and identify the condition rather than tuning away the comparison.

# Repository deliverables and completion criteria

Suggested paths below are relative to the implementation checkout; adapt them to existing repository conventions.

| Path | Contents |
| - | - |
| ios/Satmux.xcodeproj | App and Packet Tunnel targets, shared schemes, signing placeholders |
| ios/SatmuxApp/ | UI and configuration manager |
| ios/SatmuxTunnel/ | Provider lifecycle, routing, packet adaptation |
| ios/Packages/SatmuxCore/ | Protocol, transports, carrier pool, stream lifecycle, tests |
| ios/Packages/TCPAdapter/ | Pinned stack integration and dependency notices |
| tests/interop/ | Python fixtures and relay interoperability harness |
| tests/network/ | Impairment setup and benchmark scripts |
| docs/ios/architecture.md | Decisions, platform gate, limitations, traffic policies |
| docs/ios/protocol.md | Pinned protocol specification and fixture provenance |
| docs/ios/setup.md | Build, signing, device installation, relay configuration |
| docs/ios/validation.md | Exact commands, device results, benchmarks, pending checks |

Finish work in reviewable increments: baseline and fixtures; protocol core; carriers; adapter proof; device routing and DNS; app; secure transport; validation.

Definition of done for the prototype: reproducible native build, pinned-relay interoperation, one-device background operation, bounded stream handling, and explicit DNS/IPv6/UDP coverage.

Definition of done for beta readiness: all prototype criteria plus TLS-protected carriers, credential handling, tested network recovery, resource measurements, and documented setup. No placeholder TCP adapter, simulated connection badge, or untested route settings count as complete.

App Store submission is a separate milestone. Recheck current VPN distribution requirements, privacy disclosures, entitlement provisioning, dependency licenses, and review notes before submitting; technical feasibility does not establish approval. [Apple review guidelines](https://developer.apple.com/app-store/review/guidelines/#vpn-apps)

# Instructions for the implementing agent

Implement the milestones in dependency order, starting with the protocol and iOS feasibility gates. Make routine implementation choices autonomously and record them. Keep the relay wire-compatible during the prototype and isolate any deployment or protocol change.

If signing, a Mac, or a physical device is unavailable, complete the portable core, fixtures, harness, and buildable project work that the environment supports. Identify exactly which validation remains blocked. Never claim a signed build, on-device run, App Store compatibility, or measured speedup without evidence.

The final handoff must include the repository branch or patch, pinned upstream SHA, dependency versions, build and test commands, pass/fail/pending results, known incompatibilities, and the smallest next action needed to resolve each blocker. Do not deploy a public relay or publish the app as part of implementation unless separately requested.
