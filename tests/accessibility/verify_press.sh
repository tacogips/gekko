#!/bin/sh
set -eu
: "${RAVEN_RUN_DIR:?RAVEN_RUN_DIR must name the parent Raven run directory}"
root=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
export TMPDIR="$RAVEN_RUN_DIR" TMP="$RAVEN_RUN_DIR" TEMP="$RAVEN_RUN_DIR"
mkdir "$RAVEN_RUN_DIR/press-proof"
cd "$RAVEN_RUN_DIR/press-proof"
"$root/.raven/raven" quint verify "$root/tests/accessibility/Press.qnt" --backend tlc --max-steps 5 --invariant safe
# Generate trace data only inside the owned Raven run; accessibility/replay replays
# it using Raven's ITF reader against the production decision and queue.
mkdir "$RAVEN_RUN_DIR/press-traces"
quint run "$root/tests/accessibility/Press.qnt" --backend rust --invariant safe --max-samples 256 --n-traces 256 --max-steps 80 --seed 42 --out-itf "$RAVEN_RUN_DIR/press-traces/{seq}.itf.json" --verbosity 1
# The directed witnesses of the model's run tests: identity, wrap with drain, detach with debt.
mkdir "$RAVEN_RUN_DIR/press-directed"
quint test "$root/tests/accessibility/Press.qnt" --backend rust --max-samples 1 --out-itf "$RAVEN_RUN_DIR/press-directed/{test}.itf.json" --verbosity 1
cd "$root"
odin build accessibility/replay -vet -o:none -out:"$RAVEN_RUN_DIR/press-replay"
"$RAVEN_RUN_DIR/press-replay" "$RAVEN_RUN_DIR/press-traces" "$RAVEN_RUN_DIR/press-directed"
