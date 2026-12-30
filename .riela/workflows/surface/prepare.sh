set -eu
out=$(bin/raven home --create) || exit 1
mkdir -p "$out/surface-reference"
git -C ../bukko archive --output="$out/surface-reference.tar" b4151d06856825e0a99adda52c2e7b99aa5c41c2 odin/reader_window
tar -xf "$out/surface-reference.tar" -C "$out/surface-reference"
