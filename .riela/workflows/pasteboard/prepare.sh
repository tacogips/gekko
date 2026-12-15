set -eu
test -x .raven/raven
mkdir -p .raven/pasteboard-reference
git -C ../emaki archive --output="$PWD/.raven/pasteboard-reference-emaki.tar" f233538373b485b1139ae235f12f8396a5bc8bf9 odin/mac/native.odin odin/rich_editor/window.odin odin/terminal/app/clipboard.odin
tar -xf .raven/pasteboard-reference-emaki.tar -C .raven/pasteboard-reference
git -C ../bukko archive --output="$PWD/.raven/pasteboard-reference-bukko.tar" 427fa84c3c0223b0b6a2238e1920d985257fab20 odin/reader_window/host.odin
tar -xf .raven/pasteboard-reference-bukko.tar -C .raven/pasteboard-reference
