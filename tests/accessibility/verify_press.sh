#!/bin/sh
set -eu
: "${RAVEN_RUN_DIR:?RAVEN_RUN_DIR must name the parent Raven run directory}"
root=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
export TMPDIR="$RAVEN_RUN_DIR" TMP="$RAVEN_RUN_DIR" TEMP="$RAVEN_RUN_DIR"
mkdir "$RAVEN_RUN_DIR/press-proof"
cd "$RAVEN_RUN_DIR/press-proof"
"$root/.raven/raven" quint verify "$root/tests/accessibility/Press.qnt" --backend tlc --max-steps 5 --invariant safe
# Generate trace data only inside the owned Raven run; the Odin test replays it
# using Raven's ITF reader against the production decision and queue.
mkdir "$RAVEN_RUN_DIR/press-traces"
quint run "$root/tests/accessibility/Press.qnt" --backend rust --invariant safe --max-samples 256 --n-traces 256 --max-steps 80 --seed 42 --out-itf "$RAVEN_RUN_DIR/press-traces/{seq}.itf.json" --verbosity 1
export PRESS_REPLAY_DIR="$RAVEN_RUN_DIR/press-traces"
cd "$root"
odin test accessibility -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_INLINE=true -define:ODIN_TEST_THREADS=1 -out:"$RAVEN_RUN_DIR/press-model-test"
