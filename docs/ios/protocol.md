# Satmux v3 stream wire protocol

The reference is `2922ebb835d0eb939ddbdfa3b5e7e0f247a0dc0c` under MIT.
Verify the vendored checksum in [PIN.md](../../upstream/satmux/PIN.md).
TLS wrapping preserves the wire protocol over TCP.

## Authenticate each carrier

1. Read exactly 32 random bytes from the server as `nonce`.
2. Send 16 bytes of client `session_id` followed by
   `HMAC-SHA256(psk, "ORB-MUX-V3" || nonce || session_id)`.
3. Read and verify 32 bytes of
   `HMAC-SHA256(psk, "ORB-MUX-V3-OK" || nonce || session_id)` before
   admitting the carrier into the pool.

Labels are literal ASCII bytes without a terminator. Upstream parses the
configured secret with `bytes.fromhex`. The desktop and relay launchers require a 32-byte key. The iOS profile
also accepts other bounded key sizes for compatibility with the reference. A rejected hello causes the server to
close the connection without a status code. EOF after the hello is therefore
reported as a probable credential failure. The upstream reference shares one
client session ID across its carriers. Server nonces remain per carrier.
`ORB-V3-C2S` and `ORB-V3-S2C` derive upstream fetch keys. The native stream
client does not use the ground-fetch protocol.

## Frame encoding

All numeric fields use network byte order. Each frame begins with seven bytes
containing a one-byte type, a four-byte unsigned stream ID, and a two-byte
unsigned encoded body length. Stream identity is local to the carrier.
The frame boundary is independent of a read or TCP packet boundary.

| Type | Body and meaning |
| --- | --- |
| 1 OPEN | UTF-8 destination IP or name, one NUL, and unsigned 16-bit TCP port. DATA may follow immediately. |
| 4 DATA_RAW | Raw origin or client bytes. Upstream ordinarily chunks them at 16 KiB. |
| 5 DATA_ZLIB | One independent zlib stream. Native decoding limits output to one 16 KiB chunk. |
| 6 FIN | Empty payload. Client FIN asks the relay to finish writing to the origin. |
| 7 RST | Empty payload. The relay uses this when an origin connection fails. |
| 8 PING, 9 PONG | Stream ID zero, body is an eight-byte big-endian IEEE 754 timestamp. PONG echoes the bytes. |
| 10 FETCH, 11 DATA_ENC | Upstream ground-fetch types, outside the native stream feature. |

The reference normally compresses non-443 chunks when at least 128 bytes and
when compression plus eight bytes is smaller than the raw chunk. The upstream
relay queues DATA and remembers FIN while establishing the destination socket.
On destination EOF it emits FIN and retires the stream, closing the origin
socket. Later writes for that ID are ignored. This limits half-close behavior
even though client-to-origin EOF is forwarded.

Stream data uses types 4 and 5 without per-frame authentication at this wire
layer. The TLS listener protects those bytes in transit and retains the PSK
handshake inside the TLS channel. Origin TLS continues between the application
and the origin.

[Golden fixtures](../../tests/interop/golden.json) are generated from Python
HMAC, the pinned framing constants and key derivation, and the pinned
`CarrierConn.pack_data`. Regenerate with
`python3 tests/interop/run.py --write-fixtures` and compare before committing.
