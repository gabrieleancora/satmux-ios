#!/usr/bin/env python3
"""Exercise the pinned relay and desktop client using local deterministic origins."""

import argparse
import asyncio
from contextlib import asynccontextmanager, suppress
import hashlib
import hmac
import json
import os
from pathlib import Path
import random
import socket
import ssl
import struct
import subprocess
import sys
import tempfile
import zlib

ROOT = Path(__file__).resolve().parents[2]
REFERENCE = ROOT / "upstream" / "satmux" / "satmux.py"
sys.path.insert(0, str(ROOT))
from satmux_runtime import close
from satmux import CarrierConn, HDR_FMT, HDR_LEN, derive_keys

LOOPBACK = "127.0.0.1"
PSK = bytes(range(32))


def mac(key, label, nonce, session):
    return hmac.digest(key, label + nonce + session, "sha256")


def frame(kind, stream=0, body=b""):
    return struct.pack(HDR_FMT, kind, stream, len(body)) + body


def golden():
    nonce, session = bytes(range(32, 64)), bytes(range(64, 80))
    plain = b"Satmux fixture\n" * 128
    carrier = CarrierConn(0, None, None, False, b"", b"")
    c2s, s2c = derive_keys(PSK, nonce, session)
    return {
        "upstream": "2922ebb835d0eb939ddbdfa3b5e7e0f247a0dc0c",
        "psk": PSK.hex(),
        "server_nonce": nonce.hex(),
        "session_id": session.hex(),
        "hello": (session + mac(PSK, b"ORB-MUX-V3", nonce, session)).hex(),
        "server_mac": mac(PSK, b"ORB-MUX-V3-OK", nonce, session).hex(),
        "c2s": c2s.hex(),
        "s2c": s2c.hex(),
        "open": frame(1, 0x01020304, b"example.org\0" + struct.pack("!H", 443)).hex(),
        "raw": carrier.pack_data(1, b"plain").hex(),
        "empty_raw": carrier.pack_data(1, b"").hex(),
        "compressed": carrier.pack_data(1, plain).hex(),
        "compressed_plain": plain.hex(),
        "ping": frame(8, 0, struct.pack("!d", 1700000000.125)).hex(),
        "pong": frame(9, 0, struct.pack("!d", 1700000000.125)).hex(),
        "fin": frame(6, 1).hex(),
        "reset": frame(7, 1).hex(),
    }


def ports(count):
    sockets = [socket.socket() for _ in range(count)]
    try:
        for sock in sockets:
            sock.bind((LOOPBACK, 0))
        return [sock.getsockname()[1] for sock in sockets]
    finally:
        for sock in sockets:
            sock.close()


@asynccontextmanager
async def process(*command):
    env = dict(os.environ, SATMUX_PSK=PSK.hex())
    child = await asyncio.create_subprocess_exec(
        *command, cwd=ROOT, env=env, stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.STDOUT,
    )
    output = []

    async def collect():
        async for line in child.stdout:
            output.append(line.decode(errors="replace"))
            if len(output) > 30:
                del output[0]

    reader_task = asyncio.create_task(collect())
    try:
        yield child, output
    except BaseException:
        print(f"{' '.join(map(str, command))}\n{''.join(output)}", file=sys.stderr)
        raise
    finally:
        if child.returncode is None:
            with suppress(ProcessLookupError):
                child.terminate()
            try:
                await asyncio.wait_for(child.wait(), 5)
            except TimeoutError:
                child.kill()
                await child.wait()
        await reader_task


async def wait_ready(service, prefix, timeout=5):
    child, output = service
    for _ in range(round(timeout / 0.02)):
        if child.returncode is not None:
            raise RuntimeError(f"service exited with {child.returncode}")
        if any(prefix in line for line in output):
            return
        await asyncio.sleep(0.02)
    raise TimeoutError(f"service did not report {prefix}")


async def echo(reader, writer):
    try:
        while data := await reader.read(16384):
            writer.write(data)
            await writer.drain()
    except OSError:
        pass
    finally:
        await close(writer)


HTTP_BODY = b"origin TLS preserved" * 2000


async def https_origin(reader, writer):
    try:
        request = await reader.readuntil(b"\r\n\r\n")
        assert request.startswith(b"GET / HTTP/1.1\r\n")
        writer.write(
            f"HTTP/1.1 200 OK\r\nContent-Length: {len(HTTP_BODY)}\r\n"
            "Connection: close\r\n\r\n".encode() + HTTP_BODY
        )
        await writer.drain()
    except (OSError, asyncio.IncompleteReadError):
        pass
    finally:
        await close(writer)


