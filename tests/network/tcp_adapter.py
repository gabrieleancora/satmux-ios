"""Exercise the real C adapter using checksummed IPv4/IPv6 TCP packets."""
import ctypes
import ipaddress
from pathlib import Path
import socket
import struct
import subprocess
import tempfile

VOID = ctypes.c_void_p
SIZE = ctypes.c_size_t
ID = ctypes.c_uint64
FAMILY = ctypes.c_int32
PACKET = ctypes.CFUNCTYPE(None, VOID, VOID, SIZE, FAMILY)
OPEN = ctypes.CFUNCTYPE(None, VOID, ID, ctypes.c_char_p, ctypes.c_uint16)
DATA = ctypes.CFUNCTYPE(None, VOID, ID, VOID, SIZE)
EVENT = ctypes.CFUNCTYPE(None, VOID, ID)


class Callbacks(ctypes.Structure):
    _fields_ = [
        ("packet", PACKET),
        ("opened", OPEN),
        ("data", DATA),
        ("eof", EVENT),
        ("reset", EVENT),
    ]


def checksum(data):
    if len(data) % 2:
        data += b"\x00"
    total = sum(struct.unpack(f"!{len(data) // 2}H", data))
    while total >> 16:
        total = (total & 0xFFFF) + (total >> 16)
    return ~total & 0xFFFF


def ip_packet(src, dst, protocol, segment):
    if src.version == 4:
        header = struct.pack(
            "!BBHHHBBH4s4s", 0x45, 0, 20 + len(segment), 0, 0, 64,
            protocol, 0, src.packed, dst.packed,
        )
        return header[:10] + struct.pack("!H", checksum(header)) + header[12:] + segment
    return struct.pack(
        "!IHBB16s16s", 0x60000000, len(segment), protocol, 64, src.packed, dst.packed,
    ) + segment


def tcp_packet(src, dst, src_port, dst_port, seq, ack, flags, payload=b""):
    segment = struct.pack(
        "!HHIIBBHHH", src_port, dst_port, seq, ack, 0x50, flags, 32768, 0, 0,
    ) + payload
    pseudo = src.packed + dst.packed
    if src.version == 4:
        pseudo += struct.pack("!BBH", 0, socket.IPPROTO_TCP, len(segment))
    else:
        pseudo += struct.pack("!I3xB", len(segment), socket.IPPROTO_TCP)
    return ip_packet(
        src, dst, socket.IPPROTO_TCP,
        segment[:16] + struct.pack("!H", checksum(pseudo + segment)) + segment[18:],
    )


def load_adapter(path):
    lib = ctypes.CDLL(path)
    lib.satmux_tcp_create.argtypes = [Callbacks, VOID]
    lib.satmux_tcp_create.restype = VOID
    lib.satmux_tcp_destroy.argtypes = [VOID]
    lib.satmux_tcp_input.argtypes = [VOID, VOID, SIZE, FAMILY]
    lib.satmux_tcp_tick.argtypes = [VOID]
    lib.satmux_tcp_send.argtypes = [VOID, ID, VOID, SIZE]
    lib.satmux_tcp_send.restype = SIZE
    lib.satmux_tcp_acknowledge.argtypes = [VOID, ID, SIZE]
    lib.satmux_tcp_finish.argtypes = [VOID, ID]
    return lib


