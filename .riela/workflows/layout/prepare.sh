set -eu
out=$(bin/raven home --create) || exit 1
mkdir -p "$out/layout-reference/bukko" "$out/layout-reference/emaki"
freeze() {
    name=$1
    rev=$2
    shift 2
    git -C "../$name" archive --output="$out/layout-$name.tar" "$rev" "$@"
    tar xf "$out/layout-$name.tar" -C "$out/layout-reference/$name"
}
freeze bukko de74547 odin/library_window/controller/layout.odin
freeze emaki 2d90464 odin/drawing_window/layout.odin
