package gekko_svg_markup

import "../../container"
import "base:runtime"
import "core:strconv"

@(private)
PNG_DATA :: "data:image/png;base64,"
@(private)
JPEG_DATA :: "data:image/jpeg;base64,"

@(private)
inline_picture :: proc "contextless" (value: string) -> (container.Format, string) {
	if folded_prefix(value, PNG_DATA) {return .PNG, value[len(PNG_DATA):]}
	if folded_prefix(value, JPEG_DATA) {return .JPEG, value[len(JPEG_DATA):]}
	return .Unknown, ""
}

@(private)
base64_sextet :: proc(c: u8) -> u8 {
	switch {
	case 'A' <= c && c <= 'Z': return c-'A'
	case 'a' <= c && c <= 'z': return c-'a'+26
	case '0' <= c && c <= '9': return c-'0'+52
	case c == '+': return 62
	case c == '/': return 63
	case c == '=': return 64
	}
	return 255
}

@(private)
base64_decode :: proc(text: string, out: []u8) -> (int, bool) {
	group: [4]u8
	n, used := 0, 0
	finished := false
	for c in transmute([]u8)text {
		if space(c) {continue}
		v := base64_sextet(c)
		if finished || v == 255 {return 0, false}
		group[used] = v
		used += 1
		if used < 4 {continue}
		a, b, d, e := group[0], group[1], group[2], group[3]
		if a >= 64 || b >= 64 || (d == 64 && e != 64) {return 0, false}
		if (d == 64 && b & 15 != 0) || (d < 64 && e == 64 && d & 3 != 0) {return 0, false}
		count := 1 if d == 64 else (2 if e == 64 else 3)
		if count > len(out)-n {return 0, false}
		out[n] = a << 2 | b >> 4
		if count >= 2 {out[n+1] = b << 4 | d >> 2}
		if count == 3 {out[n+2] = d << 6 | e}
		n += count
		used = 0
		finished = count < 3
	}
	return n, n > 0 && used == 0
}

@(private)
aspect_ok :: proc(text: string) -> bool {
	s := trim(text)
	if s == "none" {return true}
	if len(s) < 8 || s[0] != 'x' || s[4] != 'Y' {return false}
	for part in ([?]string{s[1:4], s[5:8]}) {
		if part != "Min" && part != "Mid" && part != "Max" {return false}
	}
	if len(s) > 8 && !space(s[8]) {return false}
	mode := trim(s[8:])
	return mode == "" || mode == "meet" || mode == "slice"
}

@(private)
number_length :: proc(s: string) -> (f64, bool) {
	value, valid := position(s)
	if !valid {return 0, false}
	n, ok := strconv.parse_f64(value)
	return n, ok && abs(n) <= 1e6
}

@(private)
attribute_local :: proc(attr: Attribute) -> string {
	for c, i in transmute([]u8)attr.key {
		if c == ':' {return attr.key[i+1:]}
	}
	return attr.key
}

@(private)
Image_Attributes :: struct {
	href: Attribute,
	transform: string, // lifetime: borrows Document.source.
	hidden_size: bool,
}

