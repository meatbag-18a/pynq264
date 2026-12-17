# Phase 3 follow-up: survey of the TV drop-outs on the passthrough

**Status:** survey only (2026-12-15). No RTL changed and nothing built. The
user approves any fix plan separately.

**Symptom (user, 2026-12-15).** A PYNQ-Z1 runs the "known good"
`hdmi_passthrough_top`, with a PC as the source and a TV as the sink. Now
and then the TV goes black for a short time (≤ ~1 s), then the picture
comes back. The intervals are irregular: some drop-outs follow soon after
the previous one, others come after a long while (~5 min?). It is not
known whether the FPGA's output actually drops, or where in the chain the
drop happens.

Evidence is marked **[checked]** when it was read in code, logs or files
for this survey, and **[inference]** when it is reasoning or from memory
and not verified here. File:line references are to master (f210310) unless
the 890a1d7 lines are given. For every mechanism below, the repeater-path
RTL of the "known good" bitstream behaves the same as master (see §1).

## 1. Which bitstream? (the user must say)

| File | sha256 | RTL | nextpnr | Board history |
|---|---|---|---|---|
| `build/hdmi/hdmi_passthrough_top/hdmi_passthrough_top.bit` (= `build/h3/hdmi_passthrough_top_890a1d7.bit` = `build/hdmi/hdmi_passthrough_top.known_good_0534/`) | `ba3a4533…6bf1` | 890a1d7 | original openXC7 (built at 05:34, before fork commit f29e8ae at 09:53 and the pin f183a72 at 10:27) | 2.6 h soak with the **TV off**; cold-start check 2026-12-12. Timing: pixel 150.40 MHz, sysclk 129.68 MHz (PASS, `pnr.log`) |
| `build/h3/d3.bit` (= `build/h3/hdmi_passthrough_top_b41bd8e.bit`) | `0d83956a…fbfd` | b41bd8e | original | D3 run, EDID proxy check |
| `build/h3/hdmi_passthrough_top_d2b13.bit` | `1d0e2f9f…44ad` | d36c531 | original | Phase 2/3 board runs; **no EDID proxy** (fixed `edid.hex`), 100 ms HPD low after configuration |
| `build/hdmi/hdmi_passthrough_top_eyemap/` | `6ee038ef…0c40` | 70fe0fa (eye map in LUT-RAM, DEBUG parameter) | **fork** [inference from PLAN.md "Later TODOs"; build logs do not name the binary] | PLAN.md: "looked blurry/mosaic and **dropped out at the TV**"; input side clean |
| `build/hdmi/pt_X_eyemap_orig/` | `e22d29ca…d463` | 6a25528 (rtl/hdmi = 70fe0fa) | original | "looks normal" |
| `build/hdmi/pt_Y_prev_fork/` | `8ee58405…c132` | 73bb940 (rtl/hdmi = 890a1d7) | fork | "fine, maybe slightly worse" |

[checked: sha256sum, file times, `git diff --stat`, worktree HEADs of
`build/wt_X` and `build/wt_Y`]. No passthrough bitstream was built after
2026-12-11 22:05. So none of the later passthrough-path commits is in any
image on the VM:

- ad268cd / 0b166b8: eye map in LUT-RAM, read-ahead;
- 8480785: rescan/clr pulses registered;
- 7105949: registered `dsk_rst`;
- dcb9852 / bb30642 / 73ae4b7: `rx_deskew` evaluation pipelined, BUG
  parameter;
- 4f5b274: `hpd_seq.vh`, HPD_AUTOKICK off;
- the `edid_proxy` / `hdmi_pkt_parse` timing changes.

The eye-map images (eyemap, pt_X) do contain ad268cd.

The repeater path is the same in every image from d36c531 to 890a1d7:
`rx_lane_align`, `rx_deskew`, `hdmi_repeater`, `hdmi_rx_phy`,
`hdmi_tx_phy` and `rx_clock_ctrl`. None of these files changed between
those commits [checked: `git diff --stat d36c531 b41bd8e`, `b41bd8e
890a1d7`]. Between those commits, `hdmi_rx_board` changed only in the
EDID proxy, the HPD timings and the capture ports.

**What to ask:** the file path or the sha256 of the image loaded (`sha256sum
<file>`, or at least its directory and timestamp). If it is the eye-map
image or `pt_Y_prev_fork`, both fork builds, the first step is to reload
890a1d7 (row 1). The fork-built eye-map image is the one already seen
dropping out at the TV with a clean input.

## 2. Every mechanism that can black the TV

Ways a drop-out can reach the TV:

- **(a)** the TX outputs blanking tokens: CTRL00 on all lanes, no syncs,
  no DE, no islands, with the TMDS clock still running;
- **(b)** the TX TMDS clock stops or glitches;
- **(c)** the source HPD drops, and the source re-reads the EDID, re-mode-sets
  or stops its TMDS output;
- **(d)** the source changes what it sends: the repeater forwards it bit for
  bit;
- **(e)** the TX→TV link is marginal and the TV's receiver loses lock while
  the FPGA output is "correct".

A TV that loses sync, even for one frame, typically needs 0.5-2 s to
re-detect the signal and show a picture again [inference: general TV
behaviour, not measured on this TV]. So a 15 ms FPGA blank and a 200 ms
HPD drop can both look like "≤ ~1 s black". **Duration alone does not
tell the mechanisms apart; the counters do.**

### M1. RX lane error burst → eye re-scan → blanking tokens (a)
- Trigger: on one lane, more than `ERR_MAX` = 4 invalid symbols in one
  2^16-clock window (0.44 ms at 148.5 MHz), or no control token in a
  window. The lane unlocks and runs a full scan: `rx_lane_align.v:215-221`
  (890a1d7: line 192). `dsk_rst = rst | ~&lane_locked` resets the deskew
  (`hdmi_rx_core.v:56-57`; 890a1d7: `.rst(rst | ~&lane_locked)` line 53).
  `s_valid` = deskew `locked` falls, and the repeater sends CTRL00
  (`hdmi_repeater.v:13-15`, `hdmi_rx_board.v:291`).
- Duration [checked, arithmetic from the RTL]:
  - a scan takes 32 taps × (1 + 33 + 65,537) clocks + 330 search clocks
    = 2.10 M clocks = 14.1 ms;
  - the deskew then needs 9 consistent transitions, a few lines (< 0.2 ms);
  - before the unlock, up to 0.44 ms of corrupted symbols are forwarded.
  - The FPGA output is therefore blank for ~14.3 ms and the TMDS clock
    keeps running. The TV loses sync for about one frame.
- Causes:
  - margin at 1.485 Gb/s with eyes of 6-9 taps of a ~8.6-tap UI;
  - no continuous eye tracking: the lane re-centres only after errors;
  - temperature or voltage drift between the data and recovered-clock paths
    (MMCM `COMPENSATION("INTERNAL")`, `xil_mmcm.v:30`). The IDELAY taps
    themselves are calibrated by the IDELAYCTRL;
  - source jitter bursts (GPU clock or power-state changes);
  - cable or EMI, or a ground loop through the TV.
- Counters [checked: the field map in `hdmi_status.py`]:
  - `scansN` +1 on the affected lane;
  - `err_invalidN` jumps by ≥ 5 and is **not** cleared: there is no RX
    reset on this path;
  - LED1 is off for 14 ms (invisible);
  - LED3 blinks for ≥ 1 s (`hdmi_rx_board.v:364-380, 393`).
- Soak: **would have caught it.** 2.6 h, 0 invalid/disparity, `scans`
  1/1/1, eyes 7/7/7 [checked: `data/soak-1080p60-890a1d7.jsonl`]. The
  11-min b41bd8e log shows lane 1 at `scans` 2 from its first reading
  (start-up; eye 6) and none during the run [checked]. But the TV was off
  in the soak, which changes the grounding, the thermal load and any
  coupling from the TX.

### M2. Deskew loss → blanking tokens (a)
- Trigger: 4 misaligned control→data transitions in a row
  (`rx_deskew.v:108-120`). Only a real lane slip does this. A one-bit slip
  usually trips M1 first.
- Duration: ~0.1-0.2 ms of CTRL00 (8+1 measurements), which may swallow a
  vsync.
- Counter: `deskew_relocks` is sticky. It is not reset by the RX reset:
  `initial relocks = 0` only, `rx_deskew.v:123`.
- Soak: would have caught it (0).

