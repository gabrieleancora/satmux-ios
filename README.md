# Satmux

Satmux multiplexes TCP streams over warm connections to a ground relay. This
workspace contains a Linux desktop client and relay, a portable Swift protocol
core, and an iPhone and iPad development project. The desktop client exposes
local SOCKS5 and HTTP proxies. The iOS project uses an embedded packet adapter
inside a Network Extension.

Build iOS with [GitHub Actions (no local Mac required)](docs/ios/github-actions.md),
or use the [implementation handoff and macOS checklist](docs/ios/setup.md).

## Run both apps locally

Use Python 3.11 or later. In the workspace, create a test PSK and start the relay.

```sh
(umask 077; openssl rand -hex 32 > relay.psk)
python3 server/relay.py --psk-file relay.psk --plaintext-lab
```

In another terminal, start the client.

```sh
python3 client/client.py --host 127.0.0.1 --psk-file relay.psk --plaintext-lab
curl --proxy socks5h://127.0.0.1:1080 https://example.org/
```

The desktop HTTP/CONNECT proxy is on `127.0.0.1:8080`. Use
`--plaintext-lab` for loopback development. Both launchers default to TLS 1.3
for remote use. [TLS relay and device setup](docs/ios/setup.md)

## Verify

```sh
python3 tests/interop/run.py
swift test --package-path ios/Packages/SatmuxCore
python3 tests/interop/run.py --swift
```

Socket tests bind loopback and use temporary keys and origins.
See the [validation record](docs/ios/validation.md) for the Linux container
command, tested behavior, and outstanding device gates. See the
[architecture decision](docs/ios/architecture.md) and
[wire protocol](docs/ios/protocol.md) for implementation details.
