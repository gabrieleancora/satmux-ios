#!/usr/bin/env python3
"""Run the pinned Satmux relay over plaintext loopback or authenticated TLS."""

import argparse
import asyncio
import ipaddress
import os
from pathlib import Path
import signal
import socket
import ssl
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from satmux_runtime import bridge, close
from satmux import run_server


def listen_socket(host, port):
    family = socket.AF_INET6 if ipaddress.ip_address(host).version == 6 else socket.AF_INET
    sock = socket.socket(family, socket.SOCK_STREAM)
    try:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        if family == socket.AF_INET6:
            sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
        if hasattr(socket, "TCP_CONGESTION"):
            try:
                sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_CONGESTION, b"bbr")
                print("TLS listener congestion control: bbr", flush=True)
            except OSError:
                mode = sock.getsockopt(socket.IPPROTO_TCP, socket.TCP_CONGESTION, 32)
                print(f"TLS listener congestion control: {mode.split(bytes(1), maxsplit=1)[0].decode()}", flush=True)
        sock.bind((host, port))
        return sock
    except BaseException:
        sock.close()
        raise


async def serve_tls(args, context, backend):
    clients = set()

    async def carrier(reader, writer):
        task = asyncio.current_task()
        if len(clients) >= args.max_carriers:
            writer.transport.abort()
            return
        clients.add(task)
        try:
            await bridge(reader, writer, connect_backend)
        finally:
            clients.discard(task)

    async def connect_backend():
        return await asyncio.wait_for(asyncio.open_connection("127.0.0.1", args.backend_port), 3)

    try:
        # Allow the backend to bind and detect an occupied port before exposing TLS.
        for _ in range(100):
            if backend.done():
                await backend
            try:
                _, probe = await asyncio.open_connection("127.0.0.1", args.backend_port)
                await close(probe)
                break
            except ConnectionRefusedError:
                await asyncio.sleep(0.02)
        else:
            raise RuntimeError("Satmux loopback backend failed to start")

        with listen_socket(args.host, args.port) as sock:
            server = await asyncio.start_server(
                carrier, sock=sock, ssl=context, ssl_handshake_timeout=10
            )
            print(f"Satmux TLS 1.3 relay listening on {args.host}:{args.port}", flush=True)
            async with server:
                serving = asyncio.create_task(server.serve_forever())
                try:
                    await asyncio.wait((serving, backend), return_when=asyncio.FIRST_COMPLETED)
                    if backend.done():
                        await backend
                    await serving
                finally:
                    serving.cancel()
                    await asyncio.gather(serving, return_exceptions=True)
    finally:
        for client in clients.copy():
            client.cancel()
        await asyncio.gather(*clients, return_exceptions=True)


async def run(args, psk, context):
    shutdown = asyncio.Event()
    loop = asyncio.get_running_loop()
    for signum in (signal.SIGINT, signal.SIGTERM):
        loop.add_signal_handler(signum, shutdown.set)

    if context is None:
        tasks = [asyncio.create_task(run_server(args.host, args.port, psk))]
    else:
        backend = asyncio.create_task(run_server("127.0.0.1", args.backend_port, psk))
        tasks = [backend, asyncio.create_task(serve_tls(args, context, backend))]

    stopping = asyncio.create_task(shutdown.wait())
    try:
        finished, _ = await asyncio.wait([stopping, *tasks], return_when=asyncio.FIRST_COMPLETED)
        for task in finished:
            await task
    finally:
        for task in [stopping, *tasks]:
            task.cancel()
        await asyncio.gather(stopping, *tasks, return_exceptions=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", default="127.0.0.1", help="numeric listening IP")
    parser.add_argument("--port", type=int, default=8444)
    parser.add_argument("--backend-port", type=int, default=18444)
    parser.add_argument("--max-carriers", type=int, default=64)
    parser.add_argument("--psk-file", type=Path, help="32-byte key as hex; defaults to SATMUX_PSK")
    parser.add_argument("--cert", type=Path, help="TLS certificate and chain in PEM format")
    parser.add_argument("--key", type=Path, help="TLS private key in PEM format")
    parser.add_argument("--plaintext-lab", action="store_true", help="explicit loopback-only plaintext")
    args = parser.parse_args()
    try:
        address = ipaddress.ip_address(args.host)
        key_text = args.psk_file.read_text("ascii") if args.psk_file else os.getenv("SATMUX_PSK", "")
        psk = bytes.fromhex(key_text)
    except (OSError, ValueError) as error:
        message = error.strerror if isinstance(error, OSError) else "invalid listening IP or hex key"
        parser.error(message)
    if len(psk) != 32:
        parser.error("provide a 32-byte hex key with --psk-file or SATMUX_PSK")
    if not all(1 <= port <= 65535 for port in (args.port, args.backend_port)):
        parser.error("ports must be between 1 and 65535")
    if args.max_carriers < 1:
        parser.error("--max-carriers must be positive")
    context = None
    if args.plaintext_lab:
        if not address.is_loopback or args.cert or args.key:
            parser.error("plaintext mode is loopback-only and excludes TLS options")
    else:
        if not args.cert or not args.key:
            parser.error("--cert and --key are required for TLS")
        if args.port == args.backend_port:
            parser.error("the TLS and backend ports must differ")
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.minimum_version = ssl.TLSVersion.TLSv1_3
        context.num_tickets = 0
        try:
            context.load_cert_chain(args.cert, args.key)
        except OSError as error:
            parser.error(f"unable to load TLS credentials: {error.strerror or str(error)}")
    try:
        asyncio.run(run(args, psk, context))
    except (OSError, RuntimeError) as error:
        parser.exit(1, f"Satmux relay failed: {error}\n")


if __name__ == "__main__":
    main()
