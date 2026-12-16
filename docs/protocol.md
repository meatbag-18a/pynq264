# Board network protocol

**Status:** Phase 5 (F2/F3). Implemented by `sw/pump` (`ctrl.c`; `tss.c`, `mux.c`, `ts.c`,
`s302m.c`, `rtx.c`, `tsnet.c`; the Phase 0 test stream in `stream.c`, `tput.h`) and the
stdlib-only clients `tools/pumpctl.py` and `tools/udprecv.py`; `mirrorctl` (F4, Rust)
implements the PC side from this document. Host-tested end to end (`make pump-test`: the
board code built for the host, UDP loopback with injected loss); the board run is
`tools/p5_board_test.sh`. Mode A video (Phase 7: H.264 on PID 0x100, the mode A keys
below) is implemented on the PS side and host-tested with a model of the PL encoder
(`make pump-test`); the PL encoder and the board run come later. Mode B (JPEG-LS) framing
is added in Phase 8.

## Addressing

| What | Value |
|---|---|
| Board IPv4 | 192.168.2.254/24, no gateway, no DHCP (compiled in) |
| Board MAC | QSPI flash OTP if programmed, else locally administered (see `sw/pump/mac.h`); printed on the UART |
| Control | UDP port **5000** on the board |
| Stream | from board UDP port 5004 to **the IP address that sent `start`**, at the port given in `start` or `set port=` (default **5004**) |
| Also answered | ARP (requests for 192.168.2.254), ICMP echo (`ping`), UDP echo on port 7 (RFC 862) |

Everything else is dropped and counted (`net` on the UART). No fragments are sent or accepted.
All datagrams the board sends have DF set and fit one 1500-byte MTU frame (the Zynq-7000 GEM
has no jumbo frames), so the largest UDP payload is 1472 bytes.

## Control port (UDP 5000)

One command per datagram: printable ASCII, words separated by spaces, trailing CR/LF/spaces
ignored, at most 256 bytes. Every request gets one reply datagram, sent from port 5000 to the
request's source address and port. Replies start with `ok ` or `err `. A client should match
replies to requests (a late reply to an earlier request can arrive first; `pumpctl.py`
skips stray `ok keepalive` replies).

| Request | Reply | Effect |
|---|---|---|
| `status` | `ok status key=value ...` | none |
| `set key=value ...` | `ok set <all settings>` | change settings for the **next** `start` (all or nothing) |
| `start [port] [format]` | `ok start <ip>:<port> <format>` | stream to the sender's IP; `port` 1-65535 and `format` (`ts`, `rtx`, `test`) default to the settings; replaces a running stream (last `start` wins) |
| `stop` | `ok stop`, or `ok stop idle` | stop the stream (from any sender) |
| `keepalive` | `ok keepalive`; `err idle` if not streaming; `err not-owner` if from another IP | keeps the stream alive |
| `nack first [count] [first count ...]` | `ok nack queued=N expired=M` | rtx: re-send datagrams (below) |
| `help` | `ok help ...` | none |
| anything else | `err unknown-command` | none |

`start` arguments: an optional port number first, then an optional format word, e.g.
`start`, `start 6000`, `start rtx`, `start 6000 rtx`. Errors: `err bad-request` (empty, too
long, non-printable, malformed), `err bad-port`, `err bad-format`, `err link-down` (no
Ethernet link), `err busy uart-test` (a UART `tput` test is running), and from the audio
source: `err pl-not-configured`, `err pl-level-shifters-off`, `err no-capture-design`,
`err capture-version` (with `source=pl`).

### Settings (`set`)

