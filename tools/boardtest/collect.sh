#!/usr/bin/env bash
# Bundle the board test's logs, checks, frames and a 10 s clip (not the full recording) into
# results-<tag>.tgz, the one file to bring back to the dev VM.
cd "$(dirname "$0")"
T=$(cat TAG)
tar czf "results-$T.tgz" --exclude='out/rec.mkv' --exclude='out/rec.ts' --exclude='out/rec.wav' out TAG
ls -l "results-$T.tgz"
