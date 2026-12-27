#!/usr/bin/env bash
# Intended for a fresh GitHub-hosted macOS runner. Never run with set -x.
set -euo pipefail

for name in SATMUX_TEAM_ID SATMUX_BUNDLE_ID IOS_CERTIFICATE_BASE64 IOS_CERTIFICATE_PASSWORD IOS_APP_PROFILE_BASE64 IOS_TUNNEL_PROFILE_BASE64; do
  if [[ -z "${!name:-}" ]]; then
    echo "::error::Missing required signing setting: $name" >&2
    exit 1
  fi
done

umask 077
work="$(mktemp -d "$RUNNER_TEMP/satmux-sign.XXXXXX")"
keychain="$work/signing.keychain-db"
keychain_password="$(openssl rand -hex 32)"
profiles="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
legacy_profiles="$HOME/Library/MobileDevice/Provisioning Profiles"
mkdir -p "$profiles" "$legacy_profiles" build/logs build/output
installed=()
cleanup() {
  security delete-keychain "$keychain" >/dev/null 2>&1 || true
  for profile in "${installed[@]}"; do rm -f "$profile"; done
  rm -rf "$work"
}
trap cleanup EXIT

printf %s "$IOS_CERTIFICATE_BASE64" | base64 -D > "$work/cert.p12"
printf %s "$IOS_APP_PROFILE_BASE64" | base64 -D > "$work/app.mobileprovision"
printf %s "$IOS_TUNNEL_PROFILE_BASE64" | base64 -D > "$work/tunnel.mobileprovision"
unset IOS_CERTIFICATE_BASE64 IOS_APP_PROFILE_BASE64 IOS_TUNNEL_PROFILE_BASE64

security create-keychain -p "$keychain_password" "$keychain"
security set-keychain-settings -lut 21600 "$keychain"
security unlock-keychain -p "$keychain_password" "$keychain"
security import "$work/cert.p12" -P "$IOS_CERTIFICATE_PASSWORD" -A -t cert -f pkcs12 -k "$keychain"
unset IOS_CERTIFICATE_PASSWORD
security set-key-partition-list -S apple-tool:,apple: -s -k "$keychain_password" "$keychain"
security list-keychains -d user -s "$keychain"
security find-identity -v -p codesigning "$keychain"

for target in app tunnel; do
  security cms -D -i "$work/$target.mobileprovision" > "$work/$target.plist"
done

# Reject mismatched profiles before invoking Xcode. Use profile UUIDs, not names,
# to avoid ambiguity. Both must authorize the same Keychain group and device(s).
python3 - "$work" "$SATMUX_TEAM_ID" "$SATMUX_BUNDLE_ID" <<'PY'
import datetime
import fnmatch
import pathlib
import plistlib
import re
import sys
import uuid

work, team, bundle = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3]
if not re.fullmatch(r"[A-Z0-9]{10}", team):
    sys.exit("SATMUX_TEAM_ID must be the 10-character Apple Team ID")
