# Phase 7 results

## mirrorctl

The PC side of mode A: `mirrorctl record --video copy|x265`, `--later`, `transcode`,
`view` and `record --view` (`mirrorctl/README.md`). **Tested on the VM with synthetic TS,
not with the board.**

### What it does
- **Copy (default):** the board's H.264 goes into the MKV unchanged, with the FLAC audio.
  - The file starts at the first access unit that has the random-access indicator (or an
    IDR slice) and an SPS. The last PAT/PMT are put in front, and the audio starts at its
    next PES.
  - At an audio rate change, the new file keeps all its audio and drops video until the
    next IDR.
  - Timestamps are the TS PTS, so A/V sync is the board's.
- **Colour tags:** mirrorctl parses the SPS VUI itself (`src/h264.rs`). It tags the MKV
  with the range (full unless the VUI says limited) and the primaries/transfer/matrix
  (BT.709 unless the VUI says otherwise).
  - ffmpeg 7.1 honours `-color_range` etc. with `-c:v copy`.
  - With x265, the same values reach the HEVC VUI through ffmpeg's libx265 wrapper.
- **End of a recording:** a video PES has PES_packet_length 0, so `PesTail` holds the
  frame in progress until the next one starts. The last, possibly cut, frame is dropped.
  - `PesTail` now keeps an offset instead of copying the held buffer per datagram, which
    would have been O(frame size) per datagram at 240 Mb/s.
- **x265:** `--crf` (default 18) or `--bitrate`, plus `--preset` and `--x265-params`.
  - If ffmpeg falls behind, mirrorctl warns from 64 MB queued, pointing at `--later` and
    faster presets. It stops cleanly at `--max-backlog-mb` (2048).
  - **`--later`:** records a copy to `OUT.src.mkv` and writes `OUT.transcode.sh` (`.cmd`
    on Windows), which runs `mirrorctl transcode` (ffprobe's colour tags; audio copied).
    The fallback is chosen up front, not switched mid-recording: a mid-recording switch
    would split the file at a non-IDR point.
- **View:** pipes the received TS into mpv, or into ffplay if mpv is missing
  (`--player` overrides), with low-latency options and 32/44.1 kHz relabelled.
  - The player has its own queue: past 32 MB, data for it is dropped, so it never holds
    up a recording.
- **Exit status 3** now also covers continuity-counter errors. The summary lists them per
  PID.

### Tests (dev VM: ffmpeg 7.1.6 with libx264/libx265, Debian 13)
- `cargo test`: 40 unit tests, all pass. They cover:
  - the SPS parser on x264 SPSs (full range; limited 1080p with cropping; no
    video_signal_type);
  - the IDR gate (start mid-GOP, IDR found without RAI, the later-file video-only mode,
    audio-only passthrough);
  - `PesTail` with unbounded video PES, and its compaction;
  - the ffmpeg, x265, transcode and player arguments.
- `mirrorctl/tests/loopback_video.sh`: **PASS**.
  - The sources are synthetic mode-A TS from ffmpeg: testsrc2 H.264 Baseline with IDR
    every 10 frames, repeat SPS/PPS, RAI, BT.709; PID 0x100. Audio is a seeded noise
    source as 24-bit SMPTE 302M on PID 0x101.
  - `tests/fakeboard.py` speaks the control protocol and streams `ts`/`rtx` with NACKs.

  | Case | Result |
  |---|---|
  | copy, `ts`, joined mid-GOP | starts at the next IDR (7 frames skipped); 69 frames bit-exact (NAL units and decoded MD5s); audio sample-exact; A/V offset equal (−16.0 ms both) |
  | copy, 1920x1080, `rtx`, 12 datagrams dropped | 12 recovered; bit-exact; sample-exact |
  | copy, limited-range source | Matroska Range = 1 (limited), BT.709 1/1/1 |
  | x265 `--crf 28 --preset ultrafast` | HEVC VUI pc/bt709; Range = 2; PSNR 41.2 dB, luma slope 0.999 against the source (no level conversion) |
  | the checker on a deliberately squeezed x265 file | FAIL as intended (slope 0.858, 28.2 dB) |
  | x265 `--bitrate 2M --later` | copy bit-exact, script written; running it gives HEVC pc/bt709, 49.9 dB |
  | `record --view` / `view` (stand-in player) | the player got the whole TS (h264 + s302m); the recording stayed bit-exact |
  | broken: one video TS packet removed | `CC errors 1 (PID 0x0100: 1)`, exit 3; `check_video.py` FAILs (not bit-exact, frame MD5s differ) |
- `mirrorctl/tests/loopback.sh` (audio, pumphost): **PASS**, all six cases.
  - It was run against the committed `sw/pump` (HEAD). The working tree's in-progress
    pump video changes did not link in that script at the time (`h264_aud` is missing from
    its source list).

### Not tested here (recording PC, with the board)
- mpv: it is not installed on the VM, so the mpv arguments are untested. ffplay was
  started headless (SDL dummy) and ran.
- Real-time x265 speed at 1080p30, and the backlog warning and stop under real load.
- 240 Mb/s through the whole chain, and A/V sync over an hour (Phase 7 exit criteria).
