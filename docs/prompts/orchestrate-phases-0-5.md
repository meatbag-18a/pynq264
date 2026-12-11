# Session prompt: orchestrate the next steps (hardware bring-up, Phases 0 and 2-5, EDID proxy)

You are the orchestrator for the fpga-video-mirror project
(`~/projects/fpga-video-mirror`): a PYNQ-Z1 (XC7Z020-1CLG400C) board that
passes HDMI through bit-exactly and captures it to a PC over GbE. Your job is
to run the steps below **through subagents** (the Agent tool): one subagent
per task, written as a self-contained brief with the pointers listed here.
Run tasks in parallel only where the dependency notes allow, and only where
they touch different files. You review each subagent's result (diff, bench
output, timing report) before marking a step done and starting the steps
that depend on it.

## Read first (you, and tell every subagent to)

- `CLAUDE.md`: hard constraints and conventions. In short:
  - open toolchain only (Yosys → nextpnr-xilinx → Project X-Ray), no Vivado
    and no Xilinx IP;
  - **no Linux on the board** (U-Boot SPL + bare metal), no containers, no
    extra hardware, no HDCP;
  - passthrough must never depend on the capture path;
  - cocotb bench before hardware for every RTL block;
  - third-party code under `vendor/`;
  - never rename, delete or force-push branches.
- `PLAN.md`, especially §5 (audio), §6 (PS role, networking defaults), §7
  (architecture) and **§13, the decisions log: authoritative, don't reopen
  it**.
- `docs/phases/README.md` and the phase files `docs/phases/00-…05-*.md`.
  Tick checklist items and update phase status as work lands. Measurements
  go in `docs/phases/NN-results.md`.
- `docs/board/pynq-z1.md`: board facts and traps, measured on this board by
  the sibling project `../audio-mechanic/pynq/`. Most important:
  - JTAG needs `openFPGALoader -c digilent` (not `-b pynq_z1`);
  - filter openFPGALoader output with `grep -a`;
  - never touch the PL bus (0x40000000) before ps7_init + post_config;
  - never do an SLCR soft reset or a U-Boot `reset` over JTAG;
  - `cpu_clean` before jumping into code loaded over JTAG;
  - the USB PHY needs a reset pulse on MIO 46;
  - SD card detect is MIO 47;
  - bare-metal C at DDR address 0 needs `-fno-delete-null-pointer-checks`.
- Environment: the dev VM's root filesystem resets on reboot. Run
  `pynq/install.sh` (or `pynq/install.sh debs` if a tool can't load a shared
  library), then `source pynq/env.sh`. Two vCPUs and ~5 GB RAM: **run at most
  one place-and-route (or other heavy build) at a time**; never `make -j`
  with several bitstreams.
- Timing: a design that meets timing is done. **No placer-seed sweeps**
  (user decision). If a build fails timing, fix the critical path in the
  RTL.

## What exists (2026-12-10, commit fe9b630 and before)

- `rtl/hdmi/` (see its `README.md`):
  - TMDS encode/decode;
  - Phase 1 TX core with data islands (AVI, Audio InfoFrame, ACR, 1 kHz
    tone);
  - RX: lane aligner with IDELAY eye scan, deskew, decoder, mode detect,
    EDID ROM + DDC slave (`edid_i2c.v`, `edid.hex` from `gen_tables.py`);
  - `rx_clock_ctrl` + `mmcm_drp`: the RX MMCM is reprogrammed over the DRP
    for 15-240 MHz input;
  - symbol-level repeater (`hdmi_repeater.v`) with a capture tap. The tap
    carries decoded pixels, `tap_isl`, `tap_isl_nib` and `tap_isl_start`,
    the raw TERC4 nibbles of the data islands, from `hdmi_rx_core.v`;
  - board tops in `top/`:
    - `hdmi_tx_top` (+`_720p`): Phase 1;
    - `hdmi_passthrough_top`: Phase 3, also used for the Phase 2 tests;
    - `hdmi_rx_top`: Phase 2 DVI re-encode; misses timing and is **parked
      by user decision**, don't work on it.
  - Status and control over JTAG: BSCANE2, 576-bit register,
    `sw/jtag/hdmi_status.py`.
- `rtl/ps7/`: PS7 + M_AXI_GP0 register block (`ps7_gp0.v`, `ps7_regs.v`) and
  `top/ps7_gate_top.v` (Gate A), from audio-mechanic.
- `sim/hdmi/`: cocotb benches (`run.py`, see its `README.md`), Python
  reference models (`hdmi_model.py`: TMDS, TERC4, BCH, a sink that parses
  data-island packets), behavioural Xilinx primitive models (`models/`),
  `check_mmcm_drp.py`.
- `jtag/`: `bringup.sh` (`scan`, `load`, `gate`, `ddr`, `spl`), `pynq-z1.cfg`
  (AHB-AP target `ahb`), `regs.tcl` (`pl_rd`/`pl_wr`/`pl_check`), `ddr.tcl`,
  `spl.tcl`; `tools/ps7_init_tcl.py`, `tools/serialsh.py` (UART0 console).
