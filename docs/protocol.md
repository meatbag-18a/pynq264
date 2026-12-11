# Board network protocol

**Status:** Phase 5 (F2/F3). Implemented by `sw/pump` (`ctrl.c`; `tss.c`, `mux.c`, `ts.c`,
`s302m.c`, `rtx.c`, `tsnet.c`; the Phase 0 test stream in `stream.c`, `tput.h`) and the
stdlib-only clients `tools/pumpctl.py` and `tools/udprecv.py`; `mirrorctl` (F4, Rust)
implements the PC side from this document. Host-tested end to end (`make pump-test`: the
board code built for the host, UDP loopback with injected loss); the board run is
`tools/p5_board_test.sh`. Mode B (JPEG-LS) framing is added in Phase 8; video PIDs in
Phase 7.

## Addressing

| What | Value |
|---|---|
| Board IPv4 | 192.168.1.254/24, no gateway, no DHCP (compiled in) |
| Board MAC | QSPI flash OTP if programmed, else locally administered (see `sw/pump/mac.h`); printed on the UART |
| Control | UDP port **5000** on the board |
| Stream | from board UDP port 5004 to **the IP address that sent `start`**, at the port given in `start` or `set port=` (default **5004**) |
| Also answered | ARP (requests for 192.168.1.254), ICMP echo (`ping`), UDP echo on port 7 (RFC 862) |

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
| `ts_rate` | 3500000-900000000 | 4000000 | constant TS rate in bit/s (TS packets incl. null padding; the UDP payload rate is the same for `ts`, +1.2 % for `rtx`) |
| `rtx_mbps` | 1-1000 | 300 | limit on retransmitted UDP payload, Mb/s |
| `delay_ms` | 10-2000 | 100 | PCR delay behind the capture clock (decoder buffering headroom) |
| `synth_fs` | 32000, 44100, 48000 | 48000 | synthetic source sample rate |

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
| `pcrs`, `behind_ms` | PCRs sent; largest scheduling lag of the sender |
| `tx_fail` | datagrams not queued (GEM ring) |
| `rtx_window` | datagrams that can currently be re-sent |
| `nacks`, `nack_dgrams`, `resent`, `expired`, `rtx_qfull` | NACK ranges received, datagrams asked for, re-sent, outside the window, not queued (queue full) |
| `cap_src`, `cap_fs`, `cap_blocks`, `cap_dropped_blocks` | audio source; synthetic rate; blocks read; blocks dropped (ring full) |
| `cap_hdr_mismatch`, `cap_bad_index`, `cap_pl_dropped`, `cap_axi_err`, `cap_clock` | PL source: ring header ≠ index, unusable index entries, blocks the PL dropped, HP0 errors, PTS clock locked |
| test stream: `dst`, `len`, `seq`, `bytes`, `mbps`, `last_mbps` | as in Phase 0 |
| then the settings | `port format source ts_rate rtx_mbps delay_ms synth_fs` |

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
| 0x1000 | PMT: program 1, PCR_PID 0x0101, one stream (below); every 100 ms and before the first PES at a new sample rate (version + 1) |
| 0x0100 | reserved for H.264 video (Phase 7) |
| 0x0101 | audio, SMPTE 302M, and the PCR |
| 0x1FFF | null packets |

**Audio stream:** stream_type 0x06 (PES private data) with a registration descriptor
`BSSD` (tag 0x05) = SMPTE 302M, as ffmpeg writes and reads it; plus a user-private
descriptor, tag 0xE5, length 8: `PMAI` + the sample rate in Hz (u32), for a receiver to know
a 32/44.1 kHz source (below). PES: stream_id 0xBD (private_stream_1), PES_packet_length set,
data_alignment_indicator 1, PTS only. **One PES per audio block** (the PL's blocks: 192
samples = 4 ms at 48 kHz; shorter after a discontinuity), PTS = the block's PTS from the PL
(90 kHz, first sample), unchanged.

**SMPTE 302M payload:** a 4-byte AES3 header (audio_packet_size = 7 × samples, 16 bits;
number_channels 0 = 2 channels; channel_identification 0; bits_per_sample 2 = 24 bit;
alignment 0), then 7 bytes per stereo sample: as one bit string, MSB first, the left sample
bits 0..23 (LSB first), its V U C F bits, the right sample bits 0..23, its V U C F. F = 1 on
the sample that carries the IEC 60958 block start (B); V = the source's V, or 1 when the HDMI
decoder flagged a parity or ECC error; U and C as received. Byte-identical to ffmpeg's s302m
encoder for the same samples (`ts_model.py --ffmpeg-check`); ffmpeg's decoder ignores
V/U/C/F.

**PCR** (base, extension 0) on PID 0x0101, in an audio packet once ≥ 20 ms have passed since
the last one, or in an adaptation-only packet after 30 ms without an audio packet (so also
without audio), i.e. ≤ ~30 ms apart. PCR = the packet's time − `delay_ms`, where packet *k* of a
stream has the time t0 + k × 1504 / ts_rate s and t0 is the 90 kHz capture clock (the PL's PTS
clock) at the start: the PCR follows the byte position exactly at the constant rate and is
in the same time base as the PTS. Audio blocks reach the mux ~4 ms after their PTS, so
PTS − PCR ≈ `delay_ms` − 4 ms (`aud_lead_ms`). The board sends each datagram once its time
has come, so the stream leaves at `ts_rate` on average.

**Rates:** 2-channel 24-bit audio at 48 kHz needs ~3.04 Mb/s of TS (8 packets per 4 ms
block + PSI + PCR), hence the 3.5 Mb/s minimum. Mode A will set `ts_rate` above the video
rate.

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
ok set port=5004 format=ts source=synth ts_rate=4000000 rtx_mbps=300 delay_ms=100 synth_fs=48000
$ python3 tools/pumpctl.py run --format rtx --seconds 20 --out rec.ts
ok start 192.168.1.10:5004 rtx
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

Plain TS for a player: `python3 tools/pumpctl.py start --format ts` (keeps it alive) and
`ffplay udp://@:5004` (or `ffmpeg -i udp://@:5004?fifo_size=1000000 -c copy rec.ts`).
