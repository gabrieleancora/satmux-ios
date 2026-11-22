#!/usr/bin/env python3
"""Compare direct HTTPS, reference Satmux and TLS Satmux in private Linux namespaces."""

import argparse
import asyncio
from contextlib import suppress
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests" / "interop"))
from run import REFERENCE, cert, process, wait_ready

HOST = "198.18.0.2"
BENCH = "tests/network/benchmark.py"


def configure(peer, loss, rate):
    enter = ["nsenter", f"--net=/proc/{peer}/ns/net", "--"]
    subprocess.run(["ip", "link", "add", "sm-client", "type", "veth", "peer", "name",
                    "sm-relay", "netns", str(peer)], check=True)
    for prefix, name, address in [([], "sm-client", "198.18.0.1"), (enter, "sm-relay", HOST)]:
        subprocess.run(prefix + ["ip", "link", "set", "lo", "up"], check=True)
        subprocess.run(prefix + ["ip", "addr", "add", f"{address}/30", "dev", name], check=True)
        subprocess.run(prefix + ["ip", "link", "set", name, "up"], check=True)
        subprocess.run(prefix + ["ethtool", "-K", name, "gro", "off", "gso", "off", "tso", "off"],
                       check=True, stdout=subprocess.DEVNULL)
        subprocess.run(prefix + ["tc", "qdisc", "add", "dev", name, "root", "netem",
                                "limit", "2500", "delay", "300ms", "loss", f"{loss}%",
                                "rate", f"{rate}kbit"], check=True)
    return enter


async def measure(args, origin_pem, port, size, workers, socks_port=None):
    command = [
        sys.executable, BENCH, "measure", "--host", HOST, "--port", str(port),
        "--bytes", str(size), "--tls-name", "origin.test", "--ca-file", str(origin_pem),
        "--concurrency", str(workers), "--samples", str(args.samples), "--timeout",
        str(args.timeout), "--reuse",
    ]
    if socks_port:
        command += ["--socks-port", str(socks_port)]
    child = await asyncio.create_subprocess_exec(*command, cwd=ROOT, stdout=asyncio.subprocess.PIPE)
    try:
        output, _ = await child.communicate()
        if child.returncode not in (0, 1):
            raise RuntimeError(f"benchmark process exited with {child.returncode}")
        result = json.loads(output)
        result["configuration"]["ca_file"] = "generated origin.test certificate"
        return result
    finally:
        if child.returncode is None:
            child.terminate()
            await child.wait()


def process_peak_kib(pid):
    for line in Path(f"/proc/{pid}/status").read_text().splitlines():
        if line.startswith("VmHWM:"):
            return int(line.split()[1])
    return None


def process_cpu_seconds(pid):
    fields = Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()
    return (int(fields[11]) + int(fields[12])) / os.sysconf("SC_CLK_TCK")


async def run(args):
    peer = await asyncio.create_subprocess_exec("unshare", "--net", "sleep", "infinity")
    try:
        local_network = os.readlink("/proc/self/ns/net")
        for _ in range(100):
            if peer.returncode is not None:
                raise RuntimeError("unable to create relay network namespace")
            with suppress(FileNotFoundError):
                if os.readlink(f"/proc/{peer.pid}/ns/net") != local_network:
                    break
            await asyncio.sleep(0.02)
        else:
            raise RuntimeError("relay network namespace did not start")
        enter = configure(peer.pid, args.loss, args.rate)
        await measure_lab(args, enter)
    finally:
        with suppress(ProcessLookupError):
            peer.terminate()
        await peer.wait()


