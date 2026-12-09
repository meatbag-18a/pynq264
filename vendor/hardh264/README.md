# Vendored hardh264 (Zexia H.264 hardware encoder, VHDL)

Everything in this directory except this `README.md` and `SHA256SUMS` is
upstream, unmodified (CRLF line endings kept as published). Local changes go
outside this directory (see `rtl/h264/` and `sim/hardh264/`) or as patches.

## Provenance

- Original project: http://hardh264.sourceforge.net/ (CVS, by Andy Henson,
  Zexia Access Ltd, 2008).
- Taken from the GitHub mirror https://github.com/bcattle/hardh264 at commit
  `ce5e6c4791bb82546fd8cd5d09af6fbc1523a5ed` (2018-03-07), via
  `git archive` (tar stream SHA-256
  `bdaaf6066e9f496929de2d7533801d5c84a7b09a426780cfd1f0a482be81ea4c`).
- Checked against the SourceForge CVS snapshot
  `https://sourceforge.net/code-snapshots/cvs/h/ha/hardh264.zip`
  (zip SHA-256 `ae9b0da2695bb8757bbc4f7bf9e890c7cab3b34e91a3f9a2897a60a61cf557d0`,
  fetched 2026-12-09): the head revision of every `src/` and `tests/` VHDL
  file in CVS is identical to the mirror apart from line endings. The CVS
  repository holds no other source files (no Attic entries under `src/`).
- Per-file checksums: `SHA256SUMS` (`sha256sum -c SHA256SUMS`).
- Licence: BSD-style (3-clause), Copyright (c) 2008 Zexia Access Ltd; full
  text in `LICENSE.html` and in each source file header.

## What is (and is not) here

- `src/`: intra 4×4 luma, intra 8×8 chroma, transform/quantise loop,
  CAVLC, header writer, byte stuffer, and `h264topskeleton.vhd`.
- `tests/`: `h264topsim.vhd` (file-based simulation top level, 352×288),
  unit testbenches and test vectors.
- **No inter prediction / motion estimation.** The manual mentions "a
  simple inter prediction (p-frames) component", but it was never
  committed to CVS or the mirror. `h264header` can emit P-slice syntax
  (mb_skip_run, P_16x16, MVDs), but nothing generates inter macroblocks.
  See `docs/phases/06-results.md`.
