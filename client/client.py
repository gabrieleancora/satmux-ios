#!/usr/bin/env python3
"""Run the desktop Satmux SOCKS5 and HTTP proxy client."""

import argparse
import asyncio
import ipaddress
import os
from pathlib import Path
import signal
import ssl
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from satmux_runtime import bridge, close
from satmux import run_client


async def run(args, psk, context):
    bridge_server = None
    sessions = set()
    relay_host, relay_port = args.host, args.port
    if context:
        # Report the first TLS error before starting the reference client's retry loop.
        async def connect():
            return await asyncio.wait_for(asyncio.open_connection(
                args.host, args.port, ssl=context, server_hostname=args.tls_name or args.host
            ), 12)

        async def carrier(reader, writer):
            session = asyncio.current_task()
            sessions.add(session)
            try:
                await bridge(reader, writer, connect)
            finally:
                sessions.discard(session)

        _, probe = await connect()
        await close(probe)
        bridge_server = await asyncio.start_server(carrier, "127.0.0.1", 0)
        relay_host, relay_port = bridge_server.sockets[0].getsockname()

    stop = asyncio.Event()
    loop = asyncio.get_running_loop()
    for signum in (signal.SIGINT, signal.SIGTERM):
        loop.add_signal_handler(signum, stop.set)
    stopping = asyncio.create_task(stop.wait())
    desktop = asyncio.create_task(run_client(
        relay_host, relay_port, psk, args.carriers, args.socks_port, args.http_port,
        fast_port=0, gh_sock="",
    ))
    try:
        done, _ = await asyncio.wait((stopping, desktop), return_when=asyncio.FIRST_COMPLETED)
        for task in done:
            await task
    finally:
        if bridge_server:
            bridge_server.close()
            await bridge_server.wait_closed()
        stopping.cancel()
        desktop.cancel()
        for session in sessions.copy():
            session.cancel()
        await asyncio.gather(stopping, desktop, *sessions, return_exceptions=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", required=True, help="relay hostname or bootstrap IP")
    parser.add_argument("--port", type=int, default=8444)
    parser.add_argument("--tls-name", help="certificate hostname for a bootstrap IP")
    parser.add_argument("--ca-file", help="optional private CA certificate")
    parser.add_argument("--psk-file", type=Path, help="32-byte key as hex; defaults to SATMUX_PSK")
    parser.add_argument("--carriers", type=int, choices=range(1, 13), default=4)
    parser.add_argument("--socks-port", type=int, default=1080)
    parser.add_argument("--http-port", type=int, default=8080)
    parser.add_argument("--plaintext-lab", action="store_true", help="explicit loopback-only plaintext")
    args = parser.parse_args()
    if not all(1 <= port <= 65535 for port in (args.port, args.socks_port, args.http_port)):
        parser.error("ports must be between 1 and 65535")
    if args.socks_port == args.http_port:
        parser.error("SOCKS5 and HTTP proxy ports must differ")
    try:
        key_text = args.psk_file.read_text("ascii") if args.psk_file else os.getenv("SATMUX_PSK", "")
        psk = bytes.fromhex(key_text)
    except (OSError, ValueError):
        parser.error("unable to read the hex key")
    if len(psk) != 32:
        parser.error("provide a 32-byte hex key with --psk-file or SATMUX_PSK")
    try:
        context = None
        if args.plaintext_lab:
            if not ipaddress.ip_address(args.host).is_loopback or args.ca_file or args.tls_name:
                parser.error("plaintext mode is loopback-only and excludes TLS options")
        else:
            context = ssl.create_default_context(cafile=args.ca_file)
            context.minimum_version = ssl.TLSVersion.TLSv1_3
        asyncio.run(run(args, psk, context))
    except (OSError, TimeoutError, ValueError) as error:
        parser.exit(1, f"Satmux desktop client failed: {error}\n")


if __name__ == "__main__":
    main()
