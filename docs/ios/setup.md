# Satmux handoff and macOS build guide

The Linux client and relay are ready to run. The iPhone and iPad client is a
TCP-only development prototype. Its first iOS SDK build, signing, and device
tests are the next milestone.

## What was completed

- Created a local Git repository and committed the implementation to `main`.
  The verified Linux implementation ends at `4e5c5f8`.
- Added the Linux SOCKS5 and HTTP CONNECT client, the TLS 1.3 relay launcher,
  and loopback development mode. Origin HTTPS stays between the requesting
  application and the origin.
- Implemented SatmuxCore in Swift, including wire framing, PSK authentication,
  compression, bounded stream handling, and carrier recovery. The reference
  relay is pinned to `2922ebb835d0eb939ddbdfa3b5e7e0f247a0dc0c`.
- Added the SwiftUI app, Packet Tunnel extension, shared Keychain credential
  handling, and IPv4/IPv6 TCP packet adapter based on lwIP 2.2.1.
- Verified the Linux desktop client and TLS relay, Swift interoperability
  against the unmodified Python relay, and checksummed IPv4/IPv6 packet flows.
  All 378 Linux HTTPS benchmark requests returned matching hashes. The iOS
  sources passed Linux syntax checks. [Commands and test evidence](validation.md)

## Get the project onto the Mac

Clone your Satmux repository on the Mac if you have access to its remote, or
copy the local Git checkout from the Linux PC. From the root of the checkout
on the Mac, confirm the expected revision is present.

```sh
git log -1 --oneline
git merge-base --is-ancestor 4e5c5f8 HEAD
```

The second command exits successfully if the checkout includes the verified
Linux implementation. The Mac builds the app and extension. The Linux PC
can continue to run the relay, including for the first phone test.

## Run a TLS relay

Use Python 3.11 or newer and an OpenSSL build with TLS 1.3. Obtain a certificate
for the relay DNS name and ensure the client trusts its full chain. Generate
a separate key for Satmux inside a user-owned directory.

```sh
(umask 077; openssl rand -hex 32 > relay.psk)
python3 server/relay.py --host 0.0.0.0 --port 8444 \
  --psk-file relay.psk --cert fullchain.pem --key privkey.pem
```

The TLS listener accepts carriers on TCP 8444 by default and passes them to
the unchanged relay on `127.0.0.1:18444`. Configure any firewall for the
selected TLS port. Use a separate relay machine or appropriate network
isolation if PSK holders should have no access to private destination
addresses on the relay's network. Use a service account when hosting the
process persistently. Renew the certificate through its issuer tooling and
restart the relay after renewal. Existing carriers reconnect with fresh
connections. The relay attempts to set BBR on its outward listener before
accept, logs the chosen algorithm, and otherwise uses the kernel default.
Check the accepted carrier sockets with `ss -tin sport = :8444` on the relay.
The TLS server uses TLS 1.3 and disables session tickets. The mobile client
uses system trust, explicit identity validation and no early stream data.

To connect from the Linux desktop using a bootstrap IP, pass its certificate
hostname separately.

```sh
python3 client/client.py --host 192.0.2.20 --tls-name relay.example.org \
  --port 8444 --psk-file relay.psk
curl --proxy http://127.0.0.1:8080 https://example.org/
```

Add `--ca-file` for a private CA trusted by the desktop. On iOS, the certificate
must chain to a system-trusted root or to a lab root explicitly trusted by the
device. Keep certificate verification enabled for device tests. The sample IP
and host above are documentation addresses. Use the actual relay values.

For an isolated LAN without a public certificate, generate a temporary root
and server certificate with OpenSSL. Install only `lab-root.pem` on the test
phone and enable full trust for that root in Certificate Trust Settings.
Keep both private keys on the PC. Use the PC's LAN address as the endpoint
and `relay.satmux.test` as the certificate name.

```sh
umask 077
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -noenc \
  -days 7 -subj /CN=Satmux-Lab-Root \
  -addext 'basicConstraints=critical,CA:TRUE' \
  -addext 'keyUsage=critical,keyCertSign,cRLSign' \
  -keyout lab-root.key -out lab-root.pem
openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -noenc \
  -subj /CN=relay.satmux.test -addext 'subjectAltName=DNS:relay.satmux.test' \
  -addext 'extendedKeyUsage=serverAuth' -keyout relay.key -out relay.csr
openssl x509 -req -in relay.csr -CA lab-root.pem -CAkey lab-root.key \
  -CAcreateserial -days 7 -copy_extensions copy -out relay.pem
python3 server/relay.py --host 0.0.0.0 --psk-file relay.psk \
  --cert relay.pem --key relay.key
```

Remove the lab root from the device after testing.

For a plaintext Linux test on one PC, follow the root README. For an iPhone
one-flow plaintext lab, run the pinned reference relay on a private
development network and enable the explicit Debug option in the app. The
normal relay launcher restricts plaintext to loopback. TLS is the normal
choice for testing the phone against the relay over Wi-Fi.

