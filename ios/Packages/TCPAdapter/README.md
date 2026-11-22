# Satmux TCP adapter

The adapter embeds lwIP 2.2.1 from commit
`77dcd25a72509eb83f72b033d219b1d40cd8eb95`. The vendored files are the
upstream `src/core`, `src/include`, and `COPYING`. They retain their
upstream 3-clause BSD-style license. The port and adapter are separate from
the lwIP sources. [lwIP commit](https://github.com/lwip-tcpip/lwip/tree/77dcd25a72509eb83f72b033d219b1d40cd8eb95)

The port runs NO_SYS on one serial queue. It feeds IPv4 and IPv6 TCP packets
directly to lwIP's IP interface and returns synthesized packets to the same
consumer. A queue-confined callback carries ordered TCP data, local EOF and
reset events into the Swift bridge. The bridge returns receive-window credit
after a Satmux upload. lwIP handles sequence numbers, checksums, packet
building, congestion, retransmissions, and TCP timers. There are no
OS-bound listeners. lwIP listeners are private PCB records for TCP SYNs
from the virtual interface.

The port uses a 1280-byte MTU, 19,520-byte per-connection send and receive
windows, and at most 128 flow slots, with separate bounded pools for
listeners, segment descriptors and PCB state. No fragment reassembly or
IPv6 extension-header processing is exposed in this development profile.
Ordinary unsupported UDP elicits an IPv4 protocol-unreachable or an IPv6
unrecognized-next-header response. Physical-device protocol fallback still
requires testing.

On Linux, run `python3 tests/network/tcp_adapter.py` from the project root to
test the adapter with checksummed packets independently of Apple APIs.