| Key | Values | Default | Meaning |
|---|---|---|---|
| `port` | 1-65535 | 5004 | stream destination port |
| `format` | `ts`, `rtx`, `test` | `ts` | stream format (below) |
| `source` | `synth`, `pl` | `synth` | audio: pump's synthetic generator, or the PL capture engine (needs the capture bitstream) |
| `ts_rate` | 3500000-900000000 | 4000000 | constant TS rate in bit/s (TS packets incl. null padding; the UDP payload rate is the same for `ts`, +1.2 % for `rtx`). Audio-only mode; mode A derives its TS rate from `bitrate` |
| `rtx_mbps` | 1-1000 | 300 | limit on retransmitted UDP payload, Mb/s |
| `delay_ms` | 10-2000, `auto` | `auto` | PCR delay behind the capture clock (decoder buffering headroom); `auto` = 100 ms audio only, 500 ms mode A |
| `synth_fs` | 32000, 44100, 48000 | 48000 | synthetic source sample rate |
| `mode` | `audio`, `a` | `audio` | `audio`: the Phase 5 audio-only TS; `a`: H.264 + audio (needs the mode A bitstream and `source=pl`, else `start` answers `err no-encoder-design`, `err mode-a-needs-source-pl`, ...). `b` is refused while mode B is parked. The default becomes `a` once the encoder bitstream exists |
| `bitrate` | 1000000-240000000, also `240M`, `500k` | 240000000 | mode A video rate in bit/s (the H.264 elementary stream, Level 5.1 MaxBR): the CBR target, or the VBR cap |
| `rc` | `cbr`, `vbr` | `cbr` | rate control: constant bitrate (null-padded), or capped VBR (null packets left out on the wire) |
| `qp_min`, `qp_max` | 0-51, `qp_min` ≤ `qp_max` | 10, 51 | QP limits; `qp_min` is the quality floor (and the VBR quality target) |
| `idr` | 1-600 | 10 | IDR interval in frames (1 = all intra) |
| `range` | `full`, `limited` | `full` | colour range signalled in the SPS VUI (`video_full_range_flag`) and used by the PL colour converter |
| `frames` | `half`, `all` | `half` | mode A frame rate for 50/60 fps sources: `half` encodes every second frame (1080p30, the Phase 7 target), `all` every frame (1080p60/50; encoder `FE_CFG[1]`) |
| `in_range` | `auto`, `full`, `limited` | `auto` | mode A input range: `auto` takes it from the source's AVI InfoFrame (CEA-861: RGB with Q = 0 on a CE format such as 1080p60 is limited; YCbCr: YQ = 1 full, else limited); `full` / `limited` override that for RGB and YCbCr input, e.g. a PC that sends full-range RGB without signalling it (encoder `FE_CFG[3:2]`). `range` is the output range |

Errors: `err bad-key`, `err bad-value <key>`, `err bad-request`. Settings are kept until pump
restarts and are listed at the end of every `status` reply.

### Keepalive

The stream stops when **nothing has arrived from the streaming peer's IP address for 5 s**
(`CTRL_TIMEOUT_MS`). Any request from that address counts, including `nack` and `status`.
Clients send `keepalive` every **1 s**, so up to four in a row may be lost. The source port of
the requests doesn't matter (a client may use one socket for keepalives and another for
NACKs).

### `status` keys

Clients must ignore unknown keys; more will be added.

