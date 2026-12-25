#!/bin/sh
set -eu
cd "$(dirname "$0")/../../.."
mode=$(python3 -B scripts/check_modes.py binary) || exit 2
root=$(python3 -B scripts/odin_paths.py)
scratch=$(mktemp -d "$root/run.XXXXXXXX")
trap 'rm -rf -- "$scratch"' EXIT
export TMPDIR="$scratch" TMP="$scratch" TEMP="$scratch"
unset MTL_DEBUG_LAYER MTL_SHADER_VALIDATION METAL_DEVICE_WRAPPER_TYPE
if [ "$#" -eq 0 ]; then
    home=$(python3 -B pixel_buffer/raven_paths.py)
    d=$(mktemp -d "$home/pass-benchmark.XXXXXXXX")
else
    test "$#" -eq 1
    d=$(python3 -B pixel_buffer/raven_paths.py "$1")
    mkdir "$d"
fi
echo "$d"
trap 'cat "$d/build.log"; rm -rf -- "$scratch"' EXIT
exec 2>"$d/build.log"
set -x
odin version >"$d/version.log"
for b in true false; do
    odin build pixel_buffer/pass/benchmark -vet -strict-style -warnings-as-errors -o:"$mode" \
        -define:PIXEL_BUFFER_COUNTERS="$b" -out:"$d/$b"
    "$d/$b" >"$d/$b.log" 2>"$d/$b.err"
    test ! -s "$d/$b.err"
done
python3 -B pixel_buffer/pass/benchmark/report.py "$d/true.log" "$d/false.log" >"$d/report.json"
python3 -B pixel_buffer/pass/benchmark/test_report.py "$d" >"$d/controls.log"
if [ "$mode" = none ]; then
    cat "$d/controls.log"
    echo 'built with -o:none: these streams are not a measurement'
else
    cat "$d/report.json" "$d/controls.log"
fi
echo 'benchmark streams audited and mutation controls passed'
