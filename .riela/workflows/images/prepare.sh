set -eu
out=$(bin/raven home --create) || exit 1
mkdir -p "$out/images-reference"
git -C ../emaki archive --output="$out/images-reference.tar" cdac87443d5754a09f67c6f580d9f643ff582c35 odin/pdf_cache/image.odin odin/pdf_reader/frame.odin odin/pdf_reader/image.metal odin/pdf_reader/metal_test.odin odin/pdf_reader/metal_overlay_test.odin
tar -xf "$out/images-reference.tar" -C "$out/images-reference"