### M3. RX MMCM LOCKED glitch or loss → RX reset → TX OSERDES reset → TMDS clock stops (b) + re-scan (a)
- Trigger:
  - `reset_sync rrs (.arst(~rx_locked | ~idc_rdy))`
    (`hdmi_rx_board.v:138`; 890a1d7 line 76) is **asynchronous on the raw
    MMCM LOCKED**, so even a nanosecond LOCKED drop resets the whole RX;
  - `hdmi_tx_phy` takes the same `rx_rst` (`hdmi_rx_board.v:300`). The
    OSERDES outputs go to `SRVAL_OQ` = 0 on all four lanes **including the
    clock lane** (`xil_oserdes10.v`, `hdmi_tx_phy.v` clock lane =
    OSERDES);
  - the RX and TX clocks themselves come from the RX MMCM
    (`hdmi_rx_phy.v:31-45`).
  - If LOCKED stays low for more than 1 ms, `rx_clock_ctrl` pulses the
    MMCM reset (`rx_clock_ctrl.v:135-149`) and counts `mmcm_relocks`.
- Duration:
  - TX clock lane frozen for the glitch + 16 `rx1` clocks; for a real loss,
    ~1-3 ms of no or unstable clock [inference: the MMCM outputs during
    reset and lock];
  - then the 14.1 ms re-scan with blanking tokens;
  - the TV sees a TMDS clock interruption, the "strongest" kind of loss.
- Causes:
  - input clock jitter or phase steps from the source;
  - an input clock interruption;
  - supply noise.
- Counters:
  - `audio_rx_resets` +1 (`hdmi_audio.v:153-162`: counts `rx_rst` rising
    edges and survives them; cleared only by `--clear`/BTN1);
  - `mmcm_relocks` +1 only if the loss lasted > 1 ms;
  - `scansN` restarts from 0 → 1, because `rx_rst` resets them;
  - `err_*` are cleared to 0.
- Soak: would have caught it (`audio_rx_resets` 0, `mmcm_relocks` 0
  throughout [checked]).

### M4. sysclk / IDELAYCTRL loss → RX reset (as M3)
- Trigger: `msys` (sysclk MMCM) unlocks → `idc_rdy` falls
  (`hdmi_rx_board.v:113-121`) → the same asynchronous `rx_rst`. A wrong
  sysclk also corrupts `rx_clock_ctrl`'s frequency windows and could
  push the MMCM to `S_NOCLK` (`rx_clock_ctrl.v:138-139`). That needs two
  consistent bad 1 ms windows.
- Unknown: whether the PL 125 MHz clock comes from the Ethernet PHY's
  CLK125. `00-results.md` leaves it open ("on some Digilent boards"). If
  it does, Ethernet link events or energy-saving modes at the PHY
  (EEE/green Ethernet) could matter [inference]. The board is on Ethernet
  now. Was it during the soak?
- Counters: `audio_rx_resets` +1, `mmcm_relocks` maybe. `idelayctrl_rdy` is
  live only, and no counter records `msys` lock loss.
- Soak: would have caught it, if the Ethernet conditions were the same.

### M5. Clock-domain issues in the repeater
None found [checked]:

- the data path is one domain, `rx1`: deskew mux → repeater register →
  OSERDES D (`hdmi_rx_board.v:291, 300`);
- the OSERDES CLK (x5) and CLKDIV (x1) come from one MMCM through BUFGs;
- JTAG control enters through `sync_bits` + toggle (`hdmi_rx_board.v:169-176`)
  and does nothing with ctrl = 0, which is what the status reads send
  (`hdmi_status.py` `scan(ctrl=0)`);
- tap-side logic never drives the repeater (`hdmi_rx_core.v:62-70`).

Open, unverified: whether nextpnr-xilinx times the fabric → OSERDES D
inputs. `pnr.log` lists only the clock domains' Fmax. A miss there would
corrupt output symbols that no counter sees, since the tap reads `s0..s2`,
not `q0..q2`. This is the PLAN.md "fork build" suspicion (carry DI / FF
D-bypass collisions on the TX path) and applies to the fork images, not
890a1d7 [inference].

### M6. Source HPD drop caused by the sink's HPD (c)
- Trigger: **any** change of the HDMI OUT HPD pin. It is synchronised by
  two flops (`sync_bits sh`, `hdmi_rx_board.v:318`), and there is **no
  debounce** before the drop: `hpd_seq.vh:22`
  `(PASSTHROUGH && sink_hpd != sink_hpd_d)` → `hpd_low <= HPD_DROP`
  (200 ms). 890a1d7: `hdmi_rx_board.v:212`; d36c531 the same. A glitch of
  a few ns that the flops catch gives a 200 ms source HPD drop; a
  low-high pulse gives two edges and still one ~200 ms drop.
- If the sink HPD change lasts ≥ 20 ms, `edid_proxy` also re-reads the TV
  (debounce `edid_proxy.v:111-124`). `hold` keeps the source HPD low until
  the read is done (`edid_proxy.v:618-622`, `hpd_seq.vh:26`): ~25-50 ms,
  or 3 attempts 100 ms apart if the TV NAKs.
- What the source does: it sees an unplug longer than 100 ms. It re-reads
  the EDID and may disable and re-enable the output or re-mode-set. On this
  setup BTN2 (the same 200 ms drop) "blanked the picture and it came back"
  (`todo-results.md`, 2026-12-12) [checked]. **So this path produces this
  exact symptom shape.** How long the black lasts was not recorded.
- Causes [inference]:
  - TVs pulse HPD when they re-initialise their HDMI receiver: after a
    marginal-signal relock (M10), on input or picture-mode changes, on
    CEC or standby events;
  - noise on the HPD line. The pin has no pull in the XDC
    (`constraints/pynq_z1_hdmi.xdc:33`); the board inverts it (active-low
    pin, `01-results.md`).
  - This can **cascade**: a TV relock (M10) → a TV HPD pulse → a 200 ms
    source drop → a source re-mode-set → a second black. That would explain
    clustered drop-outs.
- Counters:
  - `sink_hpd_pin` and `source_hpd_out` are live levels only;
  - `edid_reads` saturates at 255 after the first read (`edid_i2c.v:100`),
    so it is useless here;
  - `edid_proxy` *acquisitions* (status bits 23:16) +1 only for changes
    ≥ 20 ms;
  - if the source stops TMDS during the drop: `audio_rx_resets` +1,
    `mmcm_relocks` probably +1 [inference: lock lost > 1 ms], and a large
    frame gap (§3).
  - **A sub-20 ms sink HPD glitch leaves no sticky trace in the FPGA.**
    The source PC's hotplug log is the best detector (§3).
  - LD5 red (PWM-dimmed raw sink HPD) flickers.
- Soak: **would not have caught it**: the TV was off and its HPD static
  (`sink_hpd_pin` 1 = not asserted, EDID NAK, fallback served,
  `edid_proxy` status 0x18081 throughout [checked]).

### M7. EDID proxy flips the served EDID (c), after M6
- After a sink HPD event the proxy re-reads. If the TV NAKs or times out
  (3 attempts) the served EDID switches to `edid.hex` ("FPGA MIRROR"),
  inside the HPD-low window (`edid_proxy.v:598-615`). The source then sees
  a different display and may pick another mode or rearrange the desktop:
  a longer black. It stays on the fallback until the next sink HPD event.
- Counters: `edid_proxy` "served-EDID changes" (bits 31:24) +1, "last read"
  ≠ ok, "serving edid.hex (fallback)". Visible on the source as a changed
  display name.
- Soak: not exercised.
- A source's own DDC reads never change anything. The proxy commits only
  while the source HPD is low (`edid_proxy.v:609`), and `edid_i2c` NAKs
  addresses other than 0x50 and 0x30 (`edid_i2c.v`, S_ADDR), so HDCP
  (0x3A) and SCDC (0x54) are refused.

### M8. Stray button or JTAG pulses (a)/(c)
- BTN0 rescan and BTN2 HPD drop are edge-detected after a 2-flop sync, with
  **no debounce** (`hdmi_rx_board.v:178-192`). A bumped board or EMI on the
  button lines could fire them [inference: low]. BTN1 clears the counters,
  which confuses the logs.
- A rescan signature is that `scans0..2` all rise together with
  `err_invalid` unchanged. A stray BTN2 looks like M6.
- Another JTAG tool shifting USER1 with non-zero data could do the same. Run
  only `hdmi_status.py` during the log.

