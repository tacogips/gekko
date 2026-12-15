set -eu
mkdir -p .raven/quad_store-reference
git -C ../emaki archive --output="$PWD/.raven/quad_store-reference.tar" bc793bf odin/chart_view
tar xf .raven/quad_store-reference.tar -C .raven/quad_store-reference