if not re.fullmatch(r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+", bundle):
    sys.exit("SATMUX_BUNDLE_ID must be an explicit reverse-DNS bundle ID")

prefixes, devices, uuids = [], [], []
for target, identifier in (("app", bundle), ("tunnel", bundle + ".tunnel")):
    with (work / f"{target}.plist").open("rb") as f:
        p = plistlib.load(f)
    e = p["Entitlements"]
    prefix = e["application-identifier"].split(".", 1)[0]
    group = prefix + "." + bundle + ".shared"
    if team not in p["TeamIdentifier"] or e.get("com.apple.developer.team-identifier") != team:
        sys.exit(f"{target}: profile belongs to a different Apple team")
    if e["application-identifier"] != prefix + "." + identifier:
        sys.exit(f"{target}: profile does not match the explicit bundle identifier")
    if "packet-tunnel-provider" not in e.get("com.apple.developer.networking.networkextension", []):
        sys.exit(f"{target}: missing Packet Tunnel entitlement")
    if not any(fnmatch.fnmatchcase(group, pattern) for pattern in e.get("keychain-access-groups", [])):
        sys.exit(f"{target}: profile does not authorize the shared Keychain access group")
    if not e.get("get-task-allow") or not p.get("ProvisionedDevices"):
        sys.exit(f"{target}: an iOS App Development profile with registered devices is required")
    if p["ExpirationDate"].replace(tzinfo=datetime.timezone.utc) <= datetime.datetime.now(datetime.timezone.utc):
        sys.exit(f"{target}: provisioning profile has expired")
    prefixes.append(prefix)
    devices.append(set(p["ProvisionedDevices"]))
    profile_uuid = p["UUID"]
    uuid.UUID(profile_uuid)
    uuids.append(profile_uuid)
    (work / f"{target}.uuid").write_text(profile_uuid)
if prefixes[0] != prefixes[1] or not devices[0] & devices[1]:
    sys.exit("The app and extension profiles must share the App ID prefix and at least one device")
print("Both development profiles authorize Packet Tunnel and the shared Keychain group.")

options = {
    "method": "debugging",
    "destination": "export",
    "signingStyle": "manual",
    "teamID": team,
    "signingCertificate": "Apple Development",
    "provisioningProfiles": {bundle: uuids[0], bundle + ".tunnel": uuids[1]},
    "stripSwiftSymbols": True,
    "thinning": "<none>",
}
with (work / "ExportOptions.plist").open("wb") as f:
    plistlib.dump(options, f)
PY

for target in app tunnel; do
  uuid="$(cat "$work/$target.uuid")"
  for dir in "$profiles" "$legacy_profiles"; do
    dest="$dir/$uuid.mobileprovision"
    cp "$work/$target.mobileprovision" "$dest"
    installed+=("$dest")
  done
done
app_profile="$(cat "$work/app.uuid")"
tunnel_profile="$(cat "$work/tunnel.uuid")"

xcodebuild -project ios/Satmux.xcodeproj -scheme Satmux \
  -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath "$RUNNER_TEMP/satmux-derived" \
  -archivePath "$work/Satmux.xcarchive" \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="Apple Development" \
  DEVELOPMENT_TEAM="$SATMUX_TEAM_ID" SATMUX_BUNDLE_ID="$SATMUX_BUNDLE_ID" \
  SATMUX_APP_PROFILE="$app_profile" SATMUX_TUNNEL_PROFILE="$tunnel_profile" \
  ONLY_ACTIVE_ARCH=NO archive 2>&1 | tee build/logs/archive.log

xcodebuild -exportArchive -archivePath "$work/Satmux.xcarchive" \
  -exportPath "$work/export" -exportOptionsPlist "$work/ExportOptions.plist" \
  2>&1 | tee build/logs/export.log

# Check the actual exported IPA, not just the intermediate archive.
shopt -s nullglob
ipas=("$work/export/"*.ipa)
[[ ${#ipas[@]} -eq 1 ]] || { echo "Expected exactly one exported IPA"; exit 1; }
unzip -q "${ipas[0]}" -d "$work/check"
app="$work/check/Payload/Satmux.app"
tunnel="$app/PlugIns/SatmuxTunnel.appex"
for item in "$app" "$tunnel"; do
  test -f "$item/embedded.mobileprovision"
  codesign --verify --strict --verbose=2 "$item"
done
codesign --verify --deep --strict --verbose=2 "$app"
codesign -d --entitlements :- "$app" > "$work/app-signed.plist"
codesign -d --entitlements :- "$tunnel" > "$work/tunnel-signed.plist"
python3 - "$work" "$SATMUX_BUNDLE_ID" <<'PY'
import pathlib, plistlib, sys
work, bundle = pathlib.Path(sys.argv[1]), sys.argv[2]
groups = []
for target, identifier in (("app", bundle), ("tunnel", bundle + ".tunnel")):
    with (work / f"{target}-signed.plist").open("rb") as f:
        e = plistlib.load(f)
    prefix, signed_id = e["application-identifier"].split(".", 1)
    group = prefix + "." + bundle + ".shared"
    if signed_id != identifier or group not in e.get("keychain-access-groups", []):
        sys.exit(f"{target}: exported signature has incorrect bundle ID or shared Keychain group")
    if "packet-tunnel-provider" not in e.get("com.apple.developer.networking.networkextension", []):
        sys.exit(f"{target}: exported signature lost the Packet Tunnel entitlement")
    groups.append(group)
if groups[0] != groups[1]:
    sys.exit("Exported app and extension have different shared Keychain groups")
print("Exported app and extension signatures and entitlements verified.")
PY
cp "${ipas[0]}" build/output/Satmux-development.ipa