### M9. Resets
There is no reset path other than M3/M4. `sys_rst` runs only after
configuration (`hdmi_rx_board.v:146-152`). A board brown-out that cleared
the configuration would not recover by itself. That does not match.

### M10. Outside the FPGA: TX→TV link margin (e)
- The FPGA drives 1.485 Gb/s per lane from OSERDES in an HR bank
  (TMDS_33). The TX clock is the RX MMCM's output, so the source's jitter
  passes through, shaped by the MMCM.
- My recollection, to verify against DS187: 1080p60 is beyond the 7-series
  -1 HR-bank datasheet rate. Digilent's rgb2dvi notes say the same. So the
  margin is not guaranteed and varies with temperature, cable and TV
  [inference].
- **This link has never been soaked with a display.** Phase 1's 1080p60
  test ran ~5 min (`01-results.md`), and the Phase 3 checks with the TV ran
  for minutes. The 2.6 h soak had the TV off.
- The TV's receiver losing lock then blanks for ~1 s while every FPGA
  counter stays clean. Bursty, clustered events fit a marginal link.
- Counters: none. **Nothing in the FPGA sees this.** It is the default
  explanation when all the counters stay flat during a drop-out.

### M11. Outside the FPGA: the source changes what it sends (d)
The bit-exact repeater forwards everything, so the same drop-out would
appear with the PC wired straight to the TV. Examples:

- **Audio stream start/stop.** PipeWire suspends the idle HDMI sink, and
  any notification sound resumes it. That gives irregular, clustered
  events. Some TVs blank video briefly when the audio stream
  starts/stops or changes format [inference: known TV/AVR behaviour].
  `04-results.md` already notes the B-counter steps from PipeWire
  suspend/resume.
- AVI or other InfoFrame changes: quantisation range, content type, a video
  player starting.
- GPU power-state or memory-clock switching on AMD, which can cause
  flicker or a link reset.
- Screen blanking/DPMS, or a compositor re-mode-set.

Counters:

- audio: `audio_cnt_smp` stalls, `audio_cnt_blk_err` +1 on a stream
  restart, `audio_fs_hz`, `audio_acr_n` / `_cts`;
- AVI/AIF payloads: `audio_avi_pb`, `audio_aif_pb`;
- for a TMDS stop, the M3 counters.

The soak had steady 44.1 kHz audio [checked: `audio_fs_hz`, `cnt_blk_err` 0
throughout] and the TV off.

### M12. HDCP
The design has no HDCP. `edid_i2c` NAKs 0x3A, so the source sees a sink
without HDCP and sends clear content. A source that retries HDCP
periodically does not change the TMDS stream in a way that blanks the TV.
Protected playback would be refused by the source, not shown as short
blacks. Very unlikely [inference].

### M13. Cables and EMI
- An HDMI IN problem shows as M1/M3.
- An HDMI OUT problem shows as M10.
- A ground loop through the PC, board (USB, Ethernet) and TV shows as
  either.
- Swap tests in §3.

## 3. Ranking for this symptom

The symptom: irregular, sometimes clustered, ≤ 1 s, and never seen in the
2.6 h soak (TV off) or the short TV sessions.

1. **M10, TX→TV link margin (with the M6 cascade).** It fits bursts and
   clusters, the TV's ~1 s re-sync, and the fact that a display never
   watched a long run. 1.485 Gb/s from an HR bank is at or beyond spec. All
   FPGA counters stay flat, which is also why nothing caught it.
2. **M6, an unfiltered sink HPD edge → a 200 ms source HPD drop.** The
   design turns any TV HPD blip, or noise on the line, into an unplug for
   the source. BTN2 shows this setup blanks and recovers exactly like the
   symptom. The soak could not exercise it. It can be primary (TV or noise
   pulses) or secondary (after M10), which explains clustering.
3. **M11, source-side events** (audio suspend/resume, AVI changes, AMD
   power states). They are irregular and clustered by user activity, and
   independent of the board. A direct PC→TV run separates them.
4. **The image itself**, if the user loaded a fork build (eye-map or
   pt_Y). It was already observed dropping out at the TV. Zero weight for
   890a1d7.
5. **M1, RX error burst → 14 ms blank.** The soak argues against it (0
   errors in 2.6 h, same source and cable [inference: same cable]). But the
   TV being on changes the grounding, and the eye is 7 taps with no
   tracking. It is fully visible in the counters, so it is cheap to
   confirm or exclude.
6. **M3 / M4, RX MMCM or sysclk glitch.** It would be the most visible kind
   of loss on the TV. The soak had 0 RX resets. The Ethernet-PHY clock
   question is open.
7. M7 (only after M6), M2, M8, M12: low.

## 4. Diagnostic procedure (existing bitstream and tools only)

Run on the machine with the board's USB/JTAG, as for the soak
(`sw/jtag/hdmi_status.py`, OpenOCD with `sw/jtag/pynq_z1.cfg`).

**Step 0, record the setup.**
- `sha256sum` of the loaded bitstream (§1). If it is not `ba3a4533…`,
  reload the known good image:
  `openFPGALoader -c digilent build/hdmi/hdmi_passthrough_top/hdmi_passthrough_top.bit`.