def main(path):
    lib = load_adapter(path)
    emitted, opened, received, ended, reset = [], [], [], [], []
    callbacks = Callbacks(
        PACKET(lambda _, data, size, family: emitted.append((ctypes.string_at(data, size), family))),
        OPEN(lambda _, flow, host, port: opened.append((flow, host.decode(), port))),
        DATA(lambda _, flow, data, size: received.append((flow, ctypes.string_at(data, size)))),
        EVENT(lambda _, flow: ended.append(flow)),
        EVENT(lambda _, flow: reset.append(flow)),
    )
    adapter = lib.satmux_tcp_create(callbacks, None)
    assert adapter
    try:
        flows = []
        for src_host, dst_host in [
            ("10.0.0.8", "203.0.113.8"),
            ("fd00::1234", "2001:db8::8"),
            ("10.0.0.8", "198.51.100.8"),
        ]:
            src, dst = map(ipaddress.ip_address, (src_host, dst_host))
            header_size = 20 if src.version == 4 else 40
            family = socket.AF_INET if src.version == 4 else socket.AF_INET6
            def input_tcp(seq, ack, flags, payload=b""):
                packet = tcp_packet(src, dst, 44444, 443, seq, ack, flags, payload)
                lib.satmux_tcp_input(adapter, packet, len(packet), family)

            input_tcp(100, 0, 0x02)
            assert emitted, f"No SYN-ACK from {dst}"
            reply, reply_family = emitted[-1]
            assert reply_family == family
            assert reply[12:16] == dst.packed if family == socket.AF_INET else reply[8:24] == dst.packed
            assert reply[header_size + 13] == 0x12
            server_seq = struct.unpack_from("!I", reply, header_size + 4)[0]
            input_tcp(101, server_seq + 1, 0x10)
            flow, host, port = opened[-1]
            assert (ipaddress.ip_address(host), port) == (dst, 443), (host, port, dst)
            assert flow not in [entry[0] for entry in flows]
            input_tcp(101, server_seq + 1, 0x18, b"ping")
            assert received[-1] == (flow, b"ping")
            lib.satmux_tcp_acknowledge(adapter, flow, 4)
            flows.append((flow, src, dst, header_size, family, server_seq))

        # Emit application data after input changed the stack's current interface
        # addresses. Each connection must retain its own destination as source.
        for flow, src, dst, header_size, family, server_seq in flows:
            assert lib.satmux_tcp_send(adapter, flow, b"pong", 4) == 4
            reply, reply_family = emitted[-1]
            assert reply_family == family
            assert reply[12:16] == dst.packed if family == socket.AF_INET else reply[8:24] == dst.packed
            assert reply[header_size + 20:] == b"pong"
            packet = tcp_packet(src, dst, 44444, 443, 105, server_seq + 5, 0x11)
            lib.satmux_tcp_input(adapter, packet, len(packet), family)
            assert ended[-1] == flow
            lib.satmux_tcp_finish(adapter, flow)
            reply, _ = emitted[-1]
            assert reply[header_size + 13] & 0x01
            packet = tcp_packet(src, dst, 44444, 443, 106, server_seq + 6, 0x10)
            lib.satmux_tcp_input(adapter, packet, len(packet), family)
        assert reset == [], reset

        # Keep the client-side FIN/TIME_WAIT state in lwIP while freeing bridge slots.
        src = ipaddress.ip_address("10.0.0.8")
        dst = ipaddress.ip_address("203.0.113.8")
        for source_port in range(50000, 50160):
            def input_ipv4(seq, ack, flags):
                packet = tcp_packet(src, dst, source_port, 443, seq, ack, flags)
                lib.satmux_tcp_input(adapter, packet, len(packet), socket.AF_INET)

            input_ipv4(100, 0, 0x02)
            reply, _ = emitted[-1]
            assert reply[33] == 0x12
            server_next = (struct.unpack_from("!I", reply, 24)[0] + 1) & 0xFFFFFFFF
            opened_before = len(opened)
            input_ipv4(101, server_next, 0x10)
            assert len(opened) == opened_before + 1
            flow = opened[-1][0]
            lib.satmux_tcp_finish(adapter, flow)
            assert emitted[-1][0][33] & 0x01
            input_ipv4(101, (server_next + 1) & 0xFFFFFFFF, 0x11)
            assert ended[-1] == flow
        assert reset == [], reset

        # Unhandled UDP receives an ICMP response in both families.
        for _, src, dst, header_size, family, _ in flows[:2]:
            udp = struct.pack("!HHHH", 44444, 443, 8, 0)
            packet = ip_packet(src, dst, socket.IPPROTO_UDP, udp)
            count = len(emitted)
            lib.satmux_tcp_input(adapter, packet, len(packet), family)
            assert len(emitted) == count + 1, f"No ICMP response for IPv{src.version}"
            reply, reply_family = emitted[-1]
            assert reply_family == family
            assert reply[header_size:header_size + 2] == (
                b"\x03\x02" if src.version == 4 else b"\x04\x01"
            )
    finally:
        lib.satmux_tcp_destroy(adapter)
    adapter = lib.satmux_tcp_create(callbacks, None)
    assert adapter
    lib.satmux_tcp_destroy(adapter)
    print("PASS lwIP IPv4/IPv6 flows, data, FIN, TIME_WAIT slot release, UDP response, and restart")


if __name__ == "__main__":
    source = Path(__file__).resolve().parents[2] / "ios/Packages/TCPAdapter/Sources/CTCPAdapter"
    with tempfile.TemporaryDirectory() as directory:
        library = Path(directory) / "libsatmux_tcp_test.so"
        core = sorted((source / "lwip/src/core").rglob("*.c"))
        subprocess.run([
            "cc", "-std=gnu11", "-shared", "-fPIC", "-I", "include", "-I", "port",
            "-I", "lwip/src/include", "satmux_tcp.c", *map(str, core), "-o", str(library),
        ], cwd=source, check=True)
        main(str(library))