@(private)
image_attributes :: proc(doc: ^Document, node: Node) -> (Image_Attributes, container.Error) {
	result: Image_Attributes
	for at := node.attrs_at; true; {
		attr, ok := next_attr(doc, &at)
		if !ok {break}
		local := attribute_local(attr)
		if folded_equal(local, "href") {
			if local != "href" {return {}, refuse(doc, .Picture, node.first)}
			if result.href.key == "" || attr.key == "href" {result.href = attr}
		}
		switch attr.key {
		case "x", "y", "width", "height":
			n, valid := number_length(attr.value)
			size := attr.key == "width" || attr.key == "height"
			if !valid || (size && (n < 0 || (n > 0 && n < 1e-6))) {
				return {}, refuse(doc, .Length, node.first)
			}
			if size && n == 0 {result.hidden_size = true}
		case "transform":
			if !transform_ok(attr.value) {return {}, refuse(doc, .Length, node.first)}
			result.transform = trim(attr.value)
		case "preserveAspectRatio":
			if !aspect_ok(attr.value) {return {}, refuse(doc, .Picture, node.first)}
		case "display":
			if folded_equal(trim(attr.value), "none") {return {}, refuse(doc, .Picture, node.first)}
		case "visibility":
			if !folded_equal(trim(attr.value), "visible") {return {}, refuse(doc, .Picture, node.first)}
		case "style":
			for key in ([?]string{"x", "y", "width", "height", "transform"}) {
				if _, present := style_property(attr.value, key); present {return {}, refuse(doc, .Length, node.first)}
			}
			if value, _ := style_property(attr.value, "display"); folded_equal(value, "none") {
				return {}, refuse(doc, .Picture, node.first)
			}
			if value, present := style_property(attr.value, "visibility"); present && !folded_equal(value, "visible") {
				return {}, refuse(doc, .Picture, node.first)
			}
		}
	}
	return result, .None
}

@(private)
rendering_ok :: proc(text: string) -> bool {
	s := trim(text)
	return s == "auto" || s == "smooth" || s == "optimizeQuality" || s == "high-quality"
}

@(private)
check_picture_rendering :: proc(doc: ^Document, node: Node) -> container.Error {
	if node.kind == "style" && contains_folded(doc.source[node.tag_end:node.close], "image-rendering") {
		return refuse(doc, .Rendering, node.first)
	}
	for at := node.attrs_at; true; {
		attr, ok := next_attr(doc, &at)
		if !ok {break}
		if attr.key == "image-rendering" && !rendering_ok(attr.value) {
			return refuse(doc, .Rendering, node.first)
		}
		if attr.key == "style" {
			if value, present := style_property(attr.value, "image-rendering"); present && !rendering_ok(value) {
				return refuse(doc, .Rendering, node.first)
			}
		}
	}
	return .None
}

@(private)
picture_budget :: proc(count, pixels: int) -> bool {
	return count <= MAX_PICTURES && pixels <= MAX_PICTURE_PIXELS
}

@(private)
read_pictures :: proc(doc: ^Document, allocator: runtime.Allocator) -> container.Error {
	offset := 0
	for &node in doc.nodes {
		check_picture_rendering(doc, node) or_return
		if node.kind != "image" {continue}
		if node.in_clip {return refuse(doc, .Clip, node.first)}
		if node.in_text {return refuse(doc, .Placement, node.first)}
		attrs := image_attributes(doc, node) or_return
		if attrs.href.key == "" {continue}
		format, encoded := inline_picture(attrs.href.value)
		if format == .Unknown {return refuse(doc, .Picture, node.first)}
		n, valid := base64_decode(encoded, doc.raster[offset:])
		if !valid {return refuse(doc, .Base64, node.first)}
		bytes := doc.raster[offset:offset+n] // lifetime: borrows the document's fixed raster.
		scan, err := container.scan(bytes)
		if err != .None || scan.end != len(bytes) || scan.format != format {
			refuse(doc, .Picture, node.first)
			return .Unsupported if err == .Unsupported || (err == .None && scan.format != format) else .Malformed
		}
		if !container.pixels_ok(scan.width, scan.height, container.MAX_AXIS, u64(max(int))) {
			return refuse(doc, .Pictures, node.first)
		}
		pixels := doc.picture_pixels + int(scan.width)*int(scan.height)
		if !picture_budget(doc.picture_count+1, pixels) {return refuse(doc, .Pictures, node.first)}
		if format == .PNG {
			stream_err := container.png_stream_check(bytes, allocator)
			if stream_err == .Out_Of_Memory {return stream_err}
			if stream_err != .None {
				refuse(doc, .Picture, node.first)
				return .Malformed
			}
		}
		node.picture = doc.picture_count
		doc.pictures[node.picture] = {bytes, format, scan.width, scan.height, node.first}
		doc.picture_count += 1
		doc.picture_pixels = pixels
		offset += n
	}
	return .None
}
