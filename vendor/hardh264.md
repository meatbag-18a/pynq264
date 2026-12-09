# hardh264 (Zexia H.264 hardware encoder, VHDL): submodule

`vendor/hardh264/` is a git submodule: the project's fork
https://github.com/meatbag-18a/hardh264, created from the GitHub mirror
https://github.com/bcattle/hardh264 and keeping its history. Fixes and
extensions (Phase 6b) are committed on the fork; this repository pins a
fork commit. The fork starts from upstream
`ce5e6c4791bb82546fd8cd5d09af6fbc1523a5ed` (2018-03-07). Fork commits so far:
- `e5cfddd` quantise, dequantise: compare zig with bit-string literals
  (GHDL synthesis/simulation mismatch, GH-1 in docs/vendor-bugs.md).
- `5386769` cavlc: third buffer bank so run_before data cannot be
  overwritten (HH-1).
- `884f505` quantise, dequantise: chroma QP (QPc, Table 8-15) for chroma
  samples; new `CHROMA`/`CHROMAO` ports (HH-3).
- `48cddcd` quantise, dequantise: scale step for QP 48..51 (HH-7).
- `e895c74` intra8x8cc: drive CMODEO and XXC (HH-6).
- `ae093fd` dctransform: separate input and output counters and registers
  (HH-8).
- `d1fd179` h264topsim: qualify string literals in write() calls (HH-5).
- `c1aaedf` topskeleton: ALIGN_VALID input (HH-4).
- `20a6e7c` topskeleton, h264topsim: header CMODE from intra8x8cc (HH-6).
- `306bdc5` topskeleton, h264topsim: tag chroma samples for QPc (HH-3).
- `40209c3` h264topsim, topskeleton: no chroma feed before NEWLINE; reset
  dctransform at NEWLINE (HH-2).

In the submodule checkout: remote `origin` = the fork, `upstream` =
bcattle/hardh264. Commits made there are attributed to meatbag-18a
(set in the submodule's local git config).

## Provenance

- Original project: http://hardh264.sourceforge.net/ (CVS, by Andy Henson,
  Zexia Access Ltd, 2008).
- The mirror's `ce5e6c47` was checked against the SourceForge CVS snapshot
  `https://sourceforge.net/code-snapshots/cvs/h/ha/hardh264.zip`
  (zip SHA-256 `ae9b0da2695bb8757bbc4f7bf9e890c7cab3b34e91a3f9a2897a60a61cf557d0`,
  fetched 2026-12-09): the head revision of every `src/` and `tests/` VHDL
  file in CVS is identical to the mirror apart from line endings (the mirror
  has CRLF). The CVS repository holds no other source files.
- Licence: BSD-style (3-clause), Copyright (c) 2008 Zexia Access Ltd; full
  text in `vendor/hardh264/LICENSE.html` and in each source file header.

## What is (and is not) in upstream

- `src/`: intra 4×4 luma (V/H/DC only), intra 8×8 chroma (DC only),
  transform/quantise loop, CAVLC, header writer, byte stuffer, and
  `h264topskeleton.vhd`.
- `tests/`: `h264topsim.vhd` (file-based simulation top level, 352×288),
  unit testbenches and test vectors.
- **No inter prediction / motion estimation.** The manual mentions "a
  simple inter prediction (p-frames) component", but it was never
  committed to CVS or the mirror. `h264header` can emit P-slice syntax,
  but nothing generates inter macroblocks.
- Known upstream bugs: [docs/vendor-bugs.md](../docs/vendor-bugs.md).
  Evaluation: [docs/phases/06-results.md](../docs/phases/06-results.md).