| Key | Meaning |
|---|---|
| `build` | pump's `git describe` |
| `ip`, `mac` | board addresses |
| `link` | `up` / `down`; `speed` 10/100/1000; `duplex` full/half |
| `uptime_s` | seconds since pump started |
| `rx_frames`, `tx_frames` | GEM frame counts (software) |
| `streaming` | 0 idle, 1 streaming (2: test stream waiting for ARP) |
| MPEG-TS stream (current or last): | |
| `dst`, `format`, `seq` | destination, `ts`/`rtx`, next sequence number |
| `bytes`, `mbps` | UDP payload bytes sent (incl. re-sends) and the average rate |
| `dgrams`, `ts_pkts`, `null_pkts` | datagrams (first sends), TS packets, null packets |
| `aud_blocks`, `aud_samples`, `aud_hz` | audio blocks/samples muxed, current rate |
| `aud_late`, `aud_lead_ms` | blocks whose PTS was already behind the PCR (should be 0); smallest PTS − PCR |
| `aud_skipped`, `aud_disc`, `aud_seq_gaps` | blocks skipped (fs not 32/44.1/48 kHz), discontinuity flags, block sequence gaps |
| `aud_silence_blocks`, `aud_silence_jumps` | mode A: silence PES the board made while the source sent no audio (192 samples each, gap fills shorter; not in `aud_blocks`); real audio after silence that did not continue it (overlap > 2 ticks or a gap > 1 s; should be 0) |
| `pcrs`, `behind_ms` | PCRs sent; largest scheduling lag of the sender |
| `tx_fail` | datagrams not queued (GEM ring) |
| `rtx_window` | datagrams that can currently be re-sent |
| `nacks`, `nack_dgrams`, `resent`, `expired`, `rtx_qfull` | NACK ranges received, datagrams asked for, re-sent, outside the window, not queued (queue full) |
| `cap_src`, `cap_fs`, `cap_blocks`, `cap_dropped_blocks` | audio source; synthetic rate; blocks read; blocks dropped (ring full) |
| `cap_hdr_mismatch`, `cap_bad_index`, `cap_pl_dropped`, `cap_axi_err`, `cap_clock` | PL source: ring header ≠ index, unusable index entries, blocks the PL dropped, HP0 errors, PTS clock locked |
| `ts_rate_used`, `delay_ms_used` | the TS rate and PCR delay of the stream (mode A derives both) |
| mode A: `v_aus`, `v_late`, `v_lead_ms`, `null_dropped` | access units muxed; AUs whose last packet left after their PTS (should be 0); smallest PTS − PCR at an AU's last packet; VBR: null packets left out |
| mode A: `v_frames`, `v_idrs`, `v_err`, `v_dropped_in`, `v_bytes` | frames from the encoder, IDRs, aborted frames, input frames the PL dropped, slice bytes |
| mode A: `qp`, `qp_avg`, `qp_lo`, `qp_hi` | last QP written, mean and range of the QPs used |
| mode A: `rc_fill_kbit`, `rc_buf_kbit`, `rc_max_fill_kbit`, `rc_pad_pct`, `rc_capped`, `rc_floor`, `rc_overflow` | rate control: virtual buffer fill, size and peak; budget left unused (padding) in %; frames raised by the frame cap / buffer room, at `qp_min`, over the buffer |
| mode A: `v_max_cycles`, `enc_frames`, `enc_drop_in`, `enc_aborts`, `enc_axi_err`, `enc_fill` | encoder: largest frame time in core cycles; the PL's counters (docs/encoder-interface.md) |
| mode A: `fe_err`, `fe_in`, `fe_in_range`, `fe_mbs` | video front end (FE_STATUS): sticky errors; the input format of the last frame taken, `rgb`/`ycbcr` and `full`/`limited`, i.e. the colour conversion used (from the source's AVI InfoFrame, CEA-861 defaults); its size in macroblocks |
| test stream: `dst`, `len`, `seq`, `bytes`, `mbps`, `last_mbps` | as in Phase 0 |
| then the settings | `port format source ts_rate rtx_mbps delay_ms synth_fs mode bitrate rc qp_min qp_max idr range` |

## Stream formats

Both MPEG-TS formats carry the same TS (next section); only the datagram framing differs.

### `ts`: plain MPEG-TS over UDP

Each datagram's UDP payload is **7 × 188-byte TS packets** (1316 bytes), nothing else. Any
`ffmpeg -i udp://@:5004` or VLC can receive it. No retransmission: a lost datagram is lost
(shows as continuity-counter errors and an audio gap).

### `rtx`: MPEG-TS with sequence numbers and NACK retransmission

Each datagram is a 16-byte header, then 7 TS packets (1332 bytes):

| Offset | Size | Field (big-endian) |
|---|---|---|
| 0 | 4 | magic `PMTS` (0x504D5453) |
| 4 | 1 | version: 1 |
| 5 | 1 | flags: bit 0 = this is a retransmission; other bits 0 (ignore) |
| 6 | 2 | header length: 16 (receivers skip this many bytes; later versions may append fields) |
| 8 | 4 | sequence number: 0 for the first datagram of each `start`, +1 per new datagram, wraps at 2³² |
| 12 | 4 | stream id: random per `start` (ignore datagrams of another id) |
| 16 | 1316 | 7 TS packets |

A retransmission is byte-identical to the original apart from the flag.

**Receiver** (`tools/udprecv.py`, `mirrorctl`): track the highest sequence number seen; a jump
means the skipped numbers are missing (datagrams are not reordered on a direct cable, so a
gap is a loss). NACK them at once to the board's control port, from the streaming peer's IP
(any source port): `nack <first> [<count>]`, or several ranges `nack f1 c1 f2 c2 ...` (up to
16 ranges per request; `count` defaults to 1, count 0 is ignored). Re-NACK what is still
missing every ~40 ms; give up on a datagram after ~1.5 s (or when the reply says it
expired). Write the TS in sequence order, holding datagrams that arrived after a gap until
the gap is filled or given up; the result is exactly the board's TS. A recording ends between
datagrams, usually inside a PES: a receiver that writes a file should drop that incomplete
last PES (mirrorctl does), or ffmpeg reports the last 302M frame as invalid. The first datagrams of
a stream are numbered from 0: a receiver whose first datagram has a small number NACKs the
ones before it too. To end a recording cleanly, stop accepting new sequence numbers, wait
until the missing ones are recovered, then send `stop` (re-sends stop with the stream).

**Board:** every datagram's TS bytes stay in a DDR slot (`DGRAM_BASE`, 49152 slots × 1344 B,
63 MB) until the slot is reused 49152 datagrams later. The newest 48128 datagrams (the slots
minus a guard of 1024 for frames still queued in the GEM) can be re-sent: **2.1 s at
240 Mb/s of TS**, 0.56 s at 900 Mb/s, ~127 s at the 4 Mb/s audio-only default. A NACK queues
the part of each range inside that window (`queued`), the rest counts as `expired` (also
numbers not sent yet). The queue holds 64 ranges; more are refused (`rtx_qfull`, the
receiver re-NACKs). Re-sends go out after the due first sends, zero-copy (a new 58-byte
header + a descriptor pointing at the slot), limited to `rtx_mbps` (token bucket, 90 KB
burst). A lost NACK or a lost re-send is the receiver's to repeat. NACKs only work while
the stream runs, from the streaming peer, in `rtx` format (`err idle`, `err not-owner`,
`err not-rtx`).

