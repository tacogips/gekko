set -eu
mkdir -p .raven/layout-reference/bukko .raven/layout-reference/emaki
freeze() {
    name=$1
    rev=$2
    shift 2
    git -C "../$name" archive --output="$PWD/.raven/layout-$name.tar" "$rev" "$@"
    tar xf ".raven/layout-$name.tar" -C ".raven/layout-reference/$name"
}
freeze bukko de74547 odin/library_window/controller/layout.odin
freeze emaki 2d90464 odin/drawing_window/layout.odin
