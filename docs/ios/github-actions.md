# Build Satmux for iPhone without a recent Mac

## What works with a free Apple Account

The shared Satmux scheme builds two targets: `Satmux.app` and the embedded
`SatmuxTunnel.appex`. The app targets iOS 17 and later. Both targets require
Apple's Network Extension Packet Tunnel entitlement and the same shared
Keychain access group. The compiler does not need a developer account, but
an ordinary iPhone requires valid provisioning profiles authorizing these
entitlements before it can run the VPN.

[Apple's iOS capability table](https://developer.apple.com/help/account/reference/supported-capabilities-ios/)
does not provide Network Extensions to free Personal Teams. AltStore,
SideStore, Sideloadly or stripping the entitlement cannot solve this for
the existing VPN implementation. An unsigned IPA is **not installable**.
A paid Apple Developer Program team able to provision Packet Tunnel for
both targets is necessary for the supported device-development route.
A trusted existing paid team could also provision your registered device.
Do not buy an unknown third party's signing credentials or share your Apple
Account password with CI.

## 1. Compile first — no Apple credentials

Commit and push the workflow, build script, project changes and Swift fix.
The workflow runs automatically for pushes that change the iOS project,
build scripts or workflow. For an on-demand build:

1. Go to the repository's **Actions** tab and choose **Satmux iOS**.
2. Select **Run workflow**, choose the branch, and leave **signed** unchecked.
3. When the run completes, open it and download **Satmux-unsigned** and/or
   **Satmux-build-logs** under Artifacts. Extract the outer ZIP to find the IPA.

GitHub hosts the macOS 15 machine and Xcode 16.4; your old Mac and Linux PC
do not need Xcode. This compiles both targets for physical iOS (not simulator).
If it fails, inspect the first compiler/linker error in the build log and
fix it before paying for signing. The IPA is a device binary package but
contains no valid iOS signatures or profiles. Use it as a build artifact,
not as an installable VPN.

Standard hosted runners are free for public GitHub repositories; private
repositories consume the included allowance and may incur costs above it.
Artifacts are retained for seven days. See [GitHub billing](https://docs.github.com/en/actions/concepts/billing-and-usage).
The runner's [image manifest](https://github.com/actions/runner-images/blob/main/images/macos/macos-15-Readme.md)
lists the installed Xcode versions. Change the selected Xcode path when
the image stops providing 16.4.

## 2. Optional: set up real device signing

Do this only if you have access to an active paid Developer Program team
with the capability. No new Mac is needed for the signing setup.

1. Open [Apple Developer Account](https://developer.apple.com/account/).
   Find your ten-character Team ID and register two explicit App IDs,
   e.g. `win.gabry.satmux` and `win.gabry.satmux.tunnel`. Use a unique
   base ID under your control. Enable **Network Extensions** for both;
   ensure that both profiles allow `packet-tunnel-provider`.
   The shared Keychain group is `<AppIdentifierPrefix>.<base ID>.shared`.
2. Connect your iPhone via USB and get its UDID from Finder (click through
   the device information fields) or, on Linux, `idevice_id -l` after
   accepting the trust prompt. Register that UDID in **Devices** in the
   Apple portal. Don't publish the UDID.
3. Create an **Apple Development** certificate. On the Catalina Mac,
   use Keychain Access > Certificate Assistant > Request a Certificate
   from a Certificate Authority, save the CSR to disk, then upload it
   to Apple. Import the downloaded certificate into Keychain Access,
   select its identity including its private key and export a password-
   protected .p12. You can also generate a CSR and package a certificate
   on Linux (see below).
4. Create two **iOS App Development** provisioning profiles (one per App
   ID), selecting the same certificate and your registered iPhone in
   each. Download each .mobileprovision file.

Official help: [CSR](https://developer.apple.com/help/account/certificates/create-a-certificate-signing-request),
[register devices](https://developer.apple.com/help/account/devices/register-a-single-device),
[development profiles](https://developer.apple.com/help/account/provisioning-profiles/create-a-development-provisioning-profile).

Linux alternative for the certificate, in a directory **outside** the repo
that only you can read:

```bash
umask 077
mkdir -p ~/satmux-signing
cd ~/satmux-signing
openssl genrsa -out development.key 2048
openssl req -new -key development.key -out development.csr
# Upload development.csr to Apple when creating an Apple Development certificate.
# Save the issued certificate as development.cer.
openssl x509 -inform DER -in development.cer -out development.pem
openssl pkcs12 -export -inkey development.key -in development.pem -out development.p12
```

Use a strong new password for the export; keep the private key and .p12
private. If the certificate chain is incomplete, obtain the appropriate
WWDR intermediate from [Apple's CA page](https://www.apple.com/certificateauthority/)
and include it using `-certfile intermediate.pem` when exporting.

### Configure GitHub Actions

Use a **private** repository for signed runs: the embedded development
profiles contain registered device IDs. Do not upload signed IPAs or
profiles publicly. Keep signing credentials in Actions secrets.

Under **Settings > Secrets and variables > Actions > Variables**, create:

| Variable | Value |
|---|---|
| SATMUX_TEAM_ID | 10-character Apple Developer Team ID |
| SATMUX_BUNDLE_ID | Base App ID registered above |

Under **Secrets**, create:

| Secret | Value |
|---|---|
| IOS_CERTIFICATE_BASE64 | Base64 of the .p12 |
| IOS_CERTIFICATE_PASSWORD | Password used to export the .p12 |
| IOS_APP_PROFILE_BASE64 | Base64 of the main app's .mobileprovision |
| IOS_TUNNEL_PROFILE_BASE64 | Base64 of the extension's .mobileprovision |

If you already use authenticated GitHub CLI, these commands set the three
binary secrets from your private signing directory; replace file names
as appropriate:

```bash
REPO=gabrieleancora/satmux-ios
base64 < development.p12 | tr -d '\n' | gh secret set IOS_CERTIFICATE_BASE64 -R "$REPO"
base64 < app.mobileprovision | tr -d '\n' | gh secret set IOS_APP_PROFILE_BASE64 -R "$REPO"
base64 < tunnel.mobileprovision | tr -d '\n' | gh secret set IOS_TUNNEL_PROFILE_BASE64 -R "$REPO"
gh secret set IOS_CERTIFICATE_PASSWORD -R "$REPO"
```

The last command prompts for the password without putting it in your shell
history. Alternatively paste the base64 data into the GitHub secrets UI.
Never commit private keys, cert exports, provisioning profiles or the relay
PSK. Rotate and revoke compromised credentials. Run signed builds only
from branches whose source and workflow you trust. GitHub's [signing guide](https://docs.github.com/en/actions/how-tos/deploy/deploy-to-third-party-platforms/sign-xcode-applications)
describes the temporary keychain approach.

Open **Actions > Satmux iOS > Run workflow** and enable **signed**. The build
imports your certificate into a temporary keychain, checks both profiles
and signs each target with its own profile, archives the app and exports an
IPA using Xcode's development/debugging method. It verifies both signatures
and entitlements after exporting. On success download **Satmux-development**.

## 3. Install without Xcode

The exported IPA runs only on registered devices included in both profiles.
On your current Linux PC you can try a recent
[libimobiledevice/ideviceinstaller](https://github.com/libimobiledevice/ideviceinstaller)
installation over USB (no re-signing):

```bash
idevice_id -l
idevicepair pair
ideviceinstaller install Satmux-development.ipa
```

Older installer versions use `ideviceinstaller -i Satmux-development.ipa`.
Unlock the iPhone, accept the USB trust prompt and enable **Settings >
Privacy & Security > Developer Mode** if prompted. Reboot and confirm when
iOS requires it. This installation path depends on the device's OS version
and the host's USB support; an Apple Configurator version compatible
with your device is the supported Apple alternative. Catalina-era
Configurator may not support a current iPhone. Do not use a sideloading
tool that re-signs the app with a free team or strips its entitlements.

## 4. Test the actual tunnel

Follow [the existing relay and first-device checklist](setup.md):
start the TLS relay with a trusted certificate and independent PSK, use
one carrier initially, allow the VPN configuration prompt, verify a
controlled HTTPS request in Safari reaches the relay, then repeat when
the app is backgrounded. Check device logs and the diagnostics in the app.
The code is a development prototype, not proven on real iOS hardware.
A green CI run does not establish that the TCP-only tunnel, encrypted DNS,
system routing, NAT64, captive portal operation or recovery work correctly.

This workflow deliberately does not attempt App Store or TestFlight delivery.
The [architecture notes](architecture.md) describe the unresolved fit with
Apple Packet Tunnel guidance, UDP/QUIC limitations and other device gates.
