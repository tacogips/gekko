set -eu
mkdir -p .raven/atlas-reference
git -C ../emaki archive --output="$PWD/.raven/atlas-reference.tar" 2e39ebebf147775067e267faa54e14281083b2f9 odin/rich_paint
tar -xf .raven/atlas-reference.tar -C .raven/atlas-reference
