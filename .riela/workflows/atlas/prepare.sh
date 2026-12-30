set -eu
out=$(bin/raven home --create) || exit 1
mkdir -p "$out/atlas-reference"
git -C ../emaki archive --output="$out/atlas-reference.tar" 2e39ebebf147775067e267faa54e14281083b2f9 odin/rich_paint
tar -xf "$out/atlas-reference.tar" -C "$out/atlas-reference"
