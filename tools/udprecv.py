#!/usr/bin/env python3
"""Receive sw/pump's UDP streams (stdlib only): the Phase 0 test stream (--format test, the
default) or the MPEG-TS stream (--format ts / rtx, docs/protocol.md), written to a file.

MPEG-TS formats:
  ts   plain MPEG-TS, 7 x 188-byte packets per datagram, no retransmission. Written as it
       arrives; loss shows as continuity-counter errors.
  rtx  a 16-byte header ('PMTS', version, flags, header length, sequence number, stream id)
       before the TS packets. Missing sequence numbers are NACKed to the board's control
       port (`nack first count ...`), re-NACKed every --retry-ms until --give-up-ms; the
       TS is written in sequence order, so the file is exactly what the board sent.
  --drop P drops that fraction of received datagrams on purpose (tests rtx on a clean link).

  udprecv.py --format rtx --out rec.ts [--board 192.168.2.254] [--seconds N] [--drop 0.01]

Test stream (Phase 0):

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
import random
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


RTX_MAGIC = 0x504D5453
RTX_HDR = struct.Struct("!IBBHII")
TS_PKT = 188
CTRL_PORT = 5000


def nack_ranges(seqs, max_ranges=16):
    """sorted sequence numbers -> nack request strings (<= max_ranges ranges each)"""
    ranges = []
    for s in seqs:
        if ranges and ranges[-1][0] + ranges[-1][1] == s:
            ranges[-1][1] += 1
        else:
            ranges.append([s, 1])
    out = []
    for i in range(0, len(ranges), max_ranges):
        out.append("nack " + " ".join("%d %d" % (f, c) for f, c in ranges[i:i + max_ranges]))
    return out


class TsReceiver:
    """MPEG-TS stream receiver for formats ts and rtx (see the module docstring)."""

    def __init__(self, sock, out_path, fmt="rtx", board=None, ctrl_port=CTRL_PORT,
                 retry_ms=40.0, give_up_ms=1500.0, drop=0.0, seed=1, out=sys.stdout):
        self.sock = sock
        self.fmt = fmt
        self.f = open(out_path, "wb") if out_path else None
        self.out = out
        self.retry = retry_ms / 1000.0
        self.give_up = give_up_ms / 1000.0
        self.drop = drop
        self.rng = random.Random(seed)
        self.ctl = None
        if fmt == "rtx":
            if not board:
                raise ValueError("rtx needs the board address for NACKs")
            self.ctl = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            self.ctl.setblocking(False)
            self.ctl_addr = (board, ctrl_port)
        self.buf = bytearray(65536)
        self.stream_id = None
        self.first_seq = 0
        self.next_seq = None        # next sequence number to write
        self.max_seq = None
        self.pending = {}           # seq -> payload, received ahead of next_seq
        self.missing = {}           # seq -> [t_detected, t_last_nack, nacks]
        self.cutoff = None          # after stop_at(): ignore seq > cutoff
        self.received = 0           # datagrams accepted (first sends)
        self.retx_rx = 0            # retransmitted datagrams received
        self.recovered = 0
        self.unrecovered = 0
        self.dups = 0
        self.dropped = 0            # by --drop
        self.bad = 0
        self.nack_reqs = 0
        self.nack_dgrams = 0
        self.nack_err = []
        self.max_recovery = 0.0
        self.bytes = 0              # TS bytes written
        self.wire_bytes = 0
        self.cc = {}
        self.cc_errors = 0
        self.ts_bad = 0
        self.t_first = self.t_last = None
        self.src = None

    # -- TS output --
    def write_ts(self, payload):
        if len(payload) % TS_PKT:
            self.ts_bad += 1
            return
        for i in range(0, len(payload), TS_PKT):
            p = payload[i:i + TS_PKT]
            if p[0] != 0x47:
                self.ts_bad += 1
                continue
            pid = ((p[1] & 0x1F) << 8) | p[2]
            if pid == 0x1FFF:
                continue
            cc = p[3] & 15
            if pid in self.cc:
                want = (self.cc[pid] + 1) & 15 if p[3] & 0x10 else self.cc[pid]
                if cc != want:
                    self.cc_errors += 1
            self.cc[pid] = cc
        if self.f:
            self.f.write(payload)
        self.bytes += len(payload)

    # -- rtx --
    def nack(self, seqs, now):
        for req in nack_ranges(sorted(seqs)):
            self.ctl.sendto(req.encode(), self.ctl_addr)
            self.nack_reqs += 1
        for s in seqs:
            m = self.missing[s]
            m[1] = now
            m[2] += 1
        self.nack_dgrams += len(seqs)

    def flush(self, now):
        while True:
            s = self.next_seq
            if s in self.pending:
                self.write_ts(self.pending.pop(s))
            elif s in self.missing and now - self.missing[s][0] >= self.give_up:
                del self.missing[s]
                self.unrecovered += 1
            else:
                return
            self.next_seq = (s + 1) & 0xFFFFFFFF

    def rtx_datagram(self, n, now):
        b = self.buf
        if n < RTX_HDR.size:
            self.bad += 1
            return
        magic, ver, flags, hlen, seq, sid = RTX_HDR.unpack_from(b, 0)
        if magic != RTX_MAGIC or ver != 1 or hlen < 16 or hlen > n:
            self.bad += 1
            return
        if self.stream_id is None:
            self.stream_id = sid
            # every stream starts at 0: if the first few datagrams were lost, NACK them too
            self.first_seq = 0 if seq < 64 else seq
            self.next_seq = self.first_seq
            self.max_seq = (self.first_seq - 1) & 0xFFFFFFFF
        elif sid != self.stream_id:
            self.bad += 1                       # an older stream's late datagram
            return
        if flags & 1:
            self.retx_rx += 1
        if self.cutoff is not None and ((seq - self.cutoff) & 0xFFFFFFFF) < 0x80000000 \
                and seq != self.cutoff:
            return
        d = (seq - self.next_seq) & 0xFFFFFFFF
        if d >= 0x80000000 or seq in self.pending:
            self.dups += 1                      # already written or given up, or a duplicate
            return
        payload = bytes(b[hlen:n])
        if seq in self.missing:
            t0 = self.missing.pop(seq)[0]
            self.recovered += 1
            self.max_recovery = max(self.max_recovery, now - t0)
        elif not flags & 1:
            self.received += 1
        gap = (seq - self.max_seq) & 0xFFFFFFFF
        if 1 < gap < 0x80000000:
            new = [(self.max_seq + i) & 0xFFFFFFFF for i in range(1, gap)]
            for s in new:
                self.missing[s] = [now, 0.0, 0]
            self.nack(new, now)
        if gap < 0x80000000:
            self.max_seq = seq
        self.pending[seq] = payload
        self.flush(now)

    def tick(self, now):
        """re-NACK, give up, drain control replies"""
        if self.ctl is None:
            return
        try:
            while True:
                data, _ = self.ctl.recvfrom(2048)
                if not data.startswith(b"ok") and len(self.nack_err) < 5:
                    self.nack_err.append(data.decode(errors="replace"))
        except (BlockingIOError, OSError):
            pass
        again = [s for s, m in self.missing.items()
                 if now - m[1] >= self.retry and now - m[0] < self.give_up]
        if again:
            self.nack(again, now)
        if self.next_seq is not None:
            self.flush(now)

    def handle(self, n, addr, now):
        if self.drop and self.rng.random() < self.drop:
            self.dropped += 1
            return
        if self.t_first is None:
            self.t_first = now
            self.src = addr
        self.t_last = now
        self.wire_bytes += n
        if self.fmt == "rtx":
            self.rtx_datagram(n, now)
        else:
            self.received += 1
            self.write_ts(bytes(self.buf[:n]))

    def stop_at(self):
        """No more new data: keep only up to the highest sequence number seen."""
        self.cutoff = self.max_seq

    def done(self):
        return not self.missing and not self.pending

    def close(self):
        if self.f:
            self.f.close()
            self.f = None

    def summary(self):
        dt = (self.t_last - self.t_first) if self.t_first is not None else 0
        mbps = self.wire_bytes * 8 / dt / 1e6 if dt > 0 else 0
        s = "%s: %d datagrams, %d TS bytes written in %.2f s (%.2f Mb/s UDP payload), " \
            "CC errors %d, bad TS %d" % (self.fmt, self.received, self.bytes, dt, mbps,
                                          self.cc_errors, self.ts_bad)
        if self.fmt == "rtx":
            exp = ((self.next_seq - self.first_seq) & 0xFFFFFFFF) if self.next_seq \
                is not None else 0
            s += "; rtx: dropped here %d, retransmissions received %d, recovered %d, " \
                 "UNRECOVERED %d, duplicates %d, NACK requests %d (%d datagrams), " \
                 "max recovery %.0f ms, still missing %d, bad %d%s" % (
                     self.dropped, self.retx_rx, self.recovered, self.unrecovered, self.dups,
                     self.nack_reqs, self.nack_dgrams, self.max_recovery * 1000,
                     len(self.missing), self.bad,
                     "; board said: " + " | ".join(self.nack_err) if self.nack_err else "")
            s += "; delivered %d of %d datagrams (%.4f %%)" % (
                exp - self.unrecovered, exp, 100.0 * (exp - self.unrecovered) / exp if exp else 0)
        elif self.drop:
            s += "; dropped here %d" % self.dropped
        return s

    def run(self, seconds=None, idle=3.0, tick=None, tick_every=1.0, drain_s=None):
        """Receive until `seconds` after the first datagram, `idle` s without one, or
        Ctrl-C; tick() every tick_every s (keepalives). rtx: then keep receiving (up to
        drain_s, default give-up + 0.5 s) until everything up to the last sequence number
        seen is recovered or given up."""
        sock = self.sock
        sock.settimeout(0.01)
        t0 = time.monotonic()
        last_rep = last_tick = last_rtx = t0
        rep_bytes = 0
        stopping = None
        if drain_s is None:
            drain_s = self.give_up + 0.5
        try:
            while True:
                try:
                    n, addr = sock.recvfrom_into(self.buf)
                    now = time.monotonic()
                    self.handle(n, addr, now)
                except socket.timeout:
                    now = time.monotonic()
                if now - last_rtx >= 0.005:
                    last_rtx = now
                    self.tick(now)
                if tick and now - last_tick >= tick_every:
                    last_tick = now
                    tick()
                if now - last_rep >= 1.0:
                    if self.t_first is not None:
                        print("%6.1f s  %6.2f Mb/s  %7d dgrams  retx %d  missing %d  unrecovered %d"
                              "  CC err %d" % (now - self.t_first,
                                               (self.wire_bytes - rep_bytes) * 8 / (now - last_rep) / 1e6,
                                               self.received, self.retx_rx, len(self.missing),
                                               self.unrecovered, self.cc_errors),
                              file=self.out, flush=True)
                    else:
                        print("waiting for datagrams ...", file=self.out, flush=True)
                    last_rep = now
                    rep_bytes = self.wire_bytes
                if self.t_first is None:
                    continue
                if stopping is None:
                    if (seconds and now - self.t_first >= seconds) or \
                            (idle and now - self.t_last >= idle):
                        if self.fmt != "rtx":
                            break
                        self.stop_at()
                        stopping = now
                elif self.done() or now - stopping >= drain_s:
                    break
        except KeyboardInterrupt:
            pass
        return self


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--port", type=int, default=5004)
    ap.add_argument("--bind", default="0.0.0.0")
    ap.add_argument("--format", choices=("test", "ts", "rtx"), default="test")
    ap.add_argument("--out", help="TS file to write (ts/rtx)")
    ap.add_argument("--board", default="192.168.2.254", help="NACK destination (rtx)")
    ap.add_argument("--ctrl-port", type=int, default=CTRL_PORT)
    ap.add_argument("--drop", type=float, default=0.0,
                    help="drop this fraction of received datagrams (ts/rtx)")
    ap.add_argument("--retry-ms", type=float, default=40.0)
    ap.add_argument("--give-up-ms", type=float, default=1500.0)
    ap.add_argument("--seconds", type=float, default=None,
                    help="stop this long after the first datagram")
    ap.add_argument("--idle", type=float, default=3.0,
                    help="stop after this many seconds without data (once started)")
    ap.add_argument("--no-verify", action="store_true", help="don't check payload bytes (test)")
    a = ap.parse_args()
    sock = open_socket(a.port, a.bind)
    print("listening on %s:%d, SO_RCVBUF %d bytes" % (
        a.bind, a.port, sock.getsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF)))
    if a.format == "test":
        r = Receiver(sock, verify=not a.no_verify).run(seconds=a.seconds, idle=a.idle)
        print(r.summary())
        return 0 if r.received and not (r.bad_payload or r.bad_magic) else 1
    r = TsReceiver(sock, a.out, a.format, board=a.board, ctrl_port=a.ctrl_port,
                   retry_ms=a.retry_ms, give_up_ms=a.give_up_ms, drop=a.drop)
    r.run(seconds=a.seconds, idle=a.idle)
    r.close()
    print(r.summary())
    return 0 if r.received and not r.unrecovered else 1


if __name__ == "__main__":
    sys.exit(main())
