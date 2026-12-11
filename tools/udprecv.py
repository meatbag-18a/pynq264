#!/usr/bin/env python3
"""Receive sw/pump's UDP test stream and measure throughput and loss (stdlib only).

The board sends datagrams whose payload starts with a 16-byte test header (big-endian magic
'PMP1', sequence number, offset into the board's 1 MB DDR pattern area, board microseconds),
followed by pattern bytes from that offset (docs/protocol.md, "Test stream"). This checks the
sequence numbers (lost, late/reordered, duplicate) and, by default, every payload byte against
the pattern, then prints Mb/s of UDP payload once a second and a summary at the end.

  udprecv.py [--port 5004] [--seconds N] [--idle 3] [--no-verify]

Start the stream with the board's UART command `tput <this PC's IP> 5004 10`, or use
pumpctl.py run (control port). Loss reported here can be the PC's own: compare with
`netstat -su` ("receive buffer errors") and raise net.core.rmem_max if the socket buffer is
small (the effective size is printed).
"""
import argparse
import socket
import struct
import sys
import time

MAGIC = 0x504D5031
HDR = struct.Struct("!IIII")
PATTERN_BYTES = 1 << 20


def make_pattern():
    n = PATTERN_BYTES // 4
    return struct.pack("<%dI" % n, *[(i * 0x9E3779B1) & 0xFFFFFFFF for i in range(n)])


def open_socket(port, bind="0.0.0.0", rcvbuf=32 << 20):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, rcvbuf)
    except OSError:
        pass
    s.bind((bind, port))
    return s


class Receiver:
    def __init__(self, sock, verify=True, out=sys.stdout):
        self.sock = sock
        self.verify = verify
        self.out = out
        self.pattern = make_pattern() if verify else None
        self.buf = bytearray(65536)
        self.reset()

    def reset(self):
        self.first_seq = None
        self.max_seq = None
        self.received = 0
        self.bytes = 0
        self.late = 0
        self.dups = 0
        self.bad_magic = 0
        self.bad_payload = 0
        self.sizes = set()
        self.src = None
        self.t_first = None
        self.t_last = None
        self.seen = bytearray(1 << 16)   # duplicate detector over a sliding window

    def handle(self, n, addr, now):
        b = self.buf
        if n < 16:
            self.bad_magic += 1
            return
        magic, seq, off, _t = HDR.unpack_from(b, 0)
        if magic != MAGIC:
            self.bad_magic += 1
            return
        if self.t_first is None:
            self.t_first = now
            self.first_seq = seq
            self.max_seq = seq
            self.src = addr
        self.t_last = now
        self.received += 1
        self.bytes += n
        self.sizes.add(n)
        d = (seq - self.max_seq) & 0xFFFFFFFF
        if d < 0x80000000:
            if d > 1:                       # gap: clear the window slots we skipped
                for s in range(self.max_seq + 1, self.max_seq + min(d, 1 << 16)):
                    self.seen[s & 0xFFFF] = 0
            self.max_seq = seq
            self.seen[seq & 0xFFFF] = 1
        else:
            if self.seen[seq & 0xFFFF]:
                self.dups += 1
                self.received -= 1
            else:
                self.late += 1
                self.seen[seq & 0xFFFF] = 1
        if self.verify:
            plen = n - 16
            if off + plen > PATTERN_BYTES or b[16:n] != self.pattern[off:off + plen]:
                self.bad_payload += 1

    def expected(self):
        if self.first_seq is None:
            return 0
        return ((self.max_seq - self.first_seq) & 0xFFFFFFFF) + 1

    def lost(self):
        return max(0, self.expected() - self.received)

    def summary(self):
        dt = (self.t_last - self.t_first) if self.t_first is not None else 0
        mbps = self.bytes * 8 / dt / 1e6 if dt > 0 else 0
        exp = self.expected()
        lossp = 100.0 * self.lost() / exp if exp else 0
        return ("received %d datagrams, %d payload bytes in %.3f s = %.1f Mb/s UDP payload; "
                "expected %d, lost %d (%.4f %%), late %d, duplicate %d, bad magic %d, "
                "bad payload %d%s; sizes %s; from %s" % (
                    self.received, self.bytes, dt, mbps, exp, self.lost(), lossp, self.late,
                    self.dups, self.bad_magic, self.bad_payload,
                    "" if self.verify else " (not checked)",
                    sorted(self.sizes) if self.sizes else "-",
                    "%s:%d" % self.src if self.src else "-"))

    def run(self, seconds=None, idle=3.0, tick=None, tick_every=1.0):
        """Receive until `seconds` after the first datagram, `idle` seconds without one (once
        started), or Ctrl-C. tick() is called every tick_every seconds (keepalives)."""
        sock = self.sock
        sock.settimeout(0.2)
        t0 = time.monotonic()
        last_rep = t0
        last_tick = t0
        rep_bytes = rep_recv = 0
        rep_lost = 0
        try:
            while True:
                try:
                    n, addr = sock.recvfrom_into(self.buf)
                    now = time.monotonic()
                    self.handle(n, addr, now)
                except socket.timeout:
                    now = time.monotonic()
                if tick and now - last_tick >= tick_every:
                    last_tick = now
                    tick()
                if now - last_rep >= 1.0:
                    dt = now - last_rep
                    lost = self.lost()
                    if self.t_first is not None:
                        print("%6.1f s  %7.1f Mb/s  %7d dgram/s  lost %d  late %d  bad %d" % (
                            now - self.t_first, (self.bytes - rep_bytes) * 8 / dt / 1e6,
                            (self.received - rep_recv) / dt, lost - rep_lost, self.late,
                            self.bad_payload + self.bad_magic), file=self.out, flush=True)
                    else:
                        print("waiting for datagrams ...", file=self.out, flush=True)
                    last_rep = now
                    rep_bytes, rep_recv, rep_lost = self.bytes, self.received, lost
                if self.t_first is not None:
                    if seconds and now - self.t_first >= seconds:
                        break
                    if idle and now - self.t_last >= idle:
                        break
        except KeyboardInterrupt:
            pass
        return self


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--port", type=int, default=5004)
    ap.add_argument("--bind", default="0.0.0.0")
    ap.add_argument("--seconds", type=float, default=None,
                    help="stop this long after the first datagram")
    ap.add_argument("--idle", type=float, default=3.0,
                    help="stop after this many seconds without data (once started)")
    ap.add_argument("--no-verify", action="store_true", help="don't check payload bytes")
    a = ap.parse_args()
    sock = open_socket(a.port, a.bind)
    print("listening on %s:%d, SO_RCVBUF %d bytes" % (
        a.bind, a.port, sock.getsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF)))
    r = Receiver(sock, verify=not a.no_verify).run(seconds=a.seconds, idle=a.idle)
    print(r.summary())
    return 0 if r.received and not (r.bad_payload or r.bad_magic) else 1


if __name__ == "__main__":
    sys.exit(main())