### `test`: Phase 0 throughput stream

`start [port] test` sends the Phase 0 pattern stream (1472-byte datagrams as fast as the
link takes them; `tools/pumpctl.py run --format test` measures it):

| Offset | Size | Field (big-endian) |
|---|---|---|
| 0 | 4 | magic `PMP1` (0x504D5031) |
| 4 | 4 | sequence number, from 0 for each stream |
| 8 | 4 | offset of the following bytes in the pattern area |
| 12 | 4 | board time in microseconds (low 32 bits) |
| 16 | len - 16 | pattern bytes `[offset, offset + len - 16)` |

Pattern: little-endian 32-bit words, word *i* = *i* × 0x9E3779B1 mod 2³², 1 MB area, offsets
advance by the payload length rounded up to 4 and wrap.

## MPEG-TS (formats `ts` and `rtx`)

ISO/IEC 13818-1 transport stream, **constant rate** (`ts_rate`, padded with null packets).

| PID | Content |
|---|---|
| 0x0000 | PAT: transport_stream_id 1, program 1 → PMT PID 0x1000; every 100 ms |
| 0x1000 | PMT: program 1, PCR_PID 0x0101; mode A: the H.264 stream (stream_type 0x1B, PID 0x0100, no descriptors) first; then the audio stream (below); every 100 ms and before the first PES at a new sample rate (version + 1) |
| 0x0100 | H.264 video (mode A) |
| 0x0101 | audio, SMPTE 302M, and the PCR |
| 0x1FFF | null packets |

**Audio stream:** stream_type 0x06 (PES private data) with a registration descriptor
`BSSD` (tag 0x05) = SMPTE 302M, as ffmpeg writes and reads it; plus a user-private
descriptor, tag 0xE5, length 8: `PMAI` + the sample rate in Hz (u32), for a receiver to know
a 32/44.1 kHz source (below). PES: stream_id 0xBD (private_stream_1), PES_packet_length set,
data_alignment_indicator 1, PTS only. **One PES per audio block** (the PL's blocks: 192
samples = 4 ms at 48 kHz; shorter after a discontinuity), PTS = the block's PTS from the PL
(90 kHz, first sample), unchanged.