async def half_close_origin(reader, writer):
    try:
        writer.write(b"origin finished")
        await writer.drain()
        writer.write_eof()
        await reader.read()
    finally:
        await close(writer)


async def read_frame(reader):
    kind, stream, length = struct.unpack(HDR_FMT, await reader.readexactly(HDR_LEN))
    return kind, stream, await reader.readexactly(length)


async def authenticate(reader, writer, key=PSK):
    nonce = await reader.readexactly(32)
    session = bytes(range(64, 80))
    hello = session + mac(key, b"ORB-MUX-V3", nonce, session)
    for chunk in (hello[:1], hello[1:17], hello[17:]):
        writer.write(chunk)
        await writer.drain()
    return await reader.read(32) if key != PSK else await authenticated_reply(
        reader, nonce, session
    )


async def authenticated_reply(reader, nonce, session):
    reply = await reader.readexactly(32)
    assert hmac.compare_digest(reply, mac(PSK, b"ORB-MUX-V3-OK", nonce, session))
    return reply


async def wire_checks(relay_port, echo_port, half_close_port, refused_port, context=None):
    kwargs = {"ssl": context, "server_hostname": "relay.test"} if context else {}
    reader, writer = await asyncio.open_connection(LOOPBACK, relay_port, **kwargs)
    try:
        if context:
            assert writer.get_extra_info("ssl_object").version() == "TLSv1.3"
        await authenticate(reader, writer)
        def opened(stream, port):
            return frame(1, stream, b"127.0.0.1\0" + struct.pack("!H", port))
        ping = struct.pack("!d", 1700000000.125)
        data = {1: random.Random(4).randbytes(85000), 2: b"satmux" * 15000}
        out = bytearray(frame(8, 0, ping))
        for stream in data:
            out += opened(stream, echo_port)
        for chunk_start in range(0, max(map(len, data.values())), 16384):
            for stream, payload in data.items():
                part = payload[chunk_start:chunk_start + 16384]
                if part:
                    out += frame(5, stream, zlib.compress(part)) if stream == 2 else frame(4, stream, part)
        out += frame(6, 1) + frame(6, 2) + opened(3, refused_port) + opened(4, half_close_port)
        for chunk in (out[:3], out[3:9], out[9:]):
            writer.write(chunk)
            await writer.drain()
        assert (await read_frame(reader)) == (9, 0, ping)
        received = {1: bytearray(), 2: bytearray(), 4: bytearray()}
        fin = set()
        reset = False
        while fin != {1, 2, 4} or not reset:
            kind, stream, body = await read_frame(reader)
            if kind == 4:
                received[stream].extend(body)
            elif kind == 5:
                received[stream].extend(zlib.decompress(body))
            elif kind == 6:
                fin.add(stream)
            elif kind == 7 and stream == 3:
                reset = True
            else:
                raise AssertionError((kind, stream))
        for stream, payload in data.items():
            assert hashlib.sha256(received[stream]).digest() == hashlib.sha256(payload).digest()
        assert received[4] == b"origin finished"
        writer.write(frame(4, 4, b"sent after destination FIN"))
        await writer.drain()

        # The pinned relay drops late writes for retired IDs without killing the carrier.
        writer.write(frame(8, 0, ping))
        await writer.drain()
        assert (await read_frame(reader)) == (9, 0, ping)
    finally:
        await close(writer)

    reader, writer = await asyncio.open_connection(LOOPBACK, relay_port, **kwargs)
    try:
        assert await authenticate(reader, writer, b"x" * 32) == b""
    finally:
        await close(writer)


def cert(directory, label, *, expired=False):
    basename = label + ("-expired" if expired else "")
    key = directory / f"{basename}.key"
    pem = directory / f"{basename}.pem"
    request = directory / f"{basename}.csr"
    checks = {"check": True, "stdout": subprocess.DEVNULL, "stderr": subprocess.DEVNULL}
    command = [
        "openssl", "req", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256",
        "-noenc", "-subj", f"/CN={label}", "-addext", f"subjectAltName=DNS:{label}",
        "-keyout", str(key),
    ]
    if expired:
        subprocess.run(command + ["-new", "-out", str(request)], **checks)
        subprocess.run([
            "openssl", "x509", "-req", "-in", str(request), "-signkey", str(key),
            "-copy_extensions", "copy", "-days", "0", "-out", str(pem),
        ], **checks)
    else:
        subprocess.run(command + ["-x509", "-days", "2", "-out", str(pem)], **checks)
    return key, pem