- Boot: `boot/dts/zynq-pynq-z1.dts`, `boot/uboot.fragment` (PREBOOT loads
  `mirror.bit` from SD), `tools/build-uboot.sh` (pinned U-Boot v2026.10,
  `make uboot`), vendored `vendor/ps7_init/pynq-z1/ps7_init_gpl.c`.
- `sw/memtest/` (bare-metal DDR test, `make memtest`): its `start.S` and
  linker script are the simplest bare-metal template here.
- Builds: `rtl/hdmi/build.sh <top>`, `make bits memtest uboot sim` (~15 min).
  Bitstreams end up in `build/hdmi/<top>/<top>.bit`.
- `../audio-mechanic/pynq/` (sibling project, read-only for you): more
  worked examples (OpenOCD flows, `REPORT.md` with every board finding). It
  ran Linux; only take what fits a bare-metal design.

## Hardware steps

You and your subagents have no physical access to the board. For every
hardware step:
- **ask the user** in one message: the exact commands, what to connect,
  what to look for, what to send back;
- then wait for the results;
- record them in the results files.

Never run board commands yourself unless the user says the board is
connected and asks you to.

## Steps and their order

### Track H: hardware validation (user-driven, start immediately)

H1. **Phase 0 on hardware from this repo**, in order (the steps are at the
    end of `docs/phases/00-results.md`):
- `jtag/bringup.sh scan`;
- `make ps7_gate_top && jtag/bringup.sh gate` (GATE PASS, FCLK0
  ~100.00 MHz);
- `make memtest && jtag/bringup.sh ddr 1`, and later a long soak with
  `ddr 20`;
- `make uboot && jtag/bringup.sh spl`, watching `tools/serialsh.py watch`:
  the U-Boot v2026.10 banner and a `Zynq>` prompt.

Record the results in `00-results.md` and tick `00-platform-and-boot.md`.

H2. **Phase 1:** the procedure in `docs/phases/01-results.md` (720p, then
    1080p60 on a monitor: pattern, tone, LED2/HPD polarity, a long run).

H3. **Phase 2 go/no-go:** the procedure in `docs/phases/02-results.md`. It
    uses `hdmi_passthrough_top.bit`:
- eye widths per lane at 1080p60;
- the error counters over hours;
- the other modes, which all run on the one bitstream.

Then **update PLAN.md with the decision**: 1080p60 passthrough is viable,
or the fallback to 1080p30/720p60. This is a decision for the user;
present the data and ask.

H4. **Phase 3:** the procedure in `docs/phases/03-results.md` (audio
    through, hot-plug on both ends, resolution changes across clock
    classes).

If a hardware step fails, give a debugging subagent the symptoms, the
board notes and the relevant RTL. Fix in simulation first, then send a new
hardware step to the user.

### Track B: Phase 0 bare metal and networking (starts now; hardware parts after H1)

B1. **SD boot image.** Steps:
- a FAT boot partition with `boot.bin` (SPL: check how U-Boot v2026.10
  names its SPL image for Zynq, `spl/boot.bin`) and `u-boot.img`;
- `mirror.bit` loaded by PREBOOT;
- then the bare-metal application.

Aim for the SPL-only path if practical (`00-platform-and-boot.md` §4). Add
`make sdimage` (no containers; use mtools or genimage from Debian, pinned
in `pynq/debs.txt`). Writing a card is destructive: the user does it, after
confirming the device.

B2. **`sw/pump/` skeleton.** Bare metal, C + `arm-none-eabi-gcc`, no vendor
    BSP:
- startup code, MMU/caches, GIC;
- UART0 "hello" (MIO 14/15, 115200).

Load it over JTAG first (pattern: `jtag/spl.tcl`, `jtag/ddr.tcl`), then
from SD.

B3. **GEM0 + RTL8211E** (RGMII on MIO 16-27, MDIO 52/53, reset/int GPIO
    9/10):
- find the PHY address and the RGMII delays on hardware;
- link at 1000 Mb/s;
- ARP + ICMP so `ping 192.168.1.254` works;
- enable GEM0 in the DT when known.

B4. **UDP TX from DDR**, zero-copy scatter-gather descriptors, checksum
    offload: ≥ 900 Mb/s at 1472-byte payloads (and jumbo frames if the PC
    allows). Then the control-port skeleton on UDP 5000: `status`, `start`,
    `stop`, keepalive. MAC: check the QSPI OTP for a factory MAC, otherwise
    derive a locally administered one from the device DNA (PLAN.md §6).

B1-B2 can start in parallel with Track H. B3-B4 need the board: hand them
to the user as hardware steps. Phase 0 exit criteria are in
`00-platform-and-boot.md`.

### Track D: Phase 4, data-island and audio decode (RTL; start now, hardware after H4)

D1. **Data-island decoder on the capture tap.** Steps:
- TERC4 → packet framing (32 characters, ch0 bit 3 marks packet starts);
- BCH(32,24)/(64,56) check and single-bit correction, with error counters;
- packet parser: ACR (N/CTS → sample rate), Audio Sample Packets (IEC 60958
  → L/R 24-bit, channel status, validity, parity), AVI InfoFrame, Audio
  InfoFrame.

