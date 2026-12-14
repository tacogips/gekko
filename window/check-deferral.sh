#!/bin/sh
# The random lifecycle traces can all terminate during initialization.
# Require both Live paths and compare their transitions to the Odin backend.
set -eu
out=$(mktemp -d .raven/deferral.XXXXXX)
quint test window/lifecycle.qnt --backend typescript --out-itf "$out/{test}.itf.json"
odin build window/replay -out:"$out/replay"
"$out/replay" "$out/deferRetryTest.itf.json" "$out/deferCloseDrainTest.itf.json"
"$out/replay" --negative >"$out/negative.log" 2>&1 || { cat "$out/negative.log"; exit 1; }