**Video (mode A):** one PES per access unit: stream_id 0xE0, PES_packet_length 0
(unbounded, as ISO/IEC 13818-1 allows for video in a TS), data_alignment_indicator 1,
**PTS only** (no B frames: DTS = PTS, so it is left out, as ffmpeg does), PTS = the frame's
90 kHz capture time from the PL (first active pixel), 0-3 PES header stuffing bytes (they
keep the slice bytes word-aligned in the packets). The access unit is an access unit
delimiter (NAL 9, ISO/IEC 13818-1 2.14 requires one), then for an IDR the SPS and PPS,
then the encoder's slice NAL (Annex B start codes). The first TS packet of an IDR access
unit has an adaptation field with **random_access_indicator = 1**; the last packet of each
access unit is padded by adaptation-field stuffing. Video packets have lower priority than
PAT/PMT, audio and a due PCR-only packet, higher than null packets.

**SPS/PPS** (pump's `h264hdr.c` = `sim/hardh264/h264hdr.py`): Baseline with
constraint_set0/1 (Constrained Baseline), level_idc 51, POC type 2, num_ref_frames 1,
frame cropping to the displayed size (1920×1080: 8 rows), VUI with video_format 5,
`video_full_range_flag` (`range`), colour description BT.709 (primaries, transfer, matrix
= 1), chroma_loc_info with chroma_sample_loc_type 1 for both fields (the front end's 4:2:0
chroma is the mean of each 2 × 2 block, so it sits at the block's centre; ffprobe:
`chroma_location=center`; always on, no control key: `docs/phases/data/chroma-siting.md`);
PPS: CAVLC, pic_init_qp 26, deblocking_filter_control_present_flag 1 (the slices
disable the loop filter).

**SMPTE 302M payload:** a 4-byte AES3 header (audio_packet_size = 7 × samples, 16 bits;
number_channels 0 = 2 channels; channel_identification 0; bits_per_sample 2 = 24 bit;
alignment 0), then 7 bytes per stereo sample: as one bit string, MSB first, the left sample
bits 0..23 (LSB first), its V U C F bits, the right sample bits 0..23, its V U C F. F = 1 on
the sample that carries the IEC 60958 block start (B); V = the source's V, or 1 when the HDMI
decoder flagged a parity or ECC error; U and C as received. Byte-identical to ffmpeg's s302m
encoder for the same samples (`ts_model.py --ffmpeg-check`); ffmpeg's decoder ignores
V/U/C/F.

**Silence (mode A):** an HDMI source sends no audio while it has nothing to play (e.g. a
still image), so the board makes the audio itself then: when no audio block has arrived for
100 ms (at most half of `delay_ms`) after the end of the last audio PES, it sends 302M PES of
digital silence on the normal cadence (192 samples, PTS continuing the last PES
sample-exactly on the PL's PTS clock; all samples 0, V = U = 0, C = a consumer channel
status block with the rate, F on each PES's first sample), at the current PMT rate (the last
real rate, else 48 kHz). When audio arrives again, the gap between the silence and the first
real block's PTS is filled with silence (whole samples), then the real blocks follow
unchanged; a different rate makes a new PMT version first, as any rate change. So the
audio track is continuous from the stream's start, PTS increasing, without discontinuity
flags. Audio-only streams send no silence.

**PCR** (base, extension 0) on PID 0x0101 in both modes (decision, Phase 7: one rule for
audio-only and mode A, the PCR spacing does not depend on the video's packet bursts, and
the PCR-only fallback already covers missing audio; any PID of the program may carry it), in an audio packet once ≥ 20 ms have passed since
the last one, or in an adaptation-only packet after 30 ms without an audio packet (so also
without audio), i.e. ≤ ~30 ms apart. PCR = the packet's time − `delay_ms`, where packet *k* of a
stream has the time t0 + k × 1504 / ts_rate s and t0 is the 90 kHz capture clock (the PL's PTS
clock) at the start: the PCR follows the byte position exactly at the constant rate and is
in the same time base as the PTS. Audio blocks reach the mux ~4 ms after their PTS, so
PTS − PCR ≈ `delay_ms` − 4 ms (`aud_lead_ms`). The board sends each datagram once its time
has come, so the stream leaves at `ts_rate` on average.

**Rates:** 2-channel 24-bit audio at 48 kHz needs ~3.04 Mb/s of TS (8 packets per 4 ms
block + PSI + PCR), hence the 3.5 Mb/s minimum. Mode A: TS rate = `bitrate` × (1 + 1/46
(TS headers) + 1/100 (headroom)) + 72 kb/s (per-frame PES/AUD/SPS/PPS/stuffing) + 3.4 Mb/s
(audio, PSI, PCR): 251.1 Mb/s at 240 Mb/s, 24.1 Mb/s at 20 Mb/s (`status`: `ts_rate_used`).
CBR: the TS goes out at exactly that rate, null-padded; the rate control holds the video
at `bitrate` (padding only where the QP sits at `qp_min` or the scene-cut guard). VBR:
null packets are left out of the datagrams (a datagram still spans at most 10 ms of packet
time), so the wire rate follows the content; the PCRs keep their exact packet times.

**Mode A timing:** the rate control's buffer is `delay_ms` − 100 ms (capture + encode
latency) of `bitrate` (400 ms with `auto`), so an access unit leaves the board before its
PTS reaches the receiver's PCR clock; `v_late` counts violations.

