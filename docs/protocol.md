# Board network protocol (draft)

**Status:** draft, Phase 0 §5 (B3/B4). Implemented by `sw/pump` (`ctrl.c`, `stream.c`,
`tput.h`) and the stdlib-only clients `tools/pumpctl.py` and `tools/udprecv.py`. Not yet run on
the board. Phase 5 extends it (mode, bitrate, IDR interval, QP limits, NEAR, frame rate, EDID
profile, stats; PLAN.md §6) and replaces the test payload with MPEG-TS (mode A) or the JPEG-LS
framing (mode B).

## Addressing

| What | Value |
|---|---|
| Board IPv4 | 192.168.1.254/24, no gateway, no DHCP (compiled in) |
| Board MAC | QSPI flash OTP if programmed, else locally administered (see `sw/pump/mac.h`); printed on the UART |
| Control | UDP port **5000** on the board |
| Stream | from board UDP port 5004 to **the IP address that sent `start`**, at the port given in `start` (default **5004**) |
| Also answered | ARP (requests for 192.168.1.254), ICMP echo (`ping`), UDP echo on port 7 (RFC 862) |

Everything else is dropped and counted (`net` on the UART). No fragments are sent or accepted.
All datagrams the board sends have DF set and fit one 1500-byte MTU frame: the Zynq-7000 GEM has
no jumbo-frame support (net_cfg bit 3 reserved; Linux's macb lists no jumbo capability for
`zynq`), so the largest test datagram is 1472 bytes of UDP payload.

## Control port (UDP 5000)

One command per datagram: printable ASCII, words separated by spaces, trailing CR/LF/spaces
ignored, at most 256 bytes. Every request gets one reply datagram, sent from port 5000 to the
request's source address and port. Replies start with `ok ` or `err `.

| Request | Reply | Effect |
|---|---|---|
| `status` | `ok status key=value ...` | none |
| `start [port]` | `ok start <ip>:<port>` | stream to the sender's IP at `port` (1-65535, default 5004); replaces a running stream (last `start` wins) |
| `stop` | `ok stop`, or `ok stop idle` | stop the stream (from any sender) |
| `keepalive` | `ok keepalive`; `err idle` if not streaming; `err not-owner` if from another IP | keeps the stream alive |
| `help` | `ok help status \| start [port] \| stop \| keepalive` | none |
| anything else | `err unknown-command` | none |

Errors: `err bad-request` (empty, too long, non-printable), `err bad-port`, `err link-down`
(no Ethernet link), `err busy uart-test` (a UART `tput` test is running).

**Keepalive:** the stream stops when **nothing has arrived from the streaming peer's IP address
for 5 s** (`CTRL_TIMEOUT_MS`). Any request from that address counts, not only `keepalive`.
Clients send `keepalive` every **1 s**, so up to four in a row may be lost. The source port of
the keepalives doesn't matter (a client may reopen its socket).

`status` keys (more will be added; clients must ignore unknown keys):

| Key | Meaning |
|---|---|
| `build` | pump's `git describe` |
| `ip`, `mac` | board addresses |
| `link` | `up` / `down`; `speed` 10/100/1000; `duplex` full/half |
| `uptime_s` | seconds since pump started |
| `rx_frames`, `tx_frames` | GEM frame counts (software) |
| `streaming` | 0 idle, 1 streaming, 2 waiting for the destination's ARP reply |
| `dst`, `len`, `seq`, `bytes`, `mbps` | while streaming: destination, datagram size, next sequence number, UDP payload bytes sent, average payload rate |
| `last_mbps` | while idle: the average payload rate of the last stream |

## Test stream (until Phase 5)

Each datagram's UDP payload (default 1472 bytes) is a 16-byte header built by the CPU, then
bytes the GEM reads straight from a 1 MB pattern area in DDR (zero-copy scatter-gather):

| Offset | Size | Field (big-endian) |
|---|---|---|
| 0 | 4 | magic `PMP1` (0x504D5031) |
| 4 | 4 | sequence number, from 0 for each stream |
| 8 | 4 | offset of the following bytes in the pattern area |
| 12 | 4 | board time in microseconds (low 32 bits) |
| 16 | len - 16 | pattern bytes `[offset, offset + len - 16)` |

Pattern: little-endian 32-bit words, word *i* = *i* × 0x9E3779B1 mod 2³². Offsets advance by
the payload length rounded up to 4 and wrap inside the 1 MB area. A receiver detects loss and
reordering from the sequence numbers and checks every payload byte from the offset
(`tools/udprecv.py`). The UDP checksum is inserted by the GEM's TX checksum offload (or is 0,
"no checksum", with `csum off` on the UART).
