#!/usr/bin/env python3
"""A stand-in for the board that streams a given MPEG-TS file (stdlib only).

  fakeboard.py SRC.ts --ctrl-port 15200 [--mbps 20] [--skip-packets N]
                      [--drop-dgrams 5,9] [--drop-ts-packet K] [--status 'aud_hz=48000']

Answers the control requests of docs/protocol.md (status, set, start [port] [format],
keepalive, stop, nack) on 127.0.0.1, and on `start` sends SRC.ts to the requester as `ts`
(7 TS packets per datagram) or `rtx` (16-byte PMTS header + 7 packets; NACKed datagrams are
re-sent with the retransmission flag), paced at --mbps. At the end of the file it stops
sending (mirrorctl ends on --idle) and exits once `stop` arrives (or after --linger s).

Faults, to show that the checks catch them:
  --skip-packets N     start at TS packet N (e.g. mid-GOP: mirrorctl must start at an IDR)
  --drop-dgrams LIST   drop these datagrams' first sends (rtx: recovered by NACK; ts: lost)
  --drop-ts-packet K   remove TS packet K of the file from the stream (a CC error, a broken
                       PES: the recording can't be bit-exact)
"""
import argparse
import socket
import struct
import threading
import time

PKT = 188
NULL = b"\x47\x1f\xff\x10" + b"\xff" * 184


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("ts")
    ap.add_argument("--ctrl-port", type=int, required=True)
    ap.add_argument("--mbps", type=float, default=20.0)
    ap.add_argument("--skip-packets", type=int, default=0)
    ap.add_argument("--drop-dgrams", default="")
    ap.add_argument("--drop-ts-packet", type=int, default=-1)
    ap.add_argument("--status", default="aud_hz=48000", help="extra status key=value words")
    ap.add_argument("--linger", type=float, default=60.0)
    a = ap.parse_args()

    data = open(a.ts, "rb").read()
    pkts = [data[i:i + PKT] for i in range(0, len(data) - PKT + 1, PKT)]
    if a.drop_ts_packet >= 0:
        del pkts[a.drop_ts_packet]
    pkts = pkts[a.skip_packets:]
    while len(pkts) % 7:
        pkts.append(NULL)
    dgrams = [b"".join(pkts[i:i + 7]) for i in range(0, len(pkts), 7)]
    drop = {int(x) for x in a.drop_dgrams.split(",") if x}

    ctl = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    ctl.bind(("127.0.0.1", a.ctrl_port))
    data_sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    data_sock.bind(("127.0.0.1", 0))
    st = {"port": 5004, "format": "ts", "streaming": 0, "dst": None, "sent": 0, "resent": 0,
          "dropped": 0, "stop": False}
    lock = threading.Lock()
    queue = []  # rtx re-sends
    sid = 0x1234ABCD

    def frame(seq, retx):
        if st["format"] != "rtx":
            return dgrams[seq]
        return struct.pack(">4sBBHII", b"PMTS", 1, 1 if retx else 0, 16, seq, sid) + dgrams[seq]

    def sender():
        t0 = time.monotonic()
        per = len(dgrams[0]) * 8 / (a.mbps * 1e6)
        seq = 0
        while not st["stop"]:
            with lock:
                q = queue[:]
                queue.clear()
            for s in q:
                data_sock.sendto(frame(s, True), st["dst"])
                st["resent"] += 1
            if seq < len(dgrams):
                due = t0 + seq * per
                now = time.monotonic()
                if now < due:
                    time.sleep(min(due - now, 0.002))
                    continue
                if seq in drop:
                    st["dropped"] += 1
                else:
                    data_sock.sendto(frame(seq, False), st["dst"])
                st["sent"] += 1
                seq += 1
            else:
                time.sleep(0.002)

    th = None
    t_end = None
    t_give_up = time.monotonic() + a.linger
    ctl.settimeout(0.2)
    while True:
        now = time.monotonic()
        if (t_end is not None and now > t_end) or now > t_give_up:
            break
        try:
            msg, src = ctl.recvfrom(2048)
        except socket.timeout:
            continue
        w = msg.decode("ascii", "replace").split()
        if not w:
            continue
        cmd = w[0]
        if cmd == "status":
            r = "ok status streaming=%d port=%d format=%s source=pl %s" % (
                st["streaming"], st["port"], st["format"], a.status)
        elif cmd == "set":
            for kv in w[1:]:
                k, _, v = kv.partition("=")
                if k == "port":
                    st["port"] = int(v)
                elif k == "format":
                    st["format"] = v
            r = "ok set port=%d format=%s" % (st["port"], st["format"])
        elif cmd == "start":
            for x in w[1:]:
                if x.isdigit():
                    st["port"] = int(x)
                else:
                    st["format"] = x
            st["dst"] = (src[0], st["port"])
            st["streaming"] = 1
            if th is None:
                th = threading.Thread(target=sender, daemon=True)
                th.start()
            r = "ok start %s:%d %s" % (src[0], st["port"], st["format"])
        elif cmd == "keepalive":
            r = "ok keepalive" if st["streaming"] else "err idle"
        elif cmd == "stop":
            r = "ok stop" if st["streaming"] else "ok stop idle"
            st["streaming"] = 0
            st["stop"] = True
            t_end = time.monotonic() + 0.3
        elif cmd == "nack":
            n = [int(x) for x in w[1:]]
            if len(n) == 1:
                n.append(1)
            q = []
            for f, c in zip(n[0::2], n[1::2]):
                q.extend(s for s in range(f, f + c) if s < st["sent"])
            with lock:
                queue.extend(q)
            r = "ok nack queued=%d expired=0" % len(q)
        else:
            r = "err unknown-command"
        ctl.sendto(r.encode(), src)
    print("fakeboard: %d datagrams of %d sent, %d dropped on purpose, %d re-sent" % (
        st["sent"], len(dgrams), st["dropped"], st["resent"]))


if __name__ == "__main__":
    main()
