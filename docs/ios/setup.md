# Relay and iOS development setup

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

1. Open `ios/Satmux.xcodeproj` in Xcode 16 or newer with the iOS SDK installed.
2. Set `SATMUX_BUNDLE_ID` to a unique app bundle ID and select your development
   team for both `Satmux` and `SatmuxTunnel`. The extension identifier is the
   app identifier plus `.tunnel`. Both targets need matching profiles with
   Packet Tunnel capability and the shared Keychain access group.
3. Select the `Satmux` scheme and a physical iPhone or iPad on iOS/iPadOS 17 or
   later. Build and run, then approve the VPN configuration prompt.
4. Enter the relay endpoint, port, certificate hostname if different, and
   the same hex key as the server. An explicit Bootstrap IP in Advanced gives
   a deterministic test. Connect on Wi-Fi after logging into any captive
   portal. Start device validation with one carrier.

List schemes and build from the Mac command line.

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

The physical-device test begins with one carrier and one controlled HTTPS
origin. Confirm Safari receives the response through the relay. Then repeat
with the app backgrounded, collect relay and origin captures, and run the
remaining gates in the [validation record](validation.md).
