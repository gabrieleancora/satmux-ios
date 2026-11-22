#!/usr/bin/env python3
"""Serve deterministic HTTP/1.1 bodies or measure them through direct TCP or SOCKS5."""

import argparse
import asyncio
from contextlib import suppress
import hashlib
import json
import math
import random
import ssl
import statistics
import struct
import time


def payload(size):
    return random.Random(20261122).randbytes(size)


async def close(writer):
    writer.close()
    with suppress(OSError, TimeoutError):
        await asyncio.wait_for(writer.wait_closed(), 2)


async def serve(args):
    body = payload(args.bytes)
    context = None
    if args.cert:
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(args.cert, args.key)

    async def respond(reader, writer):
        try:
            while request := await reader.readuntil(b"\r\n\r\n"):
                if not request.startswith(b"GET / HTTP/1.1\r\n"):
                    break
                writer.write(f"HTTP/1.1 200 OK\r\nContent-Length: {len(body)}\r\n\r\n".encode())
                for offset in range(0, len(body), 65536):
                    writer.write(body[offset:offset + 65536])
                    await writer.drain()
        except (OSError, asyncio.IncompleteReadError, asyncio.LimitOverrunError):
            pass
        finally:
            await close(writer)

    server = await asyncio.start_server(respond, args.host, args.port, ssl=context)
    print(f"Origin listening with {len(body)} byte body", flush=True)
    async with server:
        await server.serve_forever()


async def dial(args, context):
    writer = None
    try:
        if args.socks_port:
            reader, writer = await asyncio.open_connection("127.0.0.1", args.socks_port)
            writer.write(b"\x05\x01\x00")
            await writer.drain()
            if await reader.readexactly(2) != b"\x05\x00":
                raise OSError("SOCKS5 negotiation failed")
            host = args.host.encode("idna")
            writer.write(b"\x05\x01\x00\x03" + bytes([len(host)]) + host + struct.pack("!H", args.port))
            await writer.drain()
            reply = await reader.readexactly(10)
            if reply[:4] != b"\x05\x00\x00\x01":
                raise OSError("SOCKS5 TCP stream failed")
        else:
            reader, writer = await asyncio.open_connection(args.host, args.port)
        if context:
            await writer.start_tls(context, server_hostname=args.tls_name)
        return reader, writer
    except BaseException:
        if writer:
            await close(writer)
        raise


async def measure(args):
    digest = hashlib.sha256(payload(args.bytes)).digest()
    context = ssl.create_default_context(cafile=args.ca_file) if args.tls_name else None
    samples = []

    async def worker(worker_id):
        writer = None
        try:
            for sample_id in range(args.samples):
                start = time.perf_counter()
                fresh = writer is None
                outcome = {"worker": worker_id, "sample": sample_id, "fresh_origin_connection": fresh}
                try:
                    async with asyncio.timeout(args.timeout):
                        if fresh:
                            reader, writer = await dial(args, context)
                        ready = time.perf_counter()
                        writer.write(f"GET / HTTP/1.1\r\nHost: {args.host}\r\n\r\n".encode("ascii"))
                        await writer.drain()
                        first_byte = await reader.readexactly(1)
                        first = time.perf_counter()
                        headers = first_byte + await reader.readuntil(b"\r\n\r\n")
                        expected = f"Content-Length: {args.bytes}\r\n".encode()
                        if not headers.startswith(b"HTTP/1.1 200 ") or expected not in headers:
                            raise ValueError("unexpected HTTP response")
                        received = hashlib.sha256()
                        remaining = args.bytes
                        while remaining:
                            chunk = await reader.readexactly(min(65536, remaining))
                            received.update(chunk)
                            remaining -= len(chunk)
                        if received.digest() != digest:
                            raise ValueError("unexpected origin body")
                        done = time.perf_counter()
                        outcome.update(
                            setup_ms=(ready - start) * 1e3, ttfb_ms=(first - start) * 1e3,
                            completion_ms=(done - start) * 1e3,
                            goodput_mbps=args.bytes * 8 / max(done - first, 1e-9) / 1e6,
                        )
                except (OSError, asyncio.IncompleteReadError, TimeoutError, ValueError) as error:
                    outcome["error"] = f"{type(error).__name__}: {error}"
                samples.append(outcome)
                if writer and (not args.reuse or "error" in outcome):
                    await close(writer)
                    writer = None
        finally:
            if writer:
                await close(writer)

    cpu_start = time.process_time()
    await asyncio.gather(*(worker(worker_id) for worker_id in range(args.concurrency)))
    good = [item for item in samples if "error" not in item]
    groups = {}
    for fresh in (True, False):
        successful = [sample for sample in good if sample["fresh_origin_connection"] == fresh]
        if not successful:
            continue
        summary = {}
        for metric in ("setup_ms", "ttfb_ms", "completion_ms", "goodput_mbps"):
            values = sorted(item[metric] for item in successful)
            summary[metric] = {
                "median": statistics.median(values),
                "p95": values[math.ceil(0.95 * len(values)) - 1],
            }
        groups["fresh" if fresh else "reused"] = summary
    print(json.dumps({
        "configuration": vars(args), "benchmark_cpu_seconds": time.process_time() - cpu_start,
        "failure_rate": (len(samples) - len(good)) / len(samples), "summary": groups,
        "samples": sorted(samples, key=lambda row: (row["worker"], row["sample"])),
    }, indent=2))
    return 0 if len(good) == len(samples) else 1


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_subparsers(dest="mode", required=True)
    server = modes.add_parser("origin")
    server.add_argument("--cert")
    server.add_argument("--key")
    client = modes.add_parser("measure")
    client.add_argument("--socks-port", type=int)
    client.add_argument("--tls-name")
    client.add_argument("--ca-file")
    client.add_argument("--samples", type=int, default=10)
    client.add_argument("--concurrency", type=int, default=1)
    client.add_argument("--timeout", type=float, default=90)
    client.add_argument("--reuse", action="store_true")
    for mode in (server, client):
        mode.add_argument("--host", required=True)
        mode.add_argument("--port", type=int, default=18080)
        mode.add_argument("--bytes", type=int, default=1048576)
    args = parser.parse_args()
    if args.bytes < 1 or not 1 <= args.port <= 65535:
        parser.error("use a positive body size and a valid TCP port")
    if args.mode == "origin":
        if bool(args.cert) != bool(args.key):
            parser.error("--cert and --key must be specified together")
        asyncio.run(serve(args))
    else:
        if args.samples < 1 or args.concurrency < 1 or args.timeout <= 0:
            parser.error("counts and timeout must be positive")
        raise SystemExit(asyncio.run(measure(args)))
