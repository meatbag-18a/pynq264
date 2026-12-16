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
