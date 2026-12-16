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
**Status:** **exit met on the board** (2026-12-11): `mirrorctl record`
captured the NUC's real HDMI audio (44.1 kHz) through the capture top,
pump and GbE to MKV/FLAC, 100 % delivered with injected loss
([data/p5-exit/](data/p5-exit/README.txt), [05-results.md](05-results.md)).
Follow-ups: checker tolerances for real sources, a clean stop on a PES
boundary.

## Steps
- [x] PL: AXI writer → `S_AXI_HP0` → DDR ring buffers, plus an index FIFO
  (block address, length, PTS, flags) and an interrupt or poll interface
  for the PS. F1: `rtl/ps7/cap_audio.v`, contract in
  [docs/capture-interface.md](../capture-interface.md); HP0 and the engine
  (synthetic audio) proven on the board with `ps7_hp0_probe_top` (753 MB/s);
  capture top `hdmi_capture_top` built, its board run (`jtag/bringup.sh
  capture`) still to do.
- [ ] PS mux framework: descriptor rings for GEM0, building headers only.
  Payload is read by GEM DMA straight from the rings.
  *F2: the framework is in place (`tss.c`/`tsnet.c`: DDR datagram slots,
  header buffer + slot descriptor per datagram, re-sends zero-copy from the
  slots), but for audio the CPU packs the 302M payload into the slots (302M
  rewrites every sample byte). Video zero-copy from the rings is Phase 7
  (sw/pump/README.md "MPEG-TS stream"). Host-tested; not yet run on the board.*
- [x] MPEG-TS muxer (F2, `sw/pump/{ts,s302m,mux}.c`; host-tested bit-exact
  against a Python model and ffmpeg, `make pump-test`; board run:
  `tools/p5_board_test.sh`, pending):
  - PAT/PMT, PES, PCR derived from the 90 kHz PTS;
  - audio as SMPTE 302M LPCM;
  - null-packet padding (needed later for CBR).
- [x] UDP control port 5000: `status`, `set`, `start` (stream to the
  requester's IP:port, default 5004), `stop`, keepalive/timeout (F3,
  `ctrl.c`; plus `nack` and the `ts`/`rtx` formats; host-tested, board run
  pending).
- [x] Both stream formats (plain `ts`, `rtx` with NACK retransmission from
  DDR; F3, `rtx.c`/`tss.c`; loopback with 1-2 % loss delivers 100 %).
- [x] Synthetic audio source in pump (`synth.c`, PL ring format) for
  testing without the capture bitstream.
- [x] Network defaults: 192.168.2.254/24; MAC = the board's factory MAC
  from the QSPI OTP (found on this board: 00:18:3e:…), else a fixed
  locally administered one (PLAN.md §13, 2026-12-11). Done in Phase 0's
  `sw/pump/mac.c`.
- [x] `docs/protocol.md`: the control protocol, both stream formats, the TS
  layout (F3; the mode B framing is filled in during Phase 8).
- [x] `mirrorctl` v1 (Rust, built on the recording PC): `status`, `set`,
  `start`/`stop` with keepalive, and `record` driving ffmpeg (audio → FLAC
  in MKV). *F4: written, host-tested (`mirrorctl/`, std only; unit tests
  + `mirrorctl/tests/loopback.sh` against pumphost with injected loss, both
  formats, 48/44.1/32 kHz, bit-exact); not yet run on the board or the
  recording PC.*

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