async def tls_rejection(port, trust, name, code):
    context = ssl.create_default_context(cafile=trust)
    try:
        _, writer = await asyncio.open_connection(LOOPBACK, port, ssl=context, server_hostname=name)
    except ssl.SSLCertVerificationError as error:
        assert error.verify_code == code, error
        return
    await close(writer)
    raise AssertionError("invalid relay certificate was accepted")


async def socks(port, target):
    reader, writer = await asyncio.open_connection(LOOPBACK, port)
    writer.write(b"\x05\x01\x00")
    await writer.drain()
    assert await reader.readexactly(2) == b"\x05\x00"
    writer.write(b"\x05\x01\x00\x01\x7f\x00\x00\x01" + struct.pack("!H", target))
    await writer.drain()
    assert (await reader.readexactly(10))[:2] == b"\x05\x00"
    return reader, writer


async def connect_proxy(port, target):
    reader, writer = await asyncio.open_connection(LOOPBACK, port)
    writer.write(f"CONNECT 127.0.0.1:{target} HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".encode())
    await writer.drain()
    assert (await reader.readuntil(b"\r\n\r\n")).startswith(b"HTTP/1.1 200 ")
    return reader, writer


async def desktop_checks(relay_port, echo_port, origin_port, certs):
    socks_port, http_port = ports(2)
    relay_pem, origin_pem = certs
    desktop = [
        sys.executable, "client/client.py", "--host", LOOPBACK, "--port", str(relay_port),
        "--carriers", "4", "--socks-port", str(socks_port), "--http-port", str(http_port),
    ]
    if relay_pem:
        desktop += ["--tls-name", "relay.test", "--ca-file", str(relay_pem)]
    else:
        desktop += ["--plaintext-lab"]
    async with process(*desktop) as running:
        await wait_ready(running, "warm pool=4/4")
        async def roundtrip(index):
            reader, writer = await socks(socks_port, echo_port)
            try:
                data = random.Random(index).randbytes(100000 + index)
                writer.write(data)
                await writer.drain()
                assert await reader.readexactly(len(data)) == data
            finally:
                await close(writer)
        await asyncio.gather(*(roundtrip(index) for index in range(10)))

        origin_trust = ssl.create_default_context(cafile=origin_pem)
        reader, writer = await connect_proxy(http_port, origin_port)
        try:
            await writer.start_tls(origin_trust, server_hostname="origin.test")
            assert writer.get_extra_info("ssl_object").server_hostname == "origin.test"
            writer.write(b"GET / HTTP/1.1\r\nHost: origin.test\r\n\r\n")
            await writer.drain()
            headers = await reader.readuntil(b"\r\n\r\n")
            assert headers.startswith(b"HTTP/1.1 200 OK\r\n")
            assert await reader.readexactly(len(HTTP_BODY)) == HTTP_BODY
        finally:
            await close(writer)

        _, writer = await connect_proxy(http_port, origin_port)
        try:
            try:
                await writer.start_tls(origin_trust, server_hostname="incorrect.test")
            except ssl.SSLCertVerificationError:
                pass
            else:
                raise AssertionError("invalid origin identity was accepted through Satmux")
        finally:
            await close(writer)


async def swift_checks(relay_port, echo_port, refused_port, container):
    package_path = ROOT / "ios/Packages/SatmuxCore"
    if container:
        command = [
            "podman", "run", "--rm", "--timeout", "90", "--network", "host",
            "--security-opt", "label=disable",
            "-v", f"{ROOT}:/satmux:ro", "-e", "SATMUX_INTEROP_PORT", "-e", "SATMUX_ECHO_PORT",
            "-e", "SATMUX_REFUSED_PORT",
            "docker.io/library/swift:6.2.4", "swift", "test", "--scratch-path", "/tmp/swift-tests",
            "--package-path", "/satmux/ios/Packages/SatmuxCore",
        ]
    else:
        command = ["swift", "test", "--package-path", str(package_path)]
    command += ["--filter", "SatmuxInteropTests"]
    runner = await asyncio.create_subprocess_exec(*command, env={
        **os.environ, "SATMUX_INTEROP_PORT": str(relay_port), "SATMUX_ECHO_PORT": str(echo_port),
        "SATMUX_REFUSED_PORT": str(refused_port),
    })
    try:
        if await runner.wait():
            raise RuntimeError("Swift interoperability tests failed")
    finally:
        if runner.returncode is None:
            with suppress(ProcessLookupError):
                runner.terminate()
            try:
                await asyncio.wait_for(runner.wait(), 5)
            except TimeoutError:
                with suppress(ProcessLookupError):
                    runner.kill()
                await runner.wait()


