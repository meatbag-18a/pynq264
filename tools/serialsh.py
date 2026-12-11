#!/usr/bin/env python3
"""Drive a shell on the PYNQ-Z1 serial console (stdlib only: termios, no pyserial).

The board's micro-USB carries an FT2232H: channel A is JTAG, channel B the PS UART0 console,
which shows up here as /dev/ttyUSB1 (115200 8N1). These commands assume a shell is already
logged in on that console. The agent never logs in or types passwords: the user does that
(and `sudo -i` if root is needed) before handing over.

  serialsh.py [-d DEV] watch [SECONDS]          print console output (boot log, U-Boot, ...)
  serialsh.py [-d DEV] run 'CMD' [--timeout S]  run CMD, print its output, exit with its status
  serialsh.py [-d DEV] push LOCAL REMOTE        copy a file to the board (gzip + base64 over
                                                the console; checked with sha256sum)
  serialsh.py [-d DEV] pull REMOTE LOCAL        copy a file back (same encoding, checked)

A 4 MB bitstream compresses to a few hundred kB, about a minute at 115200 baud.
"""
import argparse
import base64
import gzip
import hashlib
import os
import re
import select
import sys
import termios
import time
import uuid

BAUD = termios.B115200


def open_serial(dev):
    fd = os.open(dev, os.O_RDWR | os.O_NOCTTY | os.O_NONBLOCK)
    attrs = termios.tcgetattr(fd)
    attrs[0] = 0                                   # iflag: raw
    attrs[1] = 0                                   # oflag
    attrs[2] = termios.CS8 | termios.CREAD | termios.CLOCAL
    attrs[3] = 0                                   # lflag: no echo, non-canonical
    attrs[4] = attrs[5] = BAUD
    attrs[6][termios.VMIN] = 0
    attrs[6][termios.VTIME] = 0
    termios.tcsetattr(fd, termios.TCSANOW, attrs)
    termios.tcflush(fd, termios.TCIOFLUSH)
    return fd


class Console:
    def __init__(self, fd):
        self.fd = fd
        self.buf = b""

    def write(self, data):
        if isinstance(data, str):
            data = data.encode()
        while data:
            select.select([], [self.fd], [], 5)
            n = os.write(self.fd, data)
            data = data[n:]

    def read_some(self, timeout):
        r, _, _ = select.select([self.fd], [], [], timeout)
        if not r:
            return b""
        try:
            return os.read(self.fd, 65536)
        except (BlockingIOError, OSError):
            return b""

    def drain(self, quiet=0.2, limit=5.0):
        end = time.monotonic() + limit
        out = b""
        while time.monotonic() < end:
            chunk = self.read_some(quiet)
            if not chunk:
                break
            out += chunk
        return out

    def run(self, cmd, timeout=60.0):
        """Run cmd in the remote shell; return (status, output_text)."""
        tag = uuid.uuid4().hex[:8]
        begin, done = f"__AMB{tag}__", f"__AMD{tag}__"
        self.drain()
        # the marker goes on its own line: a heredoc terminator must be alone on its line
        self.write(f"echo {begin}; {cmd}\necho {done}$?\n")
        data = b""
        end = time.monotonic() + timeout
        pat = re.compile(rf"^{begin}\r?\n(.*?)^{done}(\d+)\r?$".encode(), re.S | re.M)
        while time.monotonic() < end:
            data += self.read_some(0.5)
            m = pat.search(data)
            if m:
                text = m.group(1).decode(errors="replace").replace("\r\n", "\n")
                # drop the console's echo of our marker line (prompt + "echo __AMD...")
                text = "".join(ln for ln in text.splitlines(keepends=True) if f"echo {done}" not in ln)
                return int(m.group(2)), text
        raise TimeoutError(f"no completion marker after {timeout} s; got:\n"
                           + data.decode(errors="replace")[-2000:])

    def push(self, local, remote, chunk_lines=48):
        raw = open(local, "rb").read()
        b64 = base64.encodebytes(gzip.compress(raw, 9)).decode().splitlines()
        tmp = remote + ".b64"
        status, out = self.run(f": > '{tmp}'")
        if status:
            raise RuntimeError(out)
        for i in range(0, len(b64), chunk_lines):
            block = "\n".join(b64[i:i + chunk_lines])
            status, out = self.run(f"cat >> '{tmp}' <<'__AMEOF__'\n{block}\n__AMEOF__", timeout=60)
            if status:
                raise RuntimeError(out)
            sys.stderr.write(f"\r{min(i + chunk_lines, len(b64))}/{len(b64)} lines")
        sys.stderr.write("\n")
        status, out = self.run(f"base64 -d '{tmp}' | gunzip > '{remote}' && rm -f '{tmp}' "
                               f"&& sha256sum '{remote}'", timeout=120)
        want = hashlib.sha256(raw).hexdigest()
        if status or want not in out:
            raise RuntimeError(f"push check failed (want {want}):\n{out}")
        return want

    def pull(self, remote, local):
        status, out = self.run(f"sha256sum '{remote}' && gzip -c '{remote}' | base64", timeout=600)
        if status:
            raise RuntimeError(out)
        lines = out.strip().splitlines()
        want = lines[0].split()[0]
        raw = gzip.decompress(base64.b64decode("".join(lines[1:])))
        if hashlib.sha256(raw).hexdigest() != want:
            raise RuntimeError("pull checksum mismatch")
        open(local, "wb").write(raw)
        return want


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("-d", "--dev", default="/dev/ttyUSB1")
    sub = ap.add_subparsers(dest="cmd", required=True)
    w = sub.add_parser("watch")
    w.add_argument("seconds", nargs="?", type=float, default=30)
    r = sub.add_parser("run")
    r.add_argument("command")
    r.add_argument("--timeout", type=float, default=60)
    p = sub.add_parser("push")
    p.add_argument("local")
    p.add_argument("remote")
    q = sub.add_parser("pull")
    q.add_argument("remote")
    q.add_argument("local")
    args = ap.parse_args()
    con = Console(open_serial(args.dev))
    if args.cmd == "watch":
        end = time.monotonic() + args.seconds
        while time.monotonic() < end:
            sys.stdout.write(con.read_some(0.5).decode(errors="replace"))
            sys.stdout.flush()
        return 0
    if args.cmd == "run":
        status, out = con.run(args.command, args.timeout)
        sys.stdout.write(out)
        return status
    if args.cmd == "push":
        print(con.push(args.local, args.remote))
        return 0
    if args.cmd == "pull":
        print(con.pull(args.remote, args.local))
        return 0


if __name__ == "__main__":
    sys.exit(main())
