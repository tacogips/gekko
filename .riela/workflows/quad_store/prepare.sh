set -eu
out=$(bin/raven home --create) || exit 1
mkdir -p "$out/quad_store-reference"
git -C ../emaki archive --output="$out/quad_store-reference.tar" bc793bf odin/chart_view
tar xf "$out/quad_store-reference.tar" -C "$out/quad_store-reference"
