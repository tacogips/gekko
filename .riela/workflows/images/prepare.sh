set -eu
mkdir -p .raven/images-reference
git -C ../emaki archive --output="$PWD/.raven/images-reference.tar" cdac87443d5754a09f67c6f580d9f643ff582c35 odin/pdf_cache/image.odin odin/pdf_reader/frame.odin odin/pdf_reader/image.metal odin/pdf_reader/metal_test.odin odin/pdf_reader/metal_overlay_test.odin
tar -xf .raven/images-reference.tar -C .raven/images-reference
