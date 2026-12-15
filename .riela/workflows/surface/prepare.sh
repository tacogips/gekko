set -eu
mkdir -p .raven/surface-reference
git -C ../bukko archive --output="$PWD/.raven/surface-reference.tar" b4151d06856825e0a99adda52c2e7b99aa5c41c2 odin/reader_window
tar -xf .raven/surface-reference.tar -C .raven/surface-reference
