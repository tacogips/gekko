#!/bin/sh
set -eu
: "${RAVEN_RUN_DIR:?RAVEN_RUN_DIR must name a private run directory}"
root=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
cd "$root"
odin check tests/accessibility/boundary/positive
report=$(mktemp "$RAVEN_RUN_DIR/accessibility-boundary-deps.XXXXXXXX")
odin build tests/accessibility/boundary/positive -build-mode:obj -no-entry-point \
 -out:"$RAVEN_RUN_DIR/accessibility-boundary.o" -export-dependencies:json \
 -export-dependencies-file:"$report"
python3 - "$report" <<'PY'
import json
from pathlib import Path
import sys

root = Path.cwd().resolve()
sources = json.loads(Path(sys.argv[1]).read_text())["source_files"]
if not isinstance(sources, list) or not sources:
    raise SystemExit("empty or invalid compiler source graph")
local = []
for source in sources:
    path = Path(source).resolve()
    if path.is_relative_to(root):
        local.append(path.relative_to(root))
required = (Path("tests/accessibility/boundary/positive"), Path("accessibility"))
for directory in required:
    if not any(path.parent == directory for path in local):
        raise SystemExit(f"missing production sources: {directory}")
bad = [path for path in local if path == Path("accessibility/press_model_test.odin")
       or "raven" in path.parts or "quint-odin" in path.parts]
if bad:
    raise SystemExit("forbidden production sources: " + ", ".join(map(str, bad)))
print("accessibility production dependency graph passed")
PY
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