Reuse `sim/hdmi/hdmi_model.py` (`bch_ecc`, `packet_from_nibbles`, the
`Sink`) as the reference. `hdmi_tx_core` generates a fully known stream
(tone samples, InfoFrames, ACR), so a bench of `hdmi_tx_core` → RX chain →
decoder must recover the exact samples. Add error-injection cases (single
and double bit errors) for the ECC.

D2. **90 kHz PTS counter** (shared, for video later) and an **audio FIFO
    with a PTS per block**. Register interface for the sample rate,
    InfoFrames and error counters: over JTAG first (extend the status
    register and `hdmi_status.py`), over GP0 when Phase 5 needs it.

D3. Phase 4 exit on hardware (user): PCM from a known file played by the
    PC is bit-identical (JTAG readout before Phase 5 exists), and
    sample-rate changes are followed.

The decoder must hang off the tap only: nothing it does may affect the
repeater path. Re-check `hdmi_passthrough_top` timing after integrating
(one build at a time).

### Track E: EDID proxy (Phase 3 optional item)

E1. **Do it after H4** (Phase 3 passthrough confirmed on hardware), in
    parallel with Track D's RTL (different files: `edid_i2c.v`, a new DDC
    master, `hdmi_rx_board.v`'s HPD/EDID section; coordinate the
    `hdmi_rx_board.v` edits with D2).

Design:
- an I²C master on HDMI OUT's DDC (SCL M17, SDA M18, in
  `constraints/pynq_z1_hdmi.xdc`) reads the monitor's EDID when its HPD
  asserts;
- it filters the EDID to what the design supports:
  - video modes ≤ 1080p60, pixel clock 15-148.5 MHz (DTDs and VICs), max
    TMDS clock 165 MHz in the HDMI VSDB;
  - RGB 8-bit only (clear the YCbCr and deep-colour flags; drop YCbCr 4:2:0
    and HDMI Forum blocks);
  - LPCM 2 ch only in the audio data block;
  - the QS bit set in the VCDB;
- it recomputes the checksums and serves the result through `edid_i2c`;
- it falls back to the fixed `edid.hex` when no monitor, a bad checksum, or
  an unparseable EDID;
- on a change, drop the source HPD for 200 ms (that logic exists in
  `hdmi_rx_board.v`).

The proxy must not affect passthrough. Benches:
- a monitor-EDID model on the bus (several real-world-style EDIDs,
  including ones with 4K modes, YCbCr 4:2:0 blocks and multichannel audio);
- the filtered result must parse with a Python EDID checker and contain
  nothing unsupported.

Hardware test (user): with two different monitors, the source shows the
monitor's name and only supported modes.

### Track F: Phase 5, capture plumbing and MPEG-TS (after B4 and D2)

F1. PL: AXI writer → `S_AXI_HP0` → DDR ring buffers, plus an index FIFO
    (address, length, PTS, flags) and an IRQ or poll interface. A cocotb
    bench with an AXI slave model first. PS7 HP0 is a new PS7 port use in
    the open flow: build a small probe design first and note any nextpnr
    issues.

F2. In `sw/pump`, the MPEG-TS mux:
- PAT/PMT, PES, PCR from the 90 kHz PTS;
- audio as SMPTE 302M;
- null padding;
- headers only: GEM DMA reads the payload from the rings.

F3. Control protocol on UDP 5000, per PLAN.md §6 (`start` streams to the
    requester's IP, default port 5004; stops when keepalives stop). Write
    `docs/protocol.md`.

F4. `mirrorctl` v1 (Rust, built on the recording PC, not here):
`status`/`set`/`start`/`stop` with keepalive, and `record` via ffmpeg
(audio → FLAC in MKV). Write the code and a build README; the user builds
and runs it on the recording PC.

F5. Phase 5 exit on hardware (user): `mirrorctl record` gives bit-exact
    audio.

### Not in this session

- Phase 6b (hardh264) runs in other sessions: leave `rtl/h264/` and
  `vendor/hardh264` alone.
- Phases 7-11 come later.
- `hdmi_rx_top` stays parked.

## Dependency summary

```
H1 → H2 → H3 → H4 ─────────────→ E1 (hardware test)
B1, B2 (now) → B3 → B4 ──────┐
D1 → D2 (now, RTL) ──────────┼→ F1 → F2 → F3 → F4 → F5
                 D3 (after H4)
E1 RTL: after H4, alongside D (coordinate hdmi_rx_board.v)
```

## Working rules

- Each subagent commits its own finished task (only files it changed),
  with a message describing what and why, ending with the session's
  attribution line. The repository works on `master`. Don't push unless
  the user asks.
- Keep the user informed between steps: short status lines, the hardware
  asks, and decisions that are theirs (the PLAN.md 1080p60 decision, card
  writing, anything not in PLAN.md).
- At the end, summarise per track: what is done and verified, what is
  only simulated, and what still needs the board.