- One reading: `sw/jtag/hdmi_status.py`. Note:
  - the eyes;
  - the `EDID proxy:` line (should be "ok, serving the proxied monitor
    EDID");
  - `sink HPD pin` (0 = TV asserting, active low).

**Step 1, fingerprint the known mechanisms on this TV** (5 min). Watch the
TV and time each black with a stopwatch:

1. `sw/jtag/hdmi_status.py --rescan`: a pure M1 (14 ms of blanking, clock
   running).
2. `sw/jtag/hdmi_status.py --hpd` (or BTN2): a pure M6 (200 ms source HPD
   drop).
3. Briefly pull and re-insert the HDMI IN cable: an M3-like loss of the
   input (TX clock stops).

Note for each: how long it is black, and whether the TV shows "no signal",
an OSD or input banner, or plain black. Compare with the spontaneous
drop-outs. This calibrates what each FPGA-side event looks like on this
TV.

**Step 2, log with sticky counters** (≥ 1 h, or until 3+ drop-outs).

Terminal A, on the board host:
```bash
sw/jtag/hdmi_status.py --clear
sw/jtag/hdmi_status.py --watch 1 --json > dropout-$(date +%F-%H%M).jsonl
```
Use `--watch 1`, not `--watch 0`: `0` reads once and exits (`main()`,
`if not a.watch: break`). Each reading takes a few OpenOCD runs (USER1
twice + USER2), so expect one line every ~2-4 s [inference]. The counters
are sticky, so the rate only limits the timestamp resolution.

Terminal B: press Enter at every black on the TV. This gives one timestamp
per drop-out:
```bash
while read -r _; do date '+%s %T'; done | tee -a blackouts.txt
```

On the source PC, if Linux (PipeWire/aplay in `04-results.md` suggest so;
confirm), keep these running into files:
```bash
udevadm monitor --kernel --property --subsystem-match=drm | tee drm-uevents.txt   # HPD seen by the GPU
journalctl -kf -o short-iso-precise | tee kernel.txt                             # amdgpu link/modeset messages
```

Do not touch BTN0-2 or run other JTAG tools during the log.

**Step 3, classify each drop-out.** For each Enter timestamp, look at the
readings around it. A small script (paste and run with `python3 -I
script.py dropout-*.jsonl`) prints every change:

```python
import json, sys
K = ["scans0", "scans1", "scans2", "err_invalid0", "err_invalid1", "err_invalid2",
     "deskew_relocks", "mmcm_relocks", "mmcm_reprograms", "audio_rx_resets",
     "sink_hpd_pin", "source_hpd_out", "edid_proxy", "rx_mmcm_locked", "lane_locked",
     "deskew_locked", "idelayctrl_rdy", "audio_cnt_blk_err", "audio_fs_hz", "audio_avi_pb",
     "audio_aif_pb", "h_total", "v_total"]
rows = [json.loads(l) for f in sys.argv[1:] for l in open(f) if l.startswith("{")]
for a, b in zip(rows, rows[1:]):
    ch = {k: (a.get(k), b.get(k)) for k in K if a.get(k) != b.get(k)}
    # frames vs the 90 kHz PTS: a gap means the RX saw no frames (source or RX outage)
    fps = b["rx_clock_khz"] * 1000 / max(b["h_total"] * b["v_total"], 1)
    lost = (b["audio_pts"] - a["audio_pts"]) / 90000 * fps - (b["frames"] - a["frames"]) % 65536
    if ch or abs(lost) > 3:
        print(f'{b["time"]:.1f}', f"frames_lost={lost:.0f}" if abs(lost) > 3 else "", ch)
```

The frames-vs-PTS check holds to ±2 frames on the soak log [checked: 155
intervals, max deviation 2.0 frames]. It sees outages of ≳ 50 ms on the
input side. A 14 ms re-scan may not show in it, but `scans` does.

| At the drop-out | Points to |
|---|---|
| Nothing changes; no frame gap; no uevent on the PC | **M10** (TX→TV link or the TV itself) |
| `scansN` +1 on one lane, `err_invalidN` +≥5, no `audio_rx_resets` | **M1** |
| `scans0..2` all +1 together, no errors | rescan pulse (M8, BTN0/JTAG) |
| `deskew_relocks` +1 | M2 |
| `audio_rx_resets` +1, `mmcm_relocks` +0, small/no frame gap, no PC uevent | **M3** glitch (or M4: check `idelayctrl_rdy`) |
| drm uevent on the PC; then `audio_rx_resets` +1 / `mmcm_relocks` +1 / large frame gap | **M6** (source HPD drop → source stopped TMDS); `edid_proxy` acquisitions +1 if the TV's HPD change was ≥ 20 ms |
| `edid_proxy` served-EDID changes +1, "fallback" | M7 on top of M6 |
| Frame gap / RX reset, but **no** uevent on the PC | the source stopped or re-mode-set by itself (**M11**) |
| `audio_cnt_blk_err` +1, `audio_fs_hz` change or `audio_cnt_smp` stall, `avi_pb` change | **M11** (audio or InfoFrame change at the source) |

LEDs, if someone watches the board at a drop-out:
- LED3 blinking for ~1 s: RX symbol errors (M1).
- LED0-2 visibly off: an RX outage of ≳ 50 ms (M3/M6/M11).
- LD5 red flicker: sink HPD activity (M6).
- LEDs steady and the TV black: M10/M11.

**Step 4, A/B tests** (one variable each, same duration as the log that
showed drop-outs):

1. **PC → TV directly, same cable, no board.** Drop-outs persist: source or
   TV (M11, or the TV's own handling). They go away: the board's path
   (M10/M6/M1).
2. **Another HDMI OUT cable**, short and good quality. Then another sink
   (a PC monitor) on HDMI OUT. These separate M10 from TV-specific HPD
   behaviour.
3. **1080p30 or 720p60 at the source** (74.25 MHz: half the bit rate on
   both links, eyes ~16 taps). The drop-outs vanishing points to
   signal-integrity margin (M1 or M10; the counters say which side).
4. **Keep audio running**: play silence continuously so PipeWire never
   suspends the sink, e.g. `aplay -f cd /dev/zero` with the HDMI output as
   the default [inference: command not tried here]. Or disable
   WirePlumber's suspend-on-idle. Drop-outs gone: M11 (audio).
5. **Ethernet cable unplugged** (and the host's USB as the only other
   connection) for one log. This tests M4 if the PL clock comes from the
   PHY.
6. **Bitstream**: if a fork image was loaded, repeat with 890a1d7.

## 5. Cheap diagnostic build (described, not implemented)

Only if Step 3 leaves events unexplained (no PC log possible, or
sub-20 ms HPD glitches suspected). Status bits 528-543 are spare
(`16'd0` in `hdmi_rx_board.v:356`). A 608-bit chain would need
`xil_bscan W` and `hdmi_status.py W` changed together. Sticky 8-bit
counters:

- sink HPD raw edges (sysclk, before any debounce);
- source HPD drops started (`hpd_low` reloads);
- `s_valid` falling edges: every time the repeater went to blanking
  tokens, the most direct "FPGA output blanked" count;
- raw RX MMCM LOCKED-low events (sampled in sysclk);
- `msys` lock-loss and `idc_rdy`-low events;
- BTN0/BTN2 edges.

Optionally:
- the longest `s_valid`-low time;
- a seconds counter latched at the last event of each kind, so a 60 s poll
  can still date events.

It needs a P&R (the user's go-ahead, one heavy process, and a timing check
at 148.5/125 MHz) with the original nextpnr, so it changes nothing else in
the TX path.

Fix directions for the later plan, depending on the results, not proposed
here in detail:

- debounce or qualify the sink HPD before the 200 ms source drop. HDMI
  treats HPD low < 100 ms as no disconnect [inference: from memory of the
  spec];
- gate `rx_rst` on a filtered LOCKED rather than the raw pin;
- re-centre lanes without blanking;
- TX drive and cable measures for M10.

## 6. Open questions for the user

1. Which bitstream file is loaded (path or sha256)? Was it reloaded since
   2026-12-12?
2. What does the TV show during a drop-out: plain black, "no signal", or an
   input/resolution banner when the picture returns? Does the **sound**
   drop too?
3. Does it happen with the PC connected straight to the TV? Ever seen
   before the board was in the chain?
4. The source OS and what was running at the time: desktop idle, video,
   audio playing or not? Does the source's display settings name change
   ("FPGA MIRROR" vs the TV's name) after a drop-out?
5. How long has the board run when the first drop-out comes? Do they get
   more frequent as the board warms up?
6. Cables: lengths and types on HDMI IN and OUT. Same as in the soak?
7. Board power: USB or external supply? Was Ethernet connected during the
   2.6 h soak?
8. TV model and its HDMI input settings (enhanced/UHD colour, game mode,
   CEC/"Anynet+"/"SimpLink" on or off). CEC and standby features can pulse
   HPD.

## 7. Fix plan (2026-12-15; plan only, implementation needs the user's approval)

### 7.1 New facts and the revised ranking

The user reported two facts after the survey:

- The board runs `ba3a4533…`, built from 890a1d7 with the original nextpnr.
- With the NUC wired straight to the TV, there are **no drop-outs**.

The revised ranking:

1. **M10, TX→TV link margin.** This is now the strongest candidate. The
   direct test takes out the source's link to the TV and the TV's receiver
   on a good signal, but not the board's output.
2. **M6, sink HPD edge → 200 ms source drop (with the M10 cascade).** The
   direct test removes the board's HPD amplification. A TV that pulses HPD
   now and then is harmless when wired directly, if the source debounces it.
   It is fatal through the board.
3. **M3/M4, RX lock glitch or IDELAYCTRL loss resetting the TX
   serialisers.** This is the board's own path. The soak (0 RX resets) argues
   against it, but the soak ran with the TV off.
4. **M1, RX lane error burst → 14 ms blank.** Visible in counters; the soak
   argues against it.
5. **M11 residual.** Through the board the source sees the *filtered* EDID:
   RGB 8 bpc, 2-ch LPCM, no HF-VSDB. So it may drive the link differently
   than when wired directly (audio format, colour format). This is weak but
   not zero. If needed, test it with the fallback `edid.hex`.
6. **Fork-built image.** It does not apply to the loaded image. The
   toolchain A/B stays, as a secondary check (§7.6).

What this changes in the A/B order (§7.9): cable and lower-rate tests
first, together with the new image's counters. PC-side tests (audio
suspend, AVI) are dropped unless the counters point there.

### 7.2 Base: current master (recommended) vs 890a1d7

| | 890a1d7 + fixes | master + fixes (recommended) |
|---|---|---|
| Passthrough RTL on the board | soaked 2.6 h (TV off) | adds ad268cd/0b166b8 (eye map in LUT-RAM; board-checked for alignment in the eye-map images, `07-capture-area.md`) and 8480785, 7105949, dcb9852/bb30642, `hpd_seq.vh` (never on a board) |
| Evidence for the new commits | n/a | benches: `lane_align_eq.sh` clock-for-clock against the old aligner; bb30642 cycle-identical to the pre-dcb9852 deskew; 7105949 delays `dsk_rst` by one clock; `hpd_seq` proven equivalent with yosys `equiv_induct` (4f5b274) |
| Where the fixes must end up | needs a branch from an old commit and a later port to master (twice the work and review) | directly in the RX path that mode A uses |
| Risk | lowest RTL risk | a regression in the never-boarded commits could add *new* blanks. The diag counters (§7.5) would show them as lane, deskew or blank events with a cause, and the 890a1d7 image stays the reference for an A/B |

**Recommendation: master.** The fixes go into the code that ships. Every
fix also has a runtime off-switch (§7.3), so "all fixes off" reproduces
master's behaviour. The 890a1d7 image remains the known-good reference.
**Decision needed: the user.**

### 7.3 Switchability: runtime mode bits, not rebuilds

A parameter per fix needs one P&R per variant. Instead there is one
bitstream, in which each fix is:

- **built in** by a Verilog parameter (default 1; 0 removes it); and
- **enabled** by a runtime mode bit. The default comes from the parameter
  `FIX_DEFAULT`, recommended all on. Bits are set over JTAG with
  `hdmi_status.py --modes hpdq=0,lockf=1,txsplit=1`. Modes are latched only
  by a scan that sets the "write modes" bit, so the status reads (ctrl = 0)
  never change them. They survive until reconfiguration.

The modes live in the new USER3 diag register (§7.5), so the USER1 map and
`hdmi_status.py`'s existing fields stay unchanged. With all modes 0 the
design behaves exactly as master today. This is proven per fix by a bench
(§7.7) and, for the HPD and reset logic, by yosys `equiv_induct` as in
4f5b274.

### 7.4 The fixes

**F1 `hpdq`: sink-HPD qualification before the source drop.** Changes go in
`rtl/hdmi/hpd_seq.vh` and the HPD wiring in `hdmi_rx_board.v`.

- A qualified level `sink_hpd_q` follows the synchronised pin only after it
  has been stable for `HPD_QUAL` = **50 ms** (parameter; runtime on/off).
- The 200 ms drop triggers on a change of `sink_hpd_q` instead of the raw
  `sink_hpd != sink_hpd_d` (`hpd_seq.vh:22`).
- `edid_proxy` gets `sink_hpd_q` as its `sink_hpd`. Its own 20 ms debounce
  stays, so a re-read starts 70 ms after a real change.
- Unchanged: `hpd_kick` (BTN2 / `--hpd`), `edid_replug`, `edid_hold`,
  HPD_AUTOKICK, the 1 s low after configuration and `HPD_DROP` 200 ms.
- Why 50 ms:
  - A sink signals an EDID change or a re-plug with HPD low for
    **≥ 100 ms** (HDMI 1.4b, the HPD rules of §8.5) [from memory, not
    checked here: no HDMI or DVI spec is in the repo]. Sources treat shorter
    lows as no disconnect, which is why the direct NUC→TV link survives the
    TV's pulses while the board does not.
  - 50 ms is half that minimum, so every compliant event still passes with
    margin. It is well above contact bounce and noise: ms, and ns for
    noise. The proxy's 20 ms debounce was chosen for bounce.
  - The extra latency on a real unplug or re-plug is 50 ms, which no
    source notices.
  - The diag register records the actual pulse widths (§7.5), so the
    constant can be re-chosen from data. It is a parameter: 10–90 ms is
    sensible.
- Proxy needs: the proxy reads the TV only on a real HPD change (EDID
  readable once HPD is high), so delaying the event by 50 ms changes
  nothing for it. `hold` still covers the whole read, and the bank switch
  still happens only while the source HPD is low (`edid_proxy.v:609`).

**F2 `lockf`: qualified RX MMCM lock for the resets.** Changes go in
`hdmi_rx_board.v:138`, as a small new module `rx_rst_ctrl.v` so it can be
benched.

- Today `reset_sync rrs (.arst(~rx_locked | ~idc_rdy))` resets the ISERDES,
  the aligners, the deskew, the capture tap **and the TX OSERDES**
  (`hdmi_rx_board.v:300`) on any LOCKED glitch.
- New: the RX/TX reset source is the supervisor's decision,
  `rx_clock_ctrl.cls_valid` (sysclk, registered, glitch-free), instead of
  raw LOCKED. `cls_valid` falls in the same sysclk clock in which
  `rx_clock_ctrl` asserts `hold_rst`:
  - S_LOCKED → S_PULSE after lock lost > 1 ms;
  - S_NOCLK (clock gone or class change);
  - S_PROG/S_WAIT around every DRP reprogramming (`rx_clock_ctrl.v:99-151`).

  So **every MMCM reset is still covered**, asynchronously asserted before
  or with the MMCM RST. Release stays synchronous in `rx1`: `reset_sync`,
  16 clocks after the qualified lock.
- A LOCKED low shorter than 1 ms no longer resets anything. It is counted,
  with its length, in the diag register.
- Why it is safe:
  - The MMCM's outputs are not gated by LOCKED. LOCKED falls when the phase
    detector's error passes a threshold [inference from UG472 behaviour,
    to be confirmed on the board by the raw-glitch counter].
  - If a real glitch did slip the ISERDES word, the gearbox and lane
    monitor already recover without a reset (any bit offset; re-scan on
    errors, `rx_lane_align.v:215-221`).
  - The residual risk is an OSERDES whose internal 10:1 phase was upset by
    a real clock glitch and is not reset: wrong bit order on the output,
    invisible to the FPGA until the next reset. Mitigation: mode bit
    `txresync` (default **off**). It gives the OSERDES alone a 16-clock
    reset after each counted glitch: a ~0.1 µs TMDS clock gap instead of
    today's ~15 ms outage.
- The bit-exact rule is untouched: the data path `s0..s2` → repeater →
  OSERDES is unchanged. Passthrough never depends on capture: the capture
  tap (`hdmi_audio` `rst_px`, the decoder) keeps getting the RX reset, and
  nothing in the reset path reads the tap.

**F3 `txsplit`: separate TX reset.**

- `tx_rst` is the qualified lock only (F2). `rx_rst` keeps `~idc_rdy` as
  well.
- An IDELAYCTRL or `msys` (sysclk MMCM) loss then resets only the RX side.
  The ISERDES/IDELAY need it; the OSERDES do not.
- During that RX outage the repeater sends blanking tokens with the TMDS
  clock running (M4 becomes M1-like).
- Safe for the same reasons as F2. With `txsplit` = 0, `tx_rst = rx_rst`
  as today.

**F4: the TX output on this board (what can and cannot change).**

- I/O: HDMI OUT is in an HR 3.3 V bank (TMDS_33,
  `constraints/pynq_z1_hdmi.xdc:25-26`). In 7-series HR banks TMDS_33 is
  the only TMDS-compatible standard. It is a differential driver:
  - no DRIVE or SLEW attribute;
  - no pre-emphasis;
  - no ODELAYE2 (HP banks only), so no per-lane output skew trim.

  **Nothing useful can change in the XDC** [7-series SelectIO facts from
  memory (UG471); not checked against a document in the repo]. The board's
  parts between the FPGA and the connector (ESD, any series parts) are not
  documented in the repo: unverified, and nothing to buy anyway (no
  hardware purchases).
- DS187 rating: the claim that 1.485 Gb/s per lane exceeds the -1 HR-bank
  OSERDES/TMDS_33 rating could not be checked. DS187 is not in the repo or
  docs. **Unverified**; the plan does not depend on it.
- What can change:
  - **Keep the TX clock running** through RX events: F2 + F3.
  - **OSERDES reset sequencing:** assert with or before every MMCM reset;
    release only after the qualified lock + 16 `rx1` clocks, synchronous
    to CLKDIV (`reset_sync`, unchanged). With `txsplit`, never reset for
    RX-only events.
  - **Jitter passed to the TV (option T4, a second build, only if the
    counters stay flat during drop-outs).** The TX clock is the RX MMCM's
    output, `BANDWIDTH("OPTIMIZED")` (`xil_mmcm.v:30`). A `MMCM_BW`
    parameter ("LOW"/"HIGH") changes how much of the source's jitter reaches
    the TV, at the cost of RX tracking.
    - It needs the matching LOCK and FILTER DRP values per class in
      `gen_tables.py` (today `filter_lookup_optimized` only,
      `gen_tables.py:132-163`) and `check_mmcm_drp.py` against the
      FASM.
    - Compile-time only, because the class tables are compile-time.
    - The diag counters on the RX side show at once whether LOW costs RX
      margin.
    - Not in the first image.
  - **Physical (user, no purchases):** a shorter or better cable from the
    ones at hand, and 1080p30/720p60 as a margin probe (half the bit rate).
- Not in this plan: freewheeling syncs during RX outages. It is not
  bit-exact, it is a large change, and it only matters if M1 shows up.

### 7.5 F5 `diag`: sticky diagnostics on BSCANE2 USER3

New module `hdmi_diag.v`; instantiated when `DEBUG = 1` (mode A has no JTAG).

- It reads only single-bit status levels, so it is read-only towards both
  the repeater and the capture path.
- It is a 512-bit DR on USER3 (IR 0x22) with ctrl in the last 32 bits:
  diag-clear, write-modes plus the mode bits.
- Counting happens in sysclk from synchronised levels. The raw MMCM LOCKED
  feeds an **asynchronously set** sticky flop, so ns glitches are caught.
- Counters saturate. None is cleared by BTN1, `--clear` or an RX reset;
  only diag-clear clears them.
- A 32-bit seconds-since-configuration counter, plus a "last seen" seconds
  stamp per event class, dates every event even at a 60 s poll.

| Field | Width | Domain / source |
|---|---|---|
| uptime seconds | 32 | sysclk |
| sink HPD raw edges | 16 | sysclk, after the 2-flop sync |
| sink HPD shortest / longest pulse (either level), µs, saturating | 2 × 24 | sysclk |
| sink HPD qualified events (F1) | 8 | |
| source HPD drops started, by cause: sink / BTN2+JTAG / replug / hold only | 4 × 8 | `hpd_seq.vh` |
| repeater blank events (`s_valid` falling) | 16 | synchronised `s_valid` |
| longest blank, µs | 24 | |
| lane unlock events per lane (sticky, unlike `scans`) | 3 × 8 | synchronised `lane_locked` |
| deskew unlocks (all causes, incl. `dsk_rst`) | 8 | |
| raw RX MMCM LOCKED-low events | 16 | async-set flop |
| longest raw LOCKED low, µs | 24 | |
| RX resets applied / TX resets applied | 2 × 8 | after F2/F3 |
| `msys` lock loss / `idc_rdy` low events | 2 × 8 | |
| BTN0 / BTN1 / BTN2 edges | 3 × 8 | |
| last-seen seconds: HPD edge, source drop, blank, lock glitch, RX reset, button | 6 × 32 | |
| modes in force, parameters built in (`HPD_QUAL`, `FIX_DEFAULT`) | 16 | |

About 440 bits.

- Estimated cost [inference]: ~600 LUT and ~1,000 FF. The passthrough top
  is at 28 % LUT.
- `sw/jtag/hdmi_status.py`:
  - `--diag` prints the register;
  - `--json` and `--watch` include it as `diag_*`;
  - `--diag-clear` clears it;
  - `--modes k=v,...` sets the mode bits.
- `sw/jtag/dropout_log.py` replaces the paste-in script of §4: it prints
  every change with its timestamp, plus the frames-vs-PTS check.

### 7.6 Toolchain: original vs fork nextpnr

- `rtl/hdmi/build.sh` calls the `nextpnr-xilinx` shim. The shim runs
  `nextpnr-himbaechel` from PATH, which **is now the fork**, unless
  `NEXTPNR_HIMBAECHEL_BIN` is set (`pynq/opt/bin/nextpnr-xilinx`). A plain
  `build.sh` today would therefore produce a fork image.
- **Default for the passthrough board image: the original openXC7 binary,**
  `NEXTPNR_HIMBAECHEL_BIN=$PWD/pynq/opt/bin/nextpnr-himbaechel.orig`.
  - Every original-built image has a clean board history.
  - The one image seen dropping out at the TV with a clean input was a
    fork build.
  - `pt_X_eyemap_orig` was built this way.
- A/B: the same commit built with the fork as pinned (`nextpnr-himbaechel`)
  → `…_fork.bit`, after the original build. Board order: §7.9, secondary.
- Read-only side check (no P&R): diff the TX-path FASM features of the two
  builds. That means the repeater register and deskew mux slices, carry DI
  bypass pins and FF D-bypass. This is the PLAN.md "Later TODOs" item.

### 7.7 Verification before the board

All benches run under `sim/hdmi/run.py`. Targeted benches first, then the
full suite once.

| Gate | Bench | What it must show |
|---|---|---|
| bit-exact (gate) | `repeater` (existing) | unchanged: bit-exact serial in → out, cut/re-lock; plus a new test: `rx_rst_ctrl` in the bench, a LOCKED glitch (2 ns, 1 µs, 0.9 ms) with `lockf` = 1 → the output stays bit-exact and the clock lane never stops; with `lockf` = 0 → today's blank and re-lock |
| bit-exact | `rx_chain`, `island_e2e`, `audio_e2e` (existing) | unchanged (`audio_e2e` mode-change recovery still resets the tap) |
| HPD | `hpd_seq` (extended) | raw sink pulses of 1 clock, 10 µs, 10 ms and 49 ms → no source drop with `hpdq` = 1; 51 ms, 100 ms and a real unplug → one 200 ms drop; BTN2 / replug / hold / autokick timings unchanged; `hpdq` = 0 → every edge as today |
| HPD + proxy | `edid_proxy` (existing, with `sink_hpd_q`) | hot-plug sequence unchanged apart from the 50 ms shift; no switch with the source HPD high |
| reset | `rx_rst_ctrl` (new) | the reset is asserted no later than the MMCM RST in every supervisor path (pulse, no clock, class change, DRP), released 16 `rx1` clocks after the qualified lock; `idc_rdy` → RX only with `txsplit`; `txresync` pulse length |
| supervisor | `rx_clock_ctrl` (existing) | unchanged |
| equivalence | yosys `equiv_induct` | modes all 0 ≡ master for `hpd_seq` and the reset logic |
| diag | `diag` (new) | every counter, saturation, pulse-width min/max, timestamps, mode latching (ctrl = 0 reads never change modes), read through the BSCAN model with `hdmi_status.py`'s own field map |
| aligner | `lane_align_eq.sh` seeds 1-8 | unchanged |
| all | `sim/hdmi/run.py` | all benches pass (~25 min) |

Build (VM):
- One P&R at a time, `flock build/todo_heavy.lock`, `MemAvailable` ≥ 2 GB
  checked first. The mode A core is not placed on the VM.
- Command:
  `NEXTPNR_HIMBAECHEL_BIN=$PWD/pynq/opt/bin/nextpnr-himbaechel.orig nice -n 19 rtl/hdmi/build.sh hdmi_passthrough_top`
  → copy to `build/h3/hdmi_passthrough_top_<commit>_orig.bit` and record its
  sha256. Then the fork build `…_fork.bit` (A/B).
- Timing gates, all PASS:
  - `clk_px` ≥ 148.5 MHz (890a1d7 had 150.40; target ≥ 150);
  - sysclk ≥ 125;
  - `tclk_g` ≥ 148.5;
  - TCK USER1/2/3 ≥ 100.
- No logic-depth regression on the existing critical paths. A miss is fixed
  in RTL (registering), not by seed shopping.
- `check_mmcm_drp.py` on the FASM: all classes match. Utilisation is
  recorded.

### 7.8 Board test procedure (user's host)

Setup: the same source, cables, TV and settings as the drop-out runs.
Ethernet stays as it was.

```bash
sha256sum build/h3/hdmi_passthrough_top_<commit>_orig.bit        # record it
openFPGALoader -c digilent build/h3/hdmi_passthrough_top_<commit>_orig.bit
sw/jtag/hdmi_status.py                     # locks, eyes, EDID proxy "ok, serving the proxied EDID"
sw/jtag/hdmi_status.py --diag              # modes hpdq=1 lockf=1 txsplit=1 txresync=0, counters 0
sw/jtag/hdmi_status.py --hpd               # BTN2 equivalent: one drop, cause "BTN2+JTAG", picture returns
sw/jtag/hdmi_status.py --diag-clear --clear
sw/jtag/hdmi_status.py --watch 5 --json > soak-fix-$(date +%F-%H%M).jsonl
```

In a second terminal, an Enter at every black on the TV:
`while read -r _; do date '+%s %T'; done | tee -a blackouts.txt`.

- **Session 1, attended, 2-3 h, TV on.** The old rate was roughly one
  drop-out every few minutes to ~5 min, so ≥ ~20 are expected in 2 h
  without a fix [inference from the user's estimate].
- **Session 2, overnight ≥ 8 h, TV on and showing a moving picture.** The
  counters run unattended. If a phone or webcam that the user already owns
  can record the TV, recording lets the blacks be counted afterwards. No
  purchases.
- **Pass:**
  - **0 blacks** in session 1, and none in the recording or the morning
    check;
  - `diag` blank events, RX resets and TX resets = 0 (no RX-side outage);
  - USER1 errors 0 and `scans` 1/1/1;
  - any sink-HPD glitches, raw lock glitches or qualified events counted
    are recorded with their widths and times. They are suppressed causes,
    so the cause is identified.
- `sw/jtag/dropout_log.py soak-fix-*.jsonl` lists every event. Commit the
  logs to `docs/phases/data/`.

### 7.9 A/B order (after the new facts)

1. **New image, all fixes on** (session 1).
   - Drop-outs gone → step 2 (attribution).
   - Drop-outs persist with **all diag counters flat** → M10 (TX link) →
     step 3.
   - Drop-outs persist and coincide with diag events → that cause, which
     the fix did not cover. Report it; a new plan follows.
2. **Attribution, runtime and no reload**, ~1 h attended each: `--modes
   hpdq=0` (expect blacks again at each counted HPD glitch). Then `hpdq=1
   lockf=0 txsplit=0`. The counters show which suppressed cause occurred;
   the mode that brings the blacks back is the fix. Then the overnight soak
   with all on.
3. **TX link (M10):**
   - another HDMI OUT cable from those at hand, shortest;
   - 1080p30 or 720p60 at the source (half the rate): blacks gone → margin;
   - then the T4 MMCM-bandwidth build (a decision and a P&R).
4. **Toolchain A/B (secondary):** the `_fork.bit` of the same commit, one
   attended session, compared with `_orig`.
5. **Residual M11:** only if 1-3 leave blacks with flat counters and a good
   cable/rate result: load `build/h3/hdmi_passthrough_top_d2b13.bit` (no
   proxy, fixed `edid.hex`; same repeater path) for one session, to see
   whether the EDID the source sees changes its behaviour.

### 7.10 Effort and ETA (agent time; board time is the user's)

| Step | Effort |
|---|---|
| F1 HPD qualification + `hpd_seq` / `edid_proxy` benches + equivalence | ~2 h |
| F2/F3 `rx_rst_ctrl` + bench + repeater glitch test | ~3 h |
| F5 `hdmi_diag` + USER3 + `hdmi_status.py` (`--diag`, `--modes`, JSON) + `dropout_log.py` + bench | ~5 h |
| Full suite + docs (README, 03 docs, this file) | ~1.5 h |
| Build, original binary (one P&R, ~10-20 min) + timing review; fork build | ~1 h |
| **Total before the board** | **~1.5 working days** |
| Board: session 1 (2-3 h attended), overnight soak, attribution sessions | user: 1-3 days elapsed |
| T4 (MMCM bandwidth tables, build) only if needed | ~4 h + a P&R |

Checkpoint commits per fix, each with its benches.

### 7.11 Decisions for the user

1. Base: **master** (recommended) or 890a1d7.
2. Mode defaults at configuration: **all fixes on** (recommended); and
   `txresync` off.
3. `HPD_QUAL` = **50 ms** (recommended; 10-90 ms possible).
4. Accept F2's residual risk (an OSERDES not reset after a short real lock
   glitch), with `txresync` as the fallback.
5. Approve the two P&R runs (original, then fork) on the VM.
6. T4 (MMCM bandwidth) only on counter evidence: a later decision.
7. Whether the fixes go into the mode A top afterwards. F1-F3 apply there;
   F5 needs JTAG, so it is DEBUG builds only.

## 8. Implementation (2026-12-15, approved by the user)

### 8.1 Decisions applied

The user decided:

- base: master;
- `HPD_QUAL` = **99 ms**;
- **all fixes on at configuration**: hpdq, lockf, txsplit and diag, with
  txresync off but available at run time;
- passthrough P&R on the VM with the original nextpnr, and the fork as
  the A/B;
- T4 (MMCM bandwidth) held in reserve;
- the fixes go into mode A through the shared `hdmi_rx_board`.

### 8.2 What changed

| Change | Files |
|---|---|
| F1 sink HPD qualification: `sink_q` follows the synchronised pin after 99 ms stable; with `hpdq` the 200 ms drop and `edid_proxy` use it. BTN2/JTAG/replug/hold/autokick unchanged | `rtl/hdmi/hpd_seq.vh`, `hdmi_rx_board.v` |
| F2/F3 resets: `rx_rst_ctrl` (lockf = `cls_valid`, txsplit, txresync); `hdmi_tx_phy` on `tx_rst` | `rtl/hdmi/rx_rst_ctrl.v`, `hdmi_rx_board.v` |
| F5 diagnostics + mode bits on BSCANE2 USER3 (320 bits) | `rtl/hdmi/hdmi_diag.v`, `sw/jtag/hdmi_status.py` (`--diag`, `--diag-clear`, `--modes`, `diag_*` in JSON) |
| Timing of the passthrough build (clk_px): snapshot enable registered (`snap_go`, DEBUG only); RX core reset from a local register (`core_rst`) | `hdmi_rx_board.v` |
| `build.sh`: `OUT=` (keeps the known-good image in `build/hdmi/hdmi_passthrough_top/`), nextpnr choice documented | `rtl/hdmi/build.sh` |

Parameters (`hdmi_rx_board`):

- `HPD_QUAL` = 12,375,000 (99 ms);
- `FIX_MODES` = 4'b0111;
- `DIAG` = 1.

**Mode A** (`DEBUG = 0`) has no USER1 or USER2 chain, so **USER3 is free
there**. It gets the same `hdmi_diag` and the same fixes, through
`hdmi_rx_board`. `mode_a_top.v` changed only in its header comment.

### 8.3 Verification

- Targeted benches, then the full suite: `sim/hdmi/run.py`, 19 benches, all
  pass.
  - `hpd_seq` (new `sink_glitches`; the broken variant `HPDQ = 0` fails
    it);
  - `rx_rst_ctrl` (new, 3 tests);
  - `hdmi_diag` (new);
  - `repeater` (new `lock_glitch`: bit-exact across 2 ns and 1 µs LOCKED
    glitches with lockf; the old reset still blanks);
  - `rx_chain`, `island_e2e`, `audio_e2e` and the rest unchanged.
- `hpd_seq.vh` with `hpdq_en = 0` is proven equivalent to the old code
  (yosys `equiv_induct`, 32/32 `$equiv` cells).
- Not benched: the `hdmi_rx_board` glue (`snap_go`, `core_rst`, the
  muxes). There is no board-level bench. Both registers are one-clock
  delays of existing signals.
- `lane_align_eq.sh` not rerun: `rx_lane_align` is unchanged.
- **Bench note, pre-existing, not investigated.** In the `repeater` bench
  (WIN_LOG2 = 8), if the receive side leaves reset 8 clocks after the
  source, lanes 0/1 lock and then unlock repeatedly (eye 6 taps found, the
  lock monitor then sees errors). The bench now releases both together, as
  before `rx_rst_ctrl`. Reproduced with the old reset wiring by delaying
  only the RX start.
  - Likely an artefact of the 256-clock windows.
  - On the board the windows are 2^16 clocks and the RX start is
    arbitrary; the 2.6 h soak and every hot-plug relocked.
  - Worth a look later: an aligner whose lock depends on start phase
    would be a real problem [inference: not one].

### 8.4 Passthrough bitstream (original openXC7 nextpnr, seed 1)

| Run | clk_px (148.5) | sysclk (125) | Worst path | Fix |
|---|---|---|---|---|
| 1 (547ddd4) | 141.52 FAIL | 147.17 | `scnt == 0` decode → ~400-flop snapshot CE, 4.78 ns route | `snap_go` |
| 2 | 140.88 FAIL | 143.29 | `rx_rst_ctrl` reset_sync output → lane aligner `t` resets, 4.78 ns route | `core_rst` |
| 3 (0314962) | **162.23 PASS** | **132.75 PASS** | | |

Run 3, all clocks PASS:

- `tclk_g` 492.37 MHz;
- TCK USER1 / USER2 / USER3: 425.35 / 148.61 / 646.83 MHz.

Utilisation: LUT 14,486 (27 %), FF 12,195, CARRY4 890, 3 BSCAN.
`check_mmcm_drp.py`: class A matches.

**Image:** `build/h3/hdmi_passthrough_top_0314962_orig.bit`, sha256
`369d0320f542d1360e4f06c7cf9e4dad7816f8b20905decc7d8ad316e5e5ada6`. The
known-good 890a1d7 image stays in `build/hdmi/hdmi_passthrough_top/`.

**Fork A/B build** (pinned fork `pynq/opt/bin/nextpnr-himbaechel`, same RTL,
seed 1, `build/hdmi/pt_fix_fork/`): clk_px 144.26 MHz **FAIL**, sysclk
118.47 MHz **FAIL**, so there is no bitstream. Not pursued. The original-binary image
is the board image, as planned. The fork image, if wanted, needs its own
timing pass.

### 8.5 Mode A (synthesis only, `mode_a_top`, `CORE_DEFS='-DSAD_DSP -DPACC_DSP'`)

`build/areafix/cp29_dsp` (0314962) against `build/areafix/cp29_base_dsp`
(master before the fixes, 5db905a, worktree `build/areafix/wt_cp29_base`);
`top.xdc` written in both.

| | base | fixes | delta |
|---|---:|---:|---:|
| LUT | 33,728 | 34,111 | **+383** |
| FF | 30,098 | 30,845 | **+747** |
| CARRY4 | 3,223 | 3,290 | +67 |
| BSCANE2 / BUFG | 0 / 7 | 1 / 8 | +1 / +1 (TCK) |
| MUXF7 / MUXF8 | 37 / 3 | 53 / 8 | +16 / +5 |

Most of it is `hdmi_diag`: the 320-bit USER3 shift register and the
counters. With `DIAG = 0` mode A would carry only F1-F3: about 30 FF and
a few LUTs [inference, not synthesised].

**Depth per endpoint** (`rtl/h264/eval/fanout/wsta.py`, cells' `specify`
delays, no routing; DUMP comparison of the two synths):

- **Noise reference.** The unchanged encoder/front-end logic, 2,527
  common endpoints, moved −1,305 … +467 ps between the two synths: abc9
  re-mapping the whole flattened netlist. A separate control synth was not
  run; these unchanged endpoints serve as the control.
- **HDMI endpoints** (`b.*`, 525 common): 53 deeper, 81 shallower, at most
  +298 ps (`b.gp0_st_clr`, `edid_proxy` `sup_c` / `outm` write data:
  unchanged logic). Within the noise.
  - Worst HDMI endpoint 2,640 → 2,660 ps (`edid_proxy` `w`, unchanged).
  - `b.hpd_low`, the one existing endpoint whose logic F1 touches:
    1,862 → 1,862 ps.
  - Lane aligner `tap` / `t` / `st` 1,957 → 1,968 ps (unchanged logic).
- **New endpoints** are shallow:
  - `hdmi_diag` worst 1,948 ps;
  - `sq_cnt` 1,928 ps;
  - `sink_q` 1,633 ps;
  - `rx_rst_ctrl` 934 ps;
  - `core_rst` 303 ps.

  All are on clk_sys or clk_px, whose periods are 8.0 / 6.73 ns.
- Whole design worst: 5,200 → 5,231 ps, in the encoder (`u_s1.dbm`,
  unchanged logic).
- No endpoint on clk_px, clk_sys or tclk_g got deeper beyond noise.
  tclk_g logic is untouched.

### 8.6 Board procedure (user's host)

```bash
sha256sum build/h3/hdmi_passthrough_top_0314962_orig.bit    # 369d0320...e5ada6
openFPGALoader -c digilent build/h3/hdmi_passthrough_top_0314962_orig.bit
sw/jtag/hdmi_status.py                 # locked, eyes, EDID proxy ok; "diag:" line with modes hpdq=1 lockf=1 txsplit=1 txresync=0
sw/jtag/hdmi_status.py --hpd           # BTN2 equivalent: picture blanks and returns; --diag shows "drops by ... BTN2/JTAG 1"
sw/jtag/hdmi_status.py --diag-clear --clear
sw/jtag/hdmi_status.py --watch 5 --json > soak-fix-$(date +%F-%H%M).jsonl
```

In a second terminal, an Enter at every black on the TV:
`while read -r _; do date '+%s %T'; done | tee -a blackouts.txt`.

1. **Session 1:** 2-3 h attended, TV on. **Session 2:** overnight, TV on
   with a moving picture.
2. **Pass:**
   - no blacks;
   - `diag_blanks`, `diag_rx_resets`, `diag_tx_resets` and `diag_lane_unlocks`
     all 0;
   - USER1 errors 0.

   Any `diag_hpd_edges`, `diag_lock_lows` or qualified changes are causes
   the fixes absorbed: note their counts, shortest widths and times.
3. **Attribution** (no reload), if session 1 has no blacks: `--modes
   hpdq=0` for an attended hour, then `--modes hpdq=1,lockf=0,txsplit=0`.
   The mode whose removal brings the blacks back is the fix.
4. **Blacks persisting with all diag counters flat:** M10, the TX link.
   Try another HDMI OUT cable, then 1080p30/720p60 at the source (§7.9
   step 3).
5. The known-good reference stays `build/hdmi/hdmi_passthrough_top/hdmi_passthrough_top.bit`
   (890a1d7).

The same `--diag` / `--modes` commands work on a mode A bitstream over
JTAG (USER3 only). Use `--diag`: the plain reading needs USER1.

### 8.7 Not done

- **Fork image:** it fails timing, so there is none (above).
- **T4:** held in reserve.
- **Board-level bench:** none exists for the `hdmi_rx_board` glue.
- **`lane_align_eq.sh`:** not rerun (aligner unchanged).
- **Repeater-bench start-phase note (§8.3):** not investigated.
- **Mode A:** synthesis only; not placed on the VM. The orchestrator
  packages it.

### 8.x Fork vs original nextpnr on the 0314962 passthrough (orchestrator, 2026-12-15 ~20:30)

The fork's full flow failed timing on this code (clk_px 144.26, clk_sys 118.47 MHz) where the original passed
(162.23 / 132.75). Cross-check in `build/hdmi/tcx/` (`run.sh`, `run2.sh`): the original's seed-1 route reproduces
exactly (identical FASM); reloading a *routed* design aborts in both binaries (std::out_of_range in the JSON
reader), so the delay models could not be compared on identical routing. Routing the original's *placement*
(`placed_orig.json`) with the fork gives clk_px **173.97**, clk_sys **140.19**, tclk_g 526.04 MHz, all with the real
targets, better than the original's own full flow. So the fork's router and timing model are not what fails; the
difference is the fork's placement of this design (one seed, no regions). The original's own reload is not a
clean control: its reload times every clock at 100 MHz (151.61 / 141.44).

## 9. Mode A only: the over-driven output clock (2026-12-16)

**Observation (user):** no TV drop-outs with the passthrough-only images (all built with the original
nextpnr); drop-outs with every mode A image, idle or recording; a mode A recording made during drop-outs is clean
(`err_sticky` 0, lanes locked, no capture gaps). The input side is healthy; the fault is after the capture tap.

**Findings** (agents B, C, D; docs/phases/data/tx-{A,B,C,D}.md):
- The fork's placement of the repeater → OSERDES hop is not the cause: E7's routed hop (FASM trace, 0.69–1.76 ns)
  is no longer than in the known-good images, its CLK/CLKDIV routes are balanced and its IO tile settings identical.
  The hop was untimed in both nextpnrs (no OSERDESE2 timing in the chipdb; fixed on the fork branch).
- **DS187 (-1): FMAX_BUFG 464 MHz, FMAX_BUFIO 600, FMAX_BUFR 315; OSERDES DDR 950 Mb/s.** The x5 serial clock
  (742.5 MHz at 1080p60) ran on a BUFG, 60 % over its rating, in every image; a busy die (mode A) plausibly eats the
  remaining duty-cycle/jitter margin. This is the leading cause.
- `sink_hpd = 0` in the status words is the TV asserting HPD (active-low pin): normal.

**Changes (master):** B: TX clocks from their own LOW-bandwidth clock stage with an elastic buffer (48ac034); C: an
OREG stage before the OSERDES inputs, placed next to the pins (d3389ba); D: **HDMI OUT on bank 35's MMCM → BUFIO
(x5) + BUFR / 5 (x1)**, msys on the bank PLL, clk_core 71.43 MHz (84f494b); A's MMCM bandwidth tables are used by D.
hdmi_diag LITE (`DIAG = 2`) for mode A diagnostic images, with the TX clock status (963d8f6).

**Status:** cp36 (= cp35 + CAVLC) carries all of it; not yet on the board. Next: route it, then a TV soak in mode A
with `jtag_sw/hdmi_status.py --diag --watch 2 --json` logging the counters.