## Compile and sign on a Mac

1. Install full Xcode 16 or newer and the iOS platform support for your test
   device. Open Xcode once to finish its setup. In Terminal, run
   `xcodebuild -version` and `xcodebuild -showsdks` to confirm that the selected
   developer tools include the iOS SDK.
2. From the repository root, run the unsigned SDK build below. This is the
   first check that compiles both targets against Apple's SDK. Resolve any
   compiler or linker errors before setting up signing.
3. Open `ios/Satmux.xcodeproj`. In the project-level **Build Settings**, set
   `SATMUX_BUNDLE_ID` to a unique reverse-DNS name you control. Set it for
   Debug and Release. The extension bundle ID uses the same base with
   `.tunnel` appended.
4. In **Xcode > Settings > Apple Accounts**, add your developer account. In
   **Signing & Capabilities**, enable automatic signing and choose the same
   team on both `Satmux` and `SatmuxTunnel`. Use a team that can provision
   the Packet Tunnel Network Extension entitlement. The development profiles
   must permit the checked-in entitlements for each target and the shared
   Keychain access group. [Apple device signing guide](https://developer.apple.com/documentation/xcode/running-your-app-on-simulated-or-physical-devices#Set-up-code-signing-for-physical-devices)
5. Connect and unlock a physical iPhone or iPad on iOS/iPadOS 17 or later.
   Trust the Mac if prompted. If Xcode requests Developer Mode, enable it in
   **Settings > Privacy & Security > Developer Mode**, restart the device,
   and confirm after it restarts. Select the `Satmux` scheme and the physical
   device, then choose **Product > Run**. [Apple Developer Mode guide](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device)

Run the unsigned build first. The second build command is an optional
command-line signing check. Replace `TEAM_ID` and `org.example.satmux` with
your values. Use **Product > Run** to install and launch on the device.

```sh
xcodebuild -list -project ios/Satmux.xcodeproj
xcodebuild -project ios/Satmux.xcodeproj -scheme Satmux \
  -configuration Debug -destination 'generic/platform=iOS' \
  CODE_SIGNING_ALLOWED=NO build
xcodebuild -project ios/Satmux.xcodeproj -scheme Satmux \
  -configuration Debug -destination 'generic/platform=iOS' \
  DEVELOPMENT_TEAM=TEAM_ID SATMUX_BUNDLE_ID=org.example.satmux \
  -allowProvisioningUpdates build
```

The PSK uses Keychain accessibility after the first unlock, on this device
only. Both targets use the group `$(AppIdentifierPrefix)$(SATMUX_BUNDLE_ID).shared`.
The VPN configuration stores the persistent reference to the Keychain item.
After reboot, unlock the device before expecting to reconnect. Use Reset in
the app to remove its VPN profile and stored credential.

## Run the first device test

1. Start the TLS relay on the Linux PC using the instructions above. Put the
   device on Wi-Fi that can reach the PC's LAN address on TCP 8444. Complete
   any captive portal sign-in before connecting.
2. In Satmux, enter the relay endpoint, port `8444`, and the same hex PSK as
   the relay. For the LAN certificate recipe above, use the PC's LAN IP as the
   endpoint and `relay.satmux.test` as the **Certificate name** under
   **Advanced**. If using a DNS name as the endpoint, you can enter a known
   numeric **Bootstrap IP** under **Advanced**. Start with one carrier and
   leave the debug plaintext option off.
3. Tap **Connect**, approve the VPN configuration prompt, and confirm Satmux
   reports one ready carrier. Load a controlled HTTPS endpoint in Safari and
   verify the matching connection at the relay and request at the origin.
   A VPN status icon alone does not prove forwarding.
4. Repeat with Satmux in the background and from a separate TCP test app.
   Record the device model, OS and Xcode versions, relay revision, connection
   settings, and observed results in the [validation record](validation.md).

## What remains

| Order | Work to finish |
| --- | --- |
| 1 | Complete the unsigned SDK build, sign both targets, and install a development build on a physical device. |
| 2 | Prove one tunneled HTTPS flow and repeat it with the app backgrounded. Verify that the device rejects bad PSKs and untrusted relay certificates. |
| 3 | Verify encrypted DNS through the relay, absence of a relay routing loop, IPv4 and IPv6 routing including NAT64, and behavior for UDP, QUIC, Wi-Fi changes, and reconnect timeout. |
| 4 | Validate slow readers and concurrent flows, measure peak memory and energy, and rerun the benchmark on the device before selecting mobile defaults. |
| 5 | Resolve the fit of the split-TCP design with Apple's Packet Tunnel guidance and verify distribution requirements before preparing a beta. |

See the [validation record](validation.md) for the full device test matrix
and the [architecture notes](architecture.md) for the Apple platform gate.
