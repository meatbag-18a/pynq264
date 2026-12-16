#!/usr/bin/env bash
# Bundle the board test's logs, checks, frames and a 10 s clip (not the full recording) into
# results-<tag>.tgz, the one file to bring back to the dev VM.
cd "$(dirname "$0")"
T=$(cat TAG)
D=$(ls -d out out_* 2>/dev/null)
tar czf "results-$T.tgz" --exclude='rec.mkv' --exclude='rec.ts' --exclude='rec.wav' --exclude='rec.src.mkv' $D TAG
ls -l "results-$T.tgz"