async def run(with_swift, container):
    stored = Path(__file__).with_name("golden.json")
    assert json.loads(stored.read_text()) == golden()
    print("PASS pinned-source golden fixtures", flush=True)
    with tempfile.TemporaryDirectory() as path:
        directory = Path(path)
        relay_key, relay_pem = cert(directory, "relay.test")
        origin_key, origin_pem = cert(directory, "origin.test")
        expired_key, expired_pem = cert(directory, "relay.test", expired=True)
        origin_context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        origin_context.load_cert_chain(origin_pem, origin_key)
        relay_context = ssl.create_default_context(cafile=relay_pem)
        relay_context.minimum_version = ssl.TLSVersion.TLSv1_3
        origin = await asyncio.start_server(https_origin, LOOPBACK, 0, ssl=origin_context)
        plain_echo = await asyncio.start_server(echo, LOOPBACK, 0)
        half_close = await asyncio.start_server(half_close_origin, LOOPBACK, 0)
        origin_port = origin.sockets[0].getsockname()[1]
        echo_port = plain_echo.sockets[0].getsockname()[1]
        half_close_port = half_close.sockets[0].getsockname()[1]
        direct_port, tls_port, backend_port, refused_port = ports(4)
        async with origin, plain_echo, half_close:
            async with process(sys.executable, str(REFERENCE), "server", "--host", LOOPBACK,
                               "--port", str(direct_port)) as direct:
                await wait_ready(direct, "Listening")
                async with asyncio.timeout(30):
                    await wire_checks(direct_port, echo_port, half_close_port, refused_port)
                    await desktop_checks(direct_port, echo_port, origin_port, (None, origin_pem))
                print("PASS pinned relay wire and desktop plaintext interoperability", flush=True)
                if with_swift:
                    async with asyncio.timeout(240):
                        await swift_checks(direct_port, echo_port, refused_port, container)
                    print("PASS Swift core against the unmodified relay", flush=True)

            async with process(
                sys.executable, "server/relay.py", "--host", LOOPBACK, "--port", str(tls_port),
                "--backend-port", str(backend_port), "--cert", str(relay_pem), "--key", str(relay_key),
            ) as secured:
                await wait_ready(secured, "TLS 1.3 relay listening")
                async with asyncio.timeout(30):
                    await wire_checks(tls_port, echo_port, half_close_port, refused_port, relay_context)
                    await tls_rejection(tls_port, relay_pem, "wrong.test", 62)
                    await tls_rejection(tls_port, origin_pem, "relay.test", 18)
                    reader, writer = await asyncio.open_connection(LOOPBACK, tls_port)
                    try:
                        assert await reader.read(32) == b""
                    finally:
                        await close(writer)
                    await desktop_checks(tls_port, echo_port, origin_port, (relay_pem, origin_pem))
            async with process(
                sys.executable, "server/relay.py", "--host", LOOPBACK, "--port", str(tls_port),
                "--backend-port", str(backend_port), "--cert", str(expired_pem), "--key", str(expired_key),
            ) as expired:
                await wait_ready(expired, "TLS 1.3 relay listening")
                await tls_rejection(tls_port, expired_pem, "relay.test", 10)
            print("PASS TLS 1.3 relay, fail-closed certificate and PSK checks, desktop origin HTTPS", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    swift = parser.add_mutually_exclusive_group()
    swift.add_argument("--swift", action="store_true", help="also exercise the Swift client")
    swift.add_argument("--swift-container", action="store_true", help="exercise Swift in local Podman")
    parser.add_argument("--write-fixtures", action="store_true")
    args = parser.parse_args()
    if args.write_fixtures:
        path = Path(__file__).with_name("golden.json")
        path.write_text(json.dumps(golden(), indent=2) + "\n")
    else:
        asyncio.run(run(args.swift or args.swift_container, args.swift_container))