**Sample rates other than 48 kHz.** SMPTE 302M is defined at 48 kHz only, and ffmpeg's s302m
decoder always reports 48000 Hz (its encoder resamples anything else to 48 kHz). The EDID
offers 32/44.1/48 kHz. Decision (F2, for the user to confirm): **no resampling**; a 32 or
44.1 kHz source is sent as 302M with its true PTS, and the true rate is signalled in the PMT
(PMAI descriptor, version change at a rate change) and in `status` (`aud_hz`). Decoded by a
stock ffmpeg it is labelled 48000 Hz (plays ~9 % / 50 % fast, samples bit-exact), so
`mirrorctl` must relabel it without resampling: `-af asetrate=R,asetpts=PTS*R/48000` before
encoding to FLAC (R from the PMAI descriptor). `asetrate` alone also stretches the timestamps
by 48000/R with ffmpeg 7.1 (a 5.0 s recording at 44.1 kHz came out 5.436 s long, with gaps);
`asetpts=PTS*R/48000` keeps the board's timestamps, including real gaps from lost datagrams. Alternatives
considered: Blu-ray LPCM (stream_type 0x80, `HDMV`) supports 48/96/192 kHz only in ffmpeg,
and there is no other LPCM-in-TS format ffmpeg reads at 44.1 kHz. Blocks with an unknown or
other rate (fs code 0, 88.2 kHz and up) are skipped and counted (`aud_skipped`).

## Examples

```
$ python3 tools/pumpctl.py set ts_rate=4000000 synth_fs=48000
ok set port=5004 format=ts source=synth ts_rate=4000000 rtx_mbps=300 delay_ms=auto synth_fs=48000 mode=audio bitrate=240000000 rc=cbr qp_min=10 qp_max=51 idr=10 range=full frames=half in_range=auto
$ python3 tools/pumpctl.py run --format rtx --seconds 20 --out rec.ts
ok start 192.168.2.100:5004 rtx
...
rtx: 7520 datagrams, ...; rtx: ... retransmissions received 0, recovered 0, UNRECOVERED 0, ...
$ ffmpeg -i rec.ts -c:a flac rec.mkv
```

Wire, rtx, a loss of datagram 1041:

```
board -> PC:5004    PMTS v1 flags 0 seq 1040 ...      (1332 bytes)
board -> PC:5004    PMTS v1 flags 0 seq 1042 ...      (1041 lost)
PC -> board:5000    nack 1041 1
board -> PC         ok nack queued=1 expired=0
board -> PC:5004    PMTS v1 flags 1 seq 1041 ...      (re-sent from the DDR slot)
```

Mode A (with the encoder bitstream; source=pl locks the mux clock to the PL's PTS counter):

```
$ python3 tools/pumpctl.py set mode=a source=pl bitrate=240M rc=cbr idr=10 range=full
$ python3 tools/pumpctl.py run --format rtx --seconds 20 --out rec.ts
$ python3 sw/pump/test/check_ts.py rec.ts --no-synth --video --ffmpeg
```

Plain TS for a player: `python3 tools/pumpctl.py start --format ts` (keeps it alive) and
`ffplay udp://@:5004` (or `ffmpeg -i udp://@:5004?fifo_size=1000000 -c copy rec.ts`).
