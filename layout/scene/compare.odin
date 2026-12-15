package main

// `compare CASES.jsonl`: runs the cases from layout/oracle.py through the PUBLIC layout API and
// prints one canonical JSON row per case. Generic trees are described with raw numbers only; the
// two clients build their trees from raw window sizes with the code in clients.odin. Nothing in
// the expected values comes from this program: check.py compares the rows with the Python
// reference, field by field.

import layout ".."
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"

num :: proc(v: json.Value) -> f64 {
	#partial switch x in v {
	case json.Integer:
		return f64(x)
	case json.Float:
		return f64(x)
	}
	return 0
}

as_array :: proc(v: json.Value) -> json.Array {
	if a, ok := v.(json.Array); ok {
		return a
	}
	return nil
}

field :: proc(o: json.Object, name: string) -> json.Value {
	return o[name]
}

rule_from :: proc(v: json.Value) -> layout.Axis_Rule {
	a := as_array(v)
	return layout.Axis_Rule {
		mode = layout.Mode(u8(num(a[0]))),
		intrinsic = num(a[1]),
		explicit_size = num(a[2]),
		min = num(a[3]),
		max = num(a[4]),
		has_max = num(a[5]) != 0,
	}
}

node_from :: proc(v: json.Value) -> layout.Node {
	o := v.(json.Object)
	ins := as_array(field(o, "ins"))
	return layout.Node {
		kind = layout.Kind(u8(num(field(o, "kind")))),
		parent = int(num(field(o, "parent"))),
		x = rule_from(field(o, "x")),
		y = rule_from(field(o, "y")),
		insets = {num(ins[0]), num(ins[1]), num(ins[2]), num(ins[3])},
		gap = num(field(o, "gap")),
		wrap = num(field(o, "wrap")) != 0,
		align = layout.Align(u8(num(field(o, "align")))),
		grow = int(num(field(o, "grow"))),
	}
}

pixel :: proc(v: f32, scale: int) -> i64 {
	return i64(v * f32(scale))
}

write_result_row :: proc(b: ^strings.Builder, r: layout.Result, scale: int) {
	fmt.sbprintf(
		b,
		"[%d,%d,%d,%d,%d,%d,%d,%d,%d,%d,%d]",
		r.measured[0],
		r.measured[1],
		r.logical.left,
		r.logical.top,
		r.logical.width,
		r.logical.height,
		r.line,
		pixel(r.snapped.left, scale),
		pixel(r.snapped.top, scale),
		pixel(r.snapped.width, scale),
		pixel(r.snapped.height, scale),
	)
}

write_rect4 :: proc(b: ^strings.Builder, r: [4]i64) {
	fmt.sbprintf(b, "[%d,%d,%d,%d]", r[0], r[1], r[2], r[3])
}

// The pixel box exactly as published in Result.snapped (points on the pixel grid, converted back
// to device pixels). There is no second snapping implementation here.
write_snapped :: proc(b: ^strings.Builder, r: layout.Result, scale: int) {
	fmt.sbprintf(
		b,
		"[%d,%d,%d,%d]",
		pixel(r.snapped.left, scale),
		pixel(r.snapped.top, scale),
		pixel(r.snapped.width, scale),
		pixel(r.snapped.height, scale),
	)
}

run_generic :: proc(o: json.Object, b: ^strings.Builder) {
	nodes_json := as_array(field(o, "nodes"))
	n := len(nodes_json)
	nodes := make([]layout.Node, n)
	defer delete(nodes)
	for v, i in nodes_json {
		nodes[i] = node_from(v)
	}
	vp := as_array(field(o, "vp"))
	scale := int(num(field(o, "scale")))
	primary := layout.Axis(u8(num(field(o, "primary"))))
	work := make([]layout.Work, n)
	backing := make([]layout.Result, n)
	defer delete(work)
	defer delete(backing)
	pub := layout.publication_make(backing)
	d := layout.update(
		layout.Request {
			nodes = nodes,
			viewport = layout.Viewport{num(vp[0]), num(vp[1]), num(vp[2]), num(vp[3])},
			scale = scale,
			primary = primary,
		},
		work,
		&pub,
	)
	fmt.sbprintf(b, "\"err\":%d,\"res\":[", int(d.code))
	if d.code == .None {
		for r, i in layout.view(pub) {
			if i > 0 {
				strings.write_byte(b, ',')
			}
			write_result_row(b, r, scale)
		}
	}
	strings.write_byte(b, ']')
}

