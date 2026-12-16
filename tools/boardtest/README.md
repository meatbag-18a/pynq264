# Mode A board test (host)

Loads the mode A bitstream and the bare-metal pump onto the PYNQ-Z1 over JTAG, waits for the
board on Ethernet, records mode A (H.264 + audio from HDMI IN) with `mirrorctl`, checks it, and
collects the results. Run it on the host the board is plugged into (micro-USB: JTAG + UART;
RJ45 straight to this host).

**Before you start**
- Board in **JTAG boot mode** (JP4), powered, HDMI IN from a source playing video, HDMI OUT to
  a display (the passthrough runs as soon as the bitstream is loaded).
- On this host: `openocd`, `ffmpeg`/`ffprobe`, (openFPGALoader and its libraries are bundled in bin/, lib/), `python3`, `sudo` (for JTAG and
  the UART).
- The board is **192.168.2.254/24** (compiled into pump, PLAN.md). This host stays at
  192.168.2.100 on the board's port; nothing on it is changed.
- The stream comes in as UDP to port 5004 from 192.168.2.254: allow it through the firewall
  (e.g. `sudo nft add rule inet filter input ip saddr 192.168.2.254 udp dport 5004 accept`),
  and for higher rates raise `net.core.rmem_max` (mirrorctl/README.md "Network setup").

```bash
sha256sum -c bt34.tgz.sha256 && tar xzf bt34.tgz && cd bt34
./run.sh          # 60 s, 1080p60 (frames=all), 100 Mb/s; --seconds S --bitrate R --frames half|all --qp-min N --in-range auto|full|limited
./run.sh --pattern --seconds 20   # colour check: shows tools/pattern.png full screen on this host, checks the codes
                                  # (from a terminal on that desktop; --screen N if the board is display N)
```

Results: `out/` (run.log, uart.log, status and HDMI status words before/after, record.log,
check.txt, ffprobe.txt, three frames as PNG, a 10 s clip) and `results-bt34.tgz` (all of out/
except the full recording, which stays in out/rec.mkv and out/rec.ts). Bring back
`results-bt34.tgz`.

FCLK0 runs at 76.92 MHz (IO PLL / 13): the pump sets it at boot (cp29 E5 routed aclk at 83.02 MHz).
To go back to a PL-only bitstream afterwards (e.g. the known-good passthrough), power-cycle the
board first: loading a PL-only bitstream over a live PS7 design wedges CPU debug.