async def measure_lab(args, enter):
    with tempfile.TemporaryDirectory() as path:
        directory = Path(path)
        origin_key, origin_pem = cert(directory, "origin.test")
        relay_key, relay_pem = cert(directory, "relay.test")

        def origin(port, size):
            return process(*enter, sys.executable, BENCH, "origin", "--host", HOST,
                           "--port", str(port), "--bytes", str(size), "--key", str(origin_key),
                           "--cert", str(origin_pem))

        def relay(port, tls):
            if tls:
                return process(*enter, sys.executable, "server/relay.py", "--host", HOST,
                               "--port", str(port), "--cert", str(relay_pem), "--key", str(relay_key))
            return process(*enter, sys.executable, str(REFERENCE), "server", "--host", HOST,
                           "--port", str(port))

        origin1_port, origin2_port = 18080, 18081
        plain_port, tls_port, socks_port = 8443, 8444, 1080
        small, bulk = 65536, 1048576
        records = []
        async with (origin(origin1_port, small) as interactive, origin(origin2_port, bulk) as transfer,
                    relay(plain_port, False) as reference_relay, relay(tls_port, True) as tls_relay):
            await wait_ready(interactive, "Origin listening")
            await wait_ready(transfer, "Origin listening")
            await wait_ready(reference_relay, "Listening")
            await wait_ready(tls_relay, "TLS 1.3 relay listening")

            async def scenarios(mode, count=None, socks=None):
                print(f"Measuring {mode} with {count or 0} carriers at {args.loss}% loss", file=sys.stderr)
                record = {"mode": mode, "carriers": count}
                record["interactive"] = await measure(args, origin_pem, origin1_port, small, 6, socks)
                record["bulk"] = await measure(args, origin_pem, origin2_port, bulk, 1, socks)
                records.append(record)
                return record

            await scenarios("direct")
            for count in args.carriers:
                for transport in ("reference-plaintext", "satmux-tls"):
                    if transport == "reference-plaintext":
                        command = [sys.executable, str(REFERENCE), "client", "--host", HOST,
                                   "--port", str(plain_port), "--gh-sock", "", "--fast-port", "0"]
                    else:
                        command = [sys.executable, "client/client.py", "--host", HOST, "--port",
                                   str(tls_port), "--tls-name", "relay.test", "--ca-file", str(relay_pem)]
                    command += ["--carriers", str(count), "--socks-port", str(socks_port)]
                    start = time.perf_counter()
                    async with process(*command) as client:
                        try:
                            await wait_ready(client, f"warm pool={count}/{count}", timeout=45)
                        except (RuntimeError, TimeoutError) as error:
                            records.append({
                                "mode": transport, "carriers": count, "startup_error": str(error),
                                "startup_seconds": time.perf_counter() - start,
                                "last_log_lines": client[1][-5:],
                            })
                            continue
                        warmup_ms = (time.perf_counter() - start) * 1000
                        start_cpu = process_cpu_seconds(client[0].pid)
                        record = await scenarios(transport, count, socks_port)
                        record["cold_process_and_carrier_start_ms"] = warmup_ms
                        record["client_peak_rss_kib"] = process_peak_kib(client[0].pid)
                        record["client_cpu_seconds_during_scenarios"] = (
                            process_cpu_seconds(client[0].pid) - start_cpu
                        )

    print(json.dumps({
        "carrier_path": {"one_way_delay_ms": 300, "one_way_loss_percent": args.loss,
                         "per_direction_aggregate_kbit_s": args.rate},
        "samples_per_worker": args.samples,
        "records": records,
    }, indent=2))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--loss", type=float, choices=(0, 0.5, 1), default=0)
    parser.add_argument("--rate", type=int, default=4500)
    parser.add_argument("--carriers", type=int, nargs="+", choices=(1, 4, 8, 12), default=[1, 4, 8, 12])
    parser.add_argument("--samples", type=int, default=4)
    parser.add_argument("--timeout", type=float, default=90)
    args = parser.parse_args()
    if args.rate < 1 or args.samples < 1 or args.timeout <= 0:
        parser.error("rate, sample count, and timeout must be positive")
    # Re-enter only after creating a new network namespace.
    namespace = os.readlink("/proc/self/ns/net")
    parent = os.environ.get("SATMUX_LAB_PARENT_NETWORK")
    if parent is None:
        os.execvpe(
            "unshare", ["unshare", "--user", "--map-root-user", "--net", sys.executable, *sys.argv],
            dict(os.environ, SATMUX_LAB_PARENT_NETWORK=namespace),
        )
    if namespace == parent:
        parser.error("could not isolate benchmark network settings")
    asyncio.run(run(args))
