#!/bin/sh
set -eu
out=$(bin/raven home --create) || exit 1
base=$(mktemp -d "$out/quad-base.XXXXXX")
mkdir -p "$base/metal"
# Rename only the old package to avoid duplicate Odin linker symbols.
for src in renderer.odin geometry.odin shaders.metal
do
    git show "7471c79efdf0463acd032366df19212fa28471bd:metal/$src" > "$base/original"
    sed 's/^package gekko_metal$/package gekko_baseline/' "$base/original" > "$base/metal/$src"
done
odin build bench/quads -o:speed -vet -collection:baseline="$base" -out:"$base/compare"
"$base/compare"