// Layout error classes the clients can reach, reported as the numeric code.
run_emaki :: proc(o: json.Object, b: ^strings.Builder) {
	w, h := num(field(o, "w")), num(field(o, "h"))
	scale := int(num(field(o, "scale")))
	if !em_size_ok(w, h) {
		strings.write_string(b, "\"raw\":0,\"err\":-1")
		return
	}
	nodes: [EM_NODES]layout.Node
	emaki_tree(&nodes)
	work: [EM_NODES]layout.Work
	backing: [EM_NODES]layout.Result
	pub := layout.publication_make(backing[:])
	d := layout.update(
		layout.Request{nodes = nodes[:], viewport = layout.Viewport{0, 0, w, h}, scale = scale},
		work[:],
		&pub,
	)
	fmt.sbprintf(b, "\"raw\":1,\"err\":%d", int(d.code))
	if d.code != .None {
		return
	}
	v := emaki_view(layout.view(pub))
	fmt.sbprintf(b, ",\"rows\":%d,\"cells\":[", v.rows)
	for i in 0 ..< EM_CONTROLS {
		if i > 0 {
			strings.write_byte(b, ',')
		}
		fmt.sbprintf(b, "[%d,%d,%d,%d,%d]", v.cells[i][0], v.cells[i][1], v.cells[i][2], v.cells[i][3], 1 if v.visible[i] else 0)
	}
	strings.write_string(b, "],\"status\":")
	write_rect4(b, v.status)
	fmt.sbprintf(b, ",\"toolbar_h\":%d,\"canvas\":", v.toolbar_h)
	write_rect4(b, v.canvas)
	fmt.sbprintf(b, ",\"cv\":%d,\"snap\":[", 1 if v.canvas_valid else 0)
	res := layout.view(pub)
	for i in 0 ..< EM_CONTROLS {
		write_snapped(b, res[EM_CTL0 + i], scale)
		strings.write_byte(b, ',')
	}
	write_snapped(b, res[EM_STATUS], scale)
	strings.write_byte(b, ',')
	write_snapped(b, res[EM_CANVAS], scale)
	strings.write_byte(b, ']')
}

write_int_rect :: proc(b: ^strings.Builder, r: Int_Rect) {
	fmt.sbprintf(b, "[%d,%d,%d,%d]", r.x, r.y, r.w, r.h)
}

run_bukko :: proc(o: json.Object, b: ^strings.Builder) {
	w, h := num(field(o, "w")), num(field(o, "h"))
	scale := int(num(field(o, "scale")))
	iw, ih, ok := bk_size(w, h)
	if !ok {
		strings.write_string(b, "\"raw\":0,\"err\":-1")
		return
	}
	tree := bukko_tree(iw)
	work: [BK_MAX_NODES]layout.Work
	backing: [BK_MAX_NODES]layout.Result
	pub := layout.publication_make(backing[:])
	d := layout.update(
		layout.Request{nodes = tree.nodes[:tree.count], viewport = layout.Viewport{0, 0, f64(iw), f64(ih)}, scale = scale},
		work[:],
		&pub,
	)
	fmt.sbprintf(b, "\"raw\":1,\"err\":%d", int(d.code))
	if d.code != .None {
		return
	}
	v := bukko_view(&tree, layout.view(pub), iw, ih)
	fmt.sbprintf(b, ",\"compact\":%d,\"rects\":[", 1 if v.compact else 0)
	rects := [8]Int_Rect{v.toolbar, v.input, v.clear, v.cards, v.list, v.count, v.body, v.preview}
	for r, i in rects {
		if i > 0 {
			strings.write_byte(b, ',')
		}
		write_int_rect(b, r)
	}
	// Unclipped published pixel boxes of the layout nodes (zero box for omitted controls).
	strings.write_string(b, "],\"snap\":[")
	res := layout.view(pub)
	snap_idx := [8]int{tree.toolbar, tree.input, tree.clear, tree.cards, tree.list, tree.count_n, tree.body, tree.preview}
	for idx, i in snap_idx {
		if i > 0 {
			strings.write_byte(b, ',')
		}
		if idx < 0 {
			strings.write_string(b, "[0,0,0,0]")
		} else {
			write_snapped(b, res[idx], scale)
		}
	}
	strings.write_string(b, "],\"cls\":[")
	pts := as_array(field(o, "pts"))
	for p, i in pts {
		if i > 0 {
			strings.write_byte(b, ',')
		}
		xy := as_array(p)
		x, y := i64(math.floor(num(xy[0]))), i64(math.floor(num(xy[1])))
		fmt.sbprintf(b, "%d", int(bukko_classify(&v, iw, ih, x, y)))
	}
	strings.write_byte(b, ']')
}

run_compare :: proc(path: string) -> int {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fmt.eprintfln("cannot read %s: %v", path, err)
		return 2
	}
	defer delete(data)
	rest := string(data)
	count := 0
	for line in strings.split_lines_iterator(&rest) {
		if len(strings.trim_space(line)) == 0 {
			continue
		}
		value, perr := json.parse(transmute([]byte)line, json.DEFAULT_SPECIFICATION, false)
		if perr != .None {
			fmt.eprintfln("malformed case %d: %v", count, perr)
			return 2
		}
		o, is_obj := value.(json.Object)
		if !is_obj {
			fmt.eprintfln("case %d is not an object", count)
			return 2
		}
		b: strings.Builder
		kind, _ := field(o, "k").(json.String)
		strings.write_string(&b, "{\"id\":")
		fmt.sbprintf(&b, "%d,\"k\":\"%s\",", int(num(field(o, "id"))), string(kind))
		switch string(kind) {
		case "generic":
			run_generic(o, &b)
		case "emaki":
			run_emaki(o, &b)
		case "bukko":
			run_bukko(o, &b)
		case:
			fmt.eprintfln("unknown case kind %q", string(kind))
			return 2
		}
		strings.write_byte(&b, '}')
		fmt.println(strings.to_string(b))
		strings.builder_destroy(&b)
		json.destroy_value(value)
		count += 1
	}
	fmt.eprintfln("COMPARE cases=%d", count)
	return 0
}
