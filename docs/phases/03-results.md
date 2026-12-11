# Phase 3 results: passthrough

## Simulation (2026-12-10)

`sim/hdmi/run.py repeater`, serial in to serial out: the Phase 1 source
(with data islands and audio) -> lanes with 700 / 2600 / 100 ps skew and a
200 ps jitter window -> RX PHY models -> `hdmi_rx_core` -> `hdmi_repeater`
-> `hdmi_tx_phy` (OSERDES models). The test samples the four output lanes
at bit centres.

| Check | Result |
|---|---|
| Before lock: output is blanking control tokens (clock running) | pass |
| After lock (~20k clocks with the bench's short scan window): every output bit on all three lanes equals the source's bit stream | **57,188 bits per lane bit-exact**, latency 92 bits (9.2 pixel clocks) |
| Clock lane carries 0000011111 | pass |
| Capture tap: mode 32x6 of 152x13; invalid/disparity counters 0 | pass |
| Input cut (source unplugged): unlock, output back to blanking | unlocked after 263 clocks |
| Input restored: re-lock with no reset, bit-exact again | re-locked after ~20k clocks; 37,428 bits per lane bit-exact |

The repeater path is `rx_lane_align` -> `rx_deskew` -> `hdmi_repeater` ->
OSERDES. The decoder, mode detection, error counters and frame CRC hang off
the deskewed symbols as the capture tap; nothing on the tap side drives the
repeater path.

## Synthesis and P&R (XC7Z020-1, openXC7)

Seed 1, with the DRP clock supervisor (2026-12-10). One bitstream for
15-240 MHz input; the recovered-clock domain is constrained at 148.5 MHz
(the highest class's rate) from the HDMI IN `create_clock` (6.734 ns).
`build/hdmi/hdmi_passthrough_top/hdmi_passthrough_top.bit`.

| Top | Recovered pixel clock | sysclk (EDID/HPD/DRP supervisor) | raw TMDS clock counter | LUT | FF | MMCM | BUFG |
|---|---|---|---|---|---|---|---|
| `hdmi_passthrough_top` | **168.4 MHz, PASS** (148.5) | 149.5 MHz, PASS (125) | 611.6 MHz, PASS (148.5) | 7315 | 4244 | 2 | 6 |

(Before the DRP change: 150.9 MHz, 6861 LUT, with a separate 720p-class
bitstream.)

The repeater path itself is short (deskew delay-line mux -> register ->
OSERDES); the critical paths are in the aligners' scan logic and the
capture tap (decoder, frame CRC).

## Hardware test procedure (needs the board; not yet run)

Equipment: as Phase 2, plus a monitor/TV with speakers and a way to play a
known audio signal on the source (e.g. a 1 kHz sine file). No HDCP
content.

1. `openFPGALoader -c digilent build/hdmi/hdmi_passthrough_top/hdmi_passthrough_top.bit`;
   source -> HDMI IN at 1920x1080 @ 60 Hz, HDMI OUT -> monitor.
2. The monitor shows the source's picture, and its info screen reports
   what the source sends (1920x1080 @ 60, with the source's own InfoFrames,
   since they pass through unchanged). LD4 green = HDMI data islands seen.
3. Play the test signal on the source: it comes out of the monitor's
   speakers (audio is carried in the data islands, repeated bit for bit).
4. `sw/jtag/hdmi_status.py`: design "Phase 3", errors 0, islands/frame
   non-zero. With a static picture the frame CRC stays constant between
   readings.
5. Long run: `--clear`, then `--watch 60 --json > p3-1080p60.jsonl` for
   several hours, watching the picture for artefacts.
6. Hot-plug:
   - Unplug the source cable for a few seconds, re-plug: LEDs drop
     (monitor shows no signal or a black screen), then LED0-2 come back and
     the picture returns, without reloading the bitstream.
   - Unplug the monitor, re-plug: the source sees a 200 ms HPD drop
     (`source_hpd_out` blinks in `--watch 0.1` output), re-reads the EDID
     and resumes; the picture returns.
   - BTN2: forced 200 ms HPD drop, same result.
7. Resolution changes at the source, all with the same bitstream:
   1080p60 -> 1080p50 -> 720p60 -> 1080p30 -> 640x480p60 -> 1080p60. Each
   must recover by itself: the RX clock supervisor reprograms the MMCM when
   the pixel-clock class changes (`hdmi_status.py`: MMCM class,
   `reprograms`), the lanes re-scan, the monitor follows.
8. Record everything below.

## Hardware results

2026-12-11, run by the user with the D2 build 13 bitstream
(`hdmi_passthrough_top` + Phase 4 audio decode, d36c531; it has the Phase 3
repeater unchanged). Source: Hades Canyon NUC (AMD GPU); sink: a TV.

| Check | Result |
|---|---|
| Picture + sound through at 1080p60 | yes (also during the Phase 2 run) |
| Static picture: frame CRC between readings | identical; islands/frame non-zero |
| Source cable unplug/re-plug | picture returns |
| TV cable unplug/re-plug (200 ms HPD drop to the source) | picture returns |
| BTN2 (forced 200 ms HPD drop) | blanks briefly, returns |
| Bitstream reload with source and TV connected | picture returns by itself |
| Board **powered on** with source and TV connected, then bitstream loaded | **no picture** until the source cable was re-plugged (see below) |

Resolution changes, one bitstream (status files in `data/p3-mode-*.txt`):

| Mode | RX clock | MMCM class | Eyes (taps) | Errors | reprograms |
|---|---|---|---|---|---|
| 1080p60 / 1080p50 | 148.50 MHz | 120-240 | 6-9 | 0 | |
| 720p60 (VIC 4) | 74.256 MHz | 60-120 (x10) | 16/16/16 | 0 | 1 |
| 1080p30 (VIC 34) | 74.248 MHz | 60-120 (x10) | 16/16/16 | 0 | 3 |
| 640x480p60 (VIC 1) | 25.200 MHz | 15-30 (x40) | 30/30/29 | 0 | 5 |

The MMCM is reprogrammed across clock classes and every mode recovers by
itself with 0 symbol errors.

**Cold-start HPD issue.** With the source connected while the board
powers up, the PL is unconfigured for a while; the source sees no EDID and
gives up on the display. After configuration the design holds the source
HPD low for only 100 ms, the HDMI minimum, which the AMD driver did not
act on; a long physical re-plug did. A reload on a running board worked,
so the fix is a longer HPD low after configuration (~1 s).
**Done in a build, pending a hardware recheck:** `hdmi_rx_board.v` now holds
the source HPD low for 1 s after configuration (`hpd_low` 125,000,000 at
125 MHz, 27 bits); the 200 ms drops on BTN2 / JTAG / sink HPD changes are
unchanged. In the Phase 4 board-findings build (04-results.md, "Board run
findings"): check by powering the board up with source and TV connected,
then loading the bitstream; the picture should return without a re-plug.

**Audio decoder findings (Phase 4, not on the passthrough path; root
causes and fixes in 04-results.md, "Board run findings"):**
- `framing` error counter saturated (65535) with this source in every mode.
- 640x480p60: 576 samples dropped at the pixel → sysclk crossing
  (`aud_cdc`), with the sysclk FIFO at most 3 deep.
- 1080p30 reading: no ACR, no Audio InfoFrame, 0 samples (fs 0) 26 s after
  the switch, while 720p60 and 640x480 carried 44.1 kHz audio. Either the
  source sent no audio then or the decoder missed it; to be investigated.
- Audio was 44.1 kHz from this source (N 6272), PCM, AIF and AVI valid.

Not covered: the long 1080p60 run (several hours), and the known test
signal for audio (that's D3, Phase 4).

## EDID proxy (optional item; simulation 2026-12-11)

`rtl/hdmi/edid_proxy.v` + `ddc_master.v`, `edid_i2c.v` with `EXT = 1`
(design notes: `rtl/hdmi/README.md`, "EDID proxy"). **Integrated** in
`hdmi_passthrough_top` (`hdmi_rx_board #(.EDID_PROXY(1))`) as planned below,
built together with the Phase 4 board-run fixes (04-results.md, "Board run
findings and fixes"); pending the hardware test below.

### Bench (`sim/hdmi/run.py edid_proxy`)

Monitor model (Python E-DDC EEPROM on the open-drain DDC wires) ->
`edid_proxy` (I2C quarter bit shortened to 16 clocks, ms timers to 50
clocks) -> `edid_i2c` -> a source-side I2C master reading 256 bytes on
HDMI IN once the source HPD is high. Every proxied EDID is compared byte
for byte with `edid_tools.proxy_model` and checked by `edid_tools.check`
(header, both checksums, every DTD/VIC/standard timing <= 1080p60 and
15-148.5 MHz, no YCbCr / deep colour / 4:2:0 / HF-VSDB, LPCM 2-ch
32/44.1/48 only, speakers FL/FR, QS = 1, max TMDS <= 165 MHz, name kept).

| Test | Monitor EDID | Result |
|---|---|---|
| `no_monitor` | nothing on the bus | NAK, 3 attempts, serves `edid.hex` exactly |
| `monitor_1080p` | 1080p60 monitor, EDID 1.3 + CEA: YCbCr 4:4:4/4:2:2, deep colour 30/36 + Y444, 225 MHz TMDS, VIC 5 (1080i), 1080i CEA DTD, 1600x1200 / 1280x1024@75 standard timings, VCDB QY=1 QS=0 | proxied, bit-exact; DTD 1 kept |
| `tv_4k_segments_stretch` | 4K TV: DTD 1 2160p60, blocks DisplayID + CEA + CEA (CEA in block 2: segment pointer 1), 4K VICs, 4:2:0 video + capability map, HF-VSDB, HDMI VICs/3D, HDR, colorimetry, LPCM 8 ch to 192 kHz, AC-3, E-AC-3, DTS, 5.1; the monitor stretches SCL 600 ns after every fall | proxied, bit-exact; 1080p60 DTD moved to slot 1, its old slot a dummy |
| `dvi_monitor` | DVI-only 1440p, EDID 1.4, no extension, 10 bpc + YCbCr feature bits, both DTDs unsupported (241.5 / 154 MHz), CVT range limits | proxied, bit-exact; builtin 1080p60 DTD (from the 1920x1080@60 standard timing), 8 bpc RGB, range limits 150 MHz / range-only |
| `tv_720p` | 1366x768 TV, basic audio flag only, no VCDB | proxied, bit-exact; LPCM SAD and VCDB added |
| `bad_checksum` | 1080p monitor, base checksum off by one | 3 attempts, serves `edid.hex` |
| `bad_header_and_cea` | header byte corrupted (checksum fixed); CEA data block overrunning `d` | `edid.hex` (header error; CEA unparseable) |
| `hotplug` | 1080p -> (sink HPD low/high) 4K TV -> unplugged -> 1080p -> `rescan` | each step serves the right EDID; source HPD low until the new EDID is in place; 3 changes, the re-read of the same monitor changes nothing |
| `replug_path` | `hold` not wired: change while the source HPD is high | `replug` pulse -> HPD drop -> switch during the drop |
| `source_reading_during_change` | source reads continuously while the EDID changes (no `hold`) | every read a whole old or new EDID |

All runs: the served EDID never switched while the source HPD was high or
`edid_i2c` was mid-transaction (bench counter `bad_flips` = 0).
`edid_i2c` bench (EXT = 0, ROM path) unchanged: passes.

### Synthesis only (yosys `synth_xilinx`, xc7)

| Module | LUT | FF | RAMB18 | LUTRAM | CARRY4 |
|---|---|---|---|---|---|
| `edid_proxy` + `ddc_master` | 1036 | 702 | 1 | 16 x RAM256X1S | 109 |
| `edid_i2c` EXT = 1 (EXT = 0) | 155 (146) | 48 | 0 | 0 | 0 |

Timing at 125 MHz: placed and routed in `hdmi_passthrough_top` (04-results.md,
"Board run findings and fixes"): sysclk 126.04 MHz after two RTL timing
changes in the proxy (M_CH header registered a phase ahead; RAM `raw` read
registered, the filter FSM stalls one clock per read). Benches unchanged.

Read time at 100 kHz (SCL 5 us low / 5 us high): ~12 ms per 128-byte
block, ~25 ms for base + CEA, ~50 ms with three extensions; plus 20 ms
HPD debounce and ~50 us of filtering.

### Integration in `hdmi_rx_board.v` (applied as planned)

Done as listed: ports on `hdmi_rx_board`, `hdmi_passthrough_top` and
`hdmi_rx_top` (the latter with `EDID_PROXY = 0`: ROM only, pads input-only);
`PULLUP true` on M17/M18 in the XDC; HPD = 1 s after configuration, 200 ms
drop also on `edid_replug`, output `(hpd_low == 0) && !edid_hold`; status
in USER1 bits 544-575 (nothing else used them; ctrl bit 3 was free),
`hdmi_status.py` prints an "EDID proxy:" line and has `--edid-rescan`.
The TMDS/repeater path is untouched. Original plan:

1. Ports: add `inout wire hdmi_out_scl, inout wire hdmi_out_sda` to
   `hdmi_rx_board`, and the same two ports to `hdmi_passthrough_top` and
   `hdmi_rx_top` (they connect with `.*`). The XDC already has
   `hdmi_out_scl` M17 / `hdmi_out_sda` M18, LVCMOS33. Optionally add
   `PULLUP true` on both as a backup (see open questions).
2. Parameter `EDID_PROXY` (default 0; `hdmi_passthrough_top` sets 1).
3. HDMI IN DDC slave: `edid_i2c #(.EXT(EDID_PROXY)) edid (... existing ...,
   .ext_en(edid_xen), .ext_data(edid_xdata), .addr(edid_addr), .busy(edid_busy));`
4. After the `sink_hpd` / `hpd_out` declarations (the proxy uses both):

   ```verilog
   wire [7:0]  edid_addr, edid_xdata;
   wire        edid_busy, edid_xen, edid_hold, edid_replug, edid_changed;
   wire [31:0] edid_status;
   wire        oscl_i, osda_i, oscl_low, osda_low;
   xil_iobuf_od poscl (.pad(hdmi_out_scl), .oe_low(oscl_low), .i(oscl_i));
   xil_iobuf_od posda (.pad(hdmi_out_sda), .oe_low(osda_low), .i(osda_i));
   generate if (EDID_PROXY) begin : ep
       edid_proxy px (.clk(sysclk), .rst(sys_rst_cnt != 4'hf), .sink_hpd(sink_hpd),
           .rescan(jupd_sys & jctrl[3]), .src_hpd(hpd_out),
           .i2c_addr(edid_addr), .i2c_busy(edid_busy), .ext_en(edid_xen), .ext_data(edid_xdata),
           .scl_in(oscl_i), .sda_in(osda_i), .scl_low(oscl_low), .sda_low(osda_low),
           .hold(edid_hold), .replug(edid_replug), .changed(edid_changed), .status(edid_status));
   end else begin : noep
       assign {edid_xen, edid_xdata, oscl_low, osda_low, edid_hold, edid_replug, edid_changed} = 0;
       assign edid_status = 0;
   end endgenerate
   ```

5. HPD logic (whatever the post-configuration low time becomes): OR
   `edid_replug` into the 200 ms drop trigger and AND `!edid_hold` into the
   output:
   `if (hpd_kick || (PASSTHROUGH && sink_hpd != sink_hpd_d) || edid_replug) hpd_low <= 200 ms;`
   `hpd_out <= (hpd_low == 0) && !edid_hold;`
   The sink-HPD-change drop stays; `hold` extends the low until the new
   EDID is served (debounce 20 ms + read ~25-50 ms, up to ~250 ms with
   retries for an unplugged monitor), and covers the first read after
   configuration. `edid_proxy` needs `src_hpd` = the HPD level actually
   driven (`hpd_out`), since it only switches while that is low.
6. Status: the top 32 bits of the USER1 register (bits 544-575, now zero)
   -> `edid_status`; `sw/jtag/hdmi_status.py` field `edid_proxy` (544, 32)
   with the decode from `rtl/hdmi/README.md`; ctrl bit 3 = EDID re-read
   (`--edid-rescan`). Optionally LD5 blue = `edid_xen` (proxied EDID served).
7. Nothing in the TMDS/repeater path changes; the proxy is sysclk-only.

### Hardware result (2026-12-11, with the Phase 4 D3 run)

The integration build (sha256 0d83956a...fbfd) with a TV on HDMI OUT and
the Hades Canyon NUC (AMD) on HDMI IN: the proxy works as intended, the
source shows the TV's name; picture and sound pass through. Later the
same day (user): unplug/re-plug of the TV works, and modes above 1080p are
filtered from the source's list. **Cold power-on still fails**: with the
1 s post-configuration HPD low the source still needed BTN2 to show a
picture; moved to PLAN.md "Later TODOs (HDMI)" (user: later). The EDID
file check (step 2) and a second monitor were not run.

### Hardware test (after the integration; needs the board)

1. Monitor/TV on HDMI OUT, source on HDMI IN, load the bitstream.
   `hdmi_status.py`: EDID proxy result ok, serving the proxied EDID,
   extension count, preferred DTD replaced or not.
2. On the source PC read the EDID it sees (Linux:
   `/sys/class/drm/card*-HDMI-A-*/edid`; Windows: the registry EDID or a
   monitor-info tool) and run `sim/hdmi/edid_tools.py check FILE --name
   "<monitor name>"`; it must also equal `edid_tools.py model` of the
   monitor's own EDID (read with the monitor connected to the PC directly).
   The display settings list only modes <= 1080p60 and show the monitor's
   name; audio offers 2-ch PCM only.
3. Unplug the monitor: the source re-reads and sees "FPGA MIRROR" (the
   fallback); re-plug: the monitor's name again. Swap to a second monitor.
4. Power-on with everything connected: the source must get a picture
   without a re-plug (the cold-start issue above, with `hold` covering the
   first read).
5. Passthrough checks (picture, sound, frame CRC, 0 symbol errors) as
   before: the proxy must not change them.
