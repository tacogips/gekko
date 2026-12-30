set -eu
out=$(bin/raven home --create) || exit 1
mkdir -p "$out/gputest-reference/bukko" "$out/gputest-reference/emaki"
freeze() {
    name=$1
    rev=$2
    shift 2
    git -C "../$name" archive --output="$out/gputest-$name.tar" "$rev" "$@"
    tar xf "$out/gputest-$name.tar" -C "$out/gputest-reference/$name"
}
freeze bukko 5b04cfac9a768c1f5906cdb0edc4ce1e8b3d9687 tests/canvas_view/bench_interleave odin/canvas_view odin/reader_window odin/library_window tests/pdf_cache_integration tests/pdf_reader_integration
freeze emaki 70d076ad6d9727b76a73afc1b8089301fef15b8f odin/pdf_reader odin/bento_view odin/diagram_view odin/chart_view
