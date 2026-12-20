#!/bin/sh
set -eu
: "${RAVEN_RUN_DIR:?RAVEN_RUN_DIR must name a private run directory}"
root=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
cd "$root"
odin check tests/accessibility/boundary/positive
if odin check tests/accessibility/boundary/negative >"$RAVEN_RUN_DIR/accessibility-boundary-negative.log" 2>&1; then
 echo 'private accessibility representation was accessible' >&2
 exit 1
fi
cat "$RAVEN_RUN_DIR/accessibility-boundary-negative.log"
for name in view native queue Press_Queue; do
 if ! grep -q "$name" "$RAVEN_RUN_DIR/accessibility-boundary-negative.log"; then
  cat "$RAVEN_RUN_DIR/accessibility-boundary-negative.log" >&2
  exit 1
 fi
done
