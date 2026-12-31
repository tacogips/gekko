#!/bin/sh
# The random lifecycle traces can all terminate during initialization.
# Require both Live paths and compare their transitions to the Odin backend.
set -eu
home=$(bin/raven home --create) || exit 1
out=$(mktemp -d "$home/deferral.XXXXXX")
quint test window/lifecycle.qnt --backend rust --out-itf "$out/{test}.itf.json"
bin/raven builds odin build window/replay -out:"$out/replay"
"$out/replay" "$out/deferRetryTest.itf.json" "$out/deferCloseDrainTest.itf.json"
"$out/replay" --negative >"$out/negative.log" 2>&1 || { cat "$out/negative.log"; exit 1; }
