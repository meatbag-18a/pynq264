Phase 5 exit on the board, 2026-12-11 ~06:00, run by the orchestrator from the dev VM (user AFK).
Source: Hades Canyon NUC (AMD) playing music into HDMI IN at 1080p60, 44.1 kHz; TV off.

1. Capture top (2aeca90, hdmi_capture_top.bit sha256 a195e849...): `jtag/bringup.sh capture 2 build/jtag/cap`
   (preceded by halting CPU0 and clearing GEM0 net_ctrl over the AHB-AP, since pump had been running).
   - Gate A v3, capture magic OK; PTS-now 89971 Hz over 1005 ms (expect ~90000).
   - audio present 1.0 s after load; 2 s captured: 460 blocks, 88255 frames, fs code 2 (44.1 kHz),
     audio FIFO dropped 0, ECC 0, parity 0, drop_ring 0, drop_idx 0, axi_err 0, skip 112.
   - cap.wav: pcm_s24le 44100 Hz 2 ch 2.001 s; peak -29.3 dB, RMS -40.4 dB, zero-crossing rate 0.035 / 0.042
     (music, genuine stereo).
   - checker printed CAPTURE FAIL only on PTS-step tolerance: steps 390/393 vs 391.8 expected (+-1 allowed).
     That is +-2 ticks (+-22 us) of real-source jitter (HDMI audio packets arrive in blanking bursts;
     a 1080p line is 14.8 us). The tolerance is too tight for real sources, not a fault.
   Details: capture-top.txt.

2. pump (F2/F3 e0dadb0, built at 2aeca90) loaded with `jtag/bringup.sh pump` onto the capture design,
   `mirrorctl set source=pl`, then
   `mirrorctl record build/p5exit/nuc.mkv --seconds 20 --drop 0.01 --ts build/p5exit/nuc.ts`:
   stream: rtx format, 20.00 s, 10125864 UDP payload bytes (4.05 Mb/s), 53207 TS packets, CC errors 0,
           78 dropped here on purpose (--drop)
   rtx: lost 77, recovered 77, UNRECOVERED 0, max recovery 44 ms; delivered 7601 of 7601 (100.0000 %)
   audio: 44100 Hz (PMT PMAI descriptor); wrote nuc.mkv (FLAC, 44100 Hz)
   board: aud_hz=44100 aud_late=0 aud_skipped=0 aud_disc=1 (first block) aud_seq_gaps=0 tx_fail=0 expired=0
          cap_src=pl cap_blocks=4596
   ffprobe nuc.mkv: flac 44100 Hz 2 ch 24 bit, duration 20.002 s; peak -22.5 dB, RMS -34.4 dB.
   ffmpeg decode of nuc.ts: 1 "s302m frame has invalid header": the LAST PES (1266 bytes instead of 1348),
   cut by the stop mid-block; the other 4594 PES decode. Cosmetic: stop on a PES boundary (mirrorctl) or
   finish the open block before stopping (pump).
   check_ts.py --no-synth reports "F bit" errors: its rule (F on the first sample of every PES) holds for
   the synthetic source only; a real source's 192-frame AES3 blocks are not aligned to our PES blocks, and
   302M/ffmpeg do not require it. Checker needs a real-source mode.

Result: Phase 5 exit (relaxed, PLAN.md 13): mirrorctl records the board's real HDMI audio to MKV/FLAC,
intact, correct rate, with loss recovery. MET.

Follow-up (fb335e6, mirrorctl ends on a PES boundary; check_ts.py real-source mode), same board session:
   mirrorctl record nuc2.mkv --seconds 10 --drop 0.01 --ts nuc2.ts:
   end: trimmed the incomplete last PES (7 TS packets); rtx lost 31, recovered 31, delivered 3801/3801;
   audio 44100 Hz. check_ts.py --no-synth --ffmpeg --strict-end nuc2.ts: PASS (F bits every 192 frames,
   ends on a PES boundary, ffmpeg decode silent). ffmpeg decode of nuc2.mkv: 0 errors.
   check_ts.py --no-synth --ffmpeg on the first recording nuc.ts: PASS.

Current bitstreams after F1's timing fixes (890a1d7), same session (~06:30):
- hdmi_capture_top f6cb926a...: `jtag/bringup.sh capture 2` (GEM0 stopped first): CAPTURE PASS: 460 blocks,
  44.1 kHz, drops 0, ECC/parity 0, axi_err 0, PTS rate 1.000011, largest step deviation 1.8 ticks,
  PTS-now 90162 Hz, skip 113 (rest of the open block). Passthrough inside it: 1080p60, 0 errors, eyes 7/8/7.
- hdmi_passthrough_top ba3a4533...: loaded after halt + ps7_pre_config (CPU debug still healthy afterwards):
  1080p60 locked, 0 errors, eyes 7/7/7, audio 44.1 kHz decoded. EDID proxy: "no monitor (NAK), serving
  edid.hex (fallback)" -- correct, the TV was off. Overnight soak started on this bitstream:
  data/soak-1080p60-890a1d7.jsonl.
Earlier 11-min soak on b41bd8e (data/soak-1080p60.jsonl): 0 symbol errors, 0 relocks, audio clean.
