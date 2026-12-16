#!/usr/bin/env python3
"""Control client for sw/pump's UDP control port (stdlib only; docs/protocol.md).

  pumpctl.py [--board 192.168.2.254] [--ctrl-port 5000] status
  pumpctl.py set key=value ...        settings for the next start (port, format, source,
                                      ts_rate, rtx_mbps, delay_ms, synth_fs; mode A: mode,
                                      bitrate, rc, qp_min, qp_max, idr, range)
  pumpctl.py start [--port 5004] [--format ts|rtx|test]
                                      start, then send a keepalive every second until Ctrl-C,
                                      then stop (receive with udprecv.py meanwhile)
  pumpctl.py stop
  pumpctl.py keepalive
  pumpctl.py send 'TEXT'              any command, prints the reply
  pumpctl.py run [--port 5004] [--seconds 10] [--format test] [--no-verify]
                                      start + receive + measure (udprecv.py) + stop
  pumpctl.py run --format ts|rtx --out rec.ts [--seconds 10] [--drop 0.01] [--set k=v ...]
                                      record the MPEG-TS stream to a file (rtx: with NACKs;
                                      --drop: lose datagrams on purpose to exercise rtx)

The board streams to the IP address this PC sends `start` from, at --port. It stops when it
hears nothing from that address for 5 s, so `start` and `run` keep it alive.
"""
import argparse
import os
import socket
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import udprecv  # noqa: E402

BOARD = "192.168.2.254"
CTRL_PORT = 5000
KEEPALIVE_S = 1.0


class Ctl:
    def __init__(self, board, port=CTRL_PORT, timeout=1.0, retries=3):
        self.addr = (board, port)
        self.timeout = timeout
        self.retries = retries
        self.s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.s.settimeout(timeout)

    def request(self, text):
        drain(self, quiet=True)          # stale keepalive replies
        for _ in range(self.retries):
            self.s.sendto(text.encode(), self.addr)
            try:
                while True:
                    data, src = self.s.recvfrom(2048)
                    if src[0] != self.addr[0]:
                        continue
                    if data.startswith(b"ok keepalive") and not text.startswith("keepalive"):
                        continue                    # a late reply to an earlier keepalive
                    return data.decode(errors="replace")
            except socket.timeout:
                continue
        raise TimeoutError("no reply from %s:%d to %r" % (self.addr + (text,)))

    def send_only(self, text):
        self.s.sendto(text.encode(), self.addr)


def drain(ctl, quiet=False):
    """Read keepalive replies without waiting; print any error."""
    ctl.s.setblocking(False)
    try:
        while True:
            data, _ = ctl.s.recvfrom(2048)
            if not quiet and not data.startswith(b"ok"):
                print("board:", data.decode(errors="replace"))
    except (BlockingIOError, OSError):
        pass
    finally:
        ctl.s.settimeout(ctl.timeout)


def run_ts(ctl, a):
    if a.set:
        rep = ctl.request("set " + " ".join(a.set))
        print(rep)
        if not rep.startswith("ok"):
            return 1
    sock = udprecv.open_socket(a.port)
    print("receiving on port %d, SO_RCVBUF %d bytes" % (
        a.port, sock.getsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF)))
    r = udprecv.TsReceiver(sock, a.out, a.format, board=ctl.addr[0], ctrl_port=ctl.addr[1],
                           drop=a.drop)
    rep = ctl.request("start %d %s" % (a.port, a.format))
    print(rep)
    if not rep.startswith("ok"):
        return 1

    def tick():
        ctl.send_only("keepalive")
        drain(ctl)
    r.run(seconds=a.seconds, idle=3.0, tick=tick, tick_every=KEEPALIVE_S)
    print(ctl.request("stop"))
    r.close()
    print(r.summary())
    print(ctl.request("status"))
    if a.out:
        print("wrote %s" % a.out)
    ok = r.received and not r.ts_bad and (a.format != "rtx" or (not r.unrecovered and r.done()))
    return 0 if ok else 1


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--board", default=BOARD)
    ap.add_argument("--ctrl-port", type=int, default=CTRL_PORT)
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("status")
    p = sub.add_parser("set")
    p.add_argument("pairs", nargs="+")
    p = sub.add_parser("start")
    p.add_argument("--port", type=int, default=5004)
    p.add_argument("--format", choices=("ts", "rtx", "test"))
    sub.add_parser("stop")
    sub.add_parser("keepalive")
    p = sub.add_parser("send")
    p.add_argument("text")
    p = sub.add_parser("run")
    p.add_argument("--port", type=int, default=5004)
    p.add_argument("--seconds", type=float, default=10.0)
    p.add_argument("--no-verify", action="store_true")
    p.add_argument("--format", choices=("ts", "rtx", "test"), default="test")
    p.add_argument("--out", help="TS file (ts/rtx)")
    p.add_argument("--drop", type=float, default=0.0)
    p.add_argument("--set", nargs="*", default=[], help="key=value settings sent before start")
    a = ap.parse_args()

    ctl = Ctl(a.board, a.ctrl_port)
    try:
        if a.cmd in ("status", "stop", "keepalive"):
            print(ctl.request(a.cmd))
        elif a.cmd == "send":
            print(ctl.request(a.text))
        elif a.cmd == "set":
            print(ctl.request("set " + " ".join(a.pairs)))
        elif a.cmd == "start":
            print(ctl.request("start %d%s" % (a.port, " " + a.format if a.format else "")))
            print("sending keepalives every %.0f s; Ctrl-C stops the stream" % KEEPALIVE_S)
            try:
                while True:
                    time.sleep(KEEPALIVE_S)
                    ctl.send_only("keepalive")
                    drain(ctl)
            except KeyboardInterrupt:
                pass
            print(ctl.request("stop"))
        elif a.cmd == "run" and a.format != "test":
            return run_ts(ctl, a)
        elif a.cmd == "run":
            sock = udprecv.open_socket(a.port)
            print("receiving on port %d, SO_RCVBUF %d bytes" % (
                a.port, sock.getsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF)))
            rep = ctl.request("start %d" % a.port)
            print(rep)
            if not rep.startswith("ok"):
                return 1
            r = udprecv.Receiver(sock, verify=not a.no_verify)

            def tick():
                ctl.send_only("keepalive")
                drain(ctl)
            r.run(seconds=a.seconds, idle=3.0, tick=tick, tick_every=KEEPALIVE_S)
            print(ctl.request("stop"))
            print(r.summary())
            print(ctl.request("status"))
            return 0 if r.received and not (r.bad_payload or r.bad_magic) else 1
    except TimeoutError as e:
        print(e, file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
