# Phase 5: Capture plumbing and MPEG-TS

**Goal:** build the path from PL to network to PC that both capture modes
share:
- DDR ring buffers written by the PL;
- the bare-metal PS application muxing MPEG-TS;
- zero-copy UDP out of GEM0;
- the control port;
- `mirrorctl` v1.

It is proven end to end with audio only, before any video encoder exists.

**Depends on:** Phase 0 (bare-metal GEM/UDP) and Phase 4 (audio + PTS).
**Status:** not started.

## Steps
- [ ] PL: AXI writer → `S_AXI_HP0` → DDR ring buffers, plus an index FIFO
  (block address, length, PTS, flags) and an interrupt or poll interface
  for the PS.
- [ ] PS mux framework: descriptor rings for GEM0, building headers only.
  Payload is read by GEM DMA straight from the rings.
- [ ] MPEG-TS muxer:
  - PAT/PMT, PES, PCR derived from the 90 kHz PTS;
  - audio as SMPTE 302M LPCM;
  - null-packet padding (needed later for CBR).
- [ ] UDP control port 5000: `status`, `set`, `start` (stream to the
  requester's IP:port, default 5004), `stop`, keepalive/timeout.
- [x] Network defaults: 192.168.1.254/24; MAC = the board's factory MAC
  from the QSPI OTP (found on this board: 00:18:3e:…), else a fixed
  locally administered one (PLAN.md §13, 2026-12-11). Done in Phase 0's
  `sw/pump/mac.c`.
- [ ] `docs/protocol.md`: the control protocol (plus the mode B framing,
  to be filled in during Phase 8).
- [ ] `mirrorctl` v1 (Rust, built on the recording PC): `status`, `set`,
  `start`/`stop` with keepalive, and `record` driving ffmpeg (audio → FLAC
  in MKV).

## Loss protection (decided 2026-12-11: both formats)

Phase 0's UDP test lost 0.01 % of datagrams, all on the PC side (socket
buffer and NIC ring overruns while the receiver started up;
[00-results.md](00-results.md)). On a direct cable nothing else drops
packets, so most loss is avoidable by receiver tuning (big `SO_RCVBUF`
with `rmem_max` raised, a bigger NIC RX ring, a native receiver with
`recvmmsg` in mirrorctl). That reduces loss but cannot guarantee zero.

Low-overhead guarantee: **NACK-based retransmission from the DDR rings.**
- Each datagram carries a 32-bit sequence number (a small header before
  the 7 × 188-byte TS packets; mirrorctl strips it, so ffmpeg still sees
  plain MPEG-TS).
- The board keeps sent data in the capture rings for a window (DDR is
  plentiful: at 240 Mb/s, 1 s is 30 MB) and keeps a sequence → (address,
  length) index.
- mirrorctl NACKs missing ranges on UDP 5000; the board re-sends them
  zero-copy (a header + a descriptor pointing at the ring), as it does for
  first transmission. No overhead without loss; a lost NACK is re-sent.
- Bandwidth: mode A (≤ 240 Mb/s) leaves ~700 Mb/s for retransmission. Mode
  B (JPEG-LS) runs much closer to line rate, so the window and NACK
  handling must be sized for that.
- Alternative rejected for now: FEC (SMPTE 2022-1 row/column XOR), 10-20 %
  overhead and ARM CPU cost, and it only covers isolated losses.

**Decision (user, 2026-12-11, PLAN.md §13):** implement both, selected
per `start`: plain MPEG-TS over UDP (unchanged wire format, no
retransmission, for `ffmpeg udp://`/VLC) and the retransmission mode
above for `mirrorctl`. It is PS software only (header building and a
NACK handler in `sw/pump`), so there is no FPGA space trade-off; the DDR
window is shared with the capture rings. F2/F3 implement both and
document them in `docs/protocol.md`.

## Exit criteria
- `mirrorctl record` on the recording PC captures an audio-only MPEG-TS
  stream to MKV/FLAC, and the audio plays back intact (no dropouts,
  correct rate and channels). Bit-exactness against the source is **not**
  required on the board (user, 2026-12-11, PLAN.md §13); the mux is
  checked bit-exact in host tests.
- The stream starts and stops cleanly on request, and stops by itself when
  keepalives stop.
