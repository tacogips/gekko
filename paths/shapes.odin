package gekko_paths

// rrect_commands writes a closed rounded rectangle to the caller-owned array.
// Radii are ordered top left, top right, bottom right, bottom left.
// lifetime: out is borrowed only for this call.
rrect_commands :: proc(x0, y0, x1, y1: f64, radii: [4]f64, out: ^[10]Command) -> int {
	CORNER_K :: 0.5522847498307936
	n := 0
	// lifetime: add borrows the caller array and the local command count.
	add :: proc(out: ^[10]Command, n: ^int, c: Command) {
		out[n^] = c
		n^ += 1
	}
	add(out, &n, {verb = .Move, p = {{x0 + radii[0], y0}, {}, {}}})
	add(out, &n, {verb = .Line, p = {{x1 - radii[1], y0}, {}, {}}})
	if radii[1] > 0 {
		k := radii[1] * CORNER_K
		add(out, &n, {verb = .Cubic, p = {{x1 - radii[1] + k, y0}, {x1, y0 + radii[1] - k}, {x1, y0 + radii[1]}}})
	}
	add(out, &n, {verb = .Line, p = {{x1, y1 - radii[2]}, {}, {}}})
	if radii[2] > 0 {
		k := radii[2] * CORNER_K
		add(out, &n, {verb = .Cubic, p = {{x1, y1 - radii[2] + k}, {x1 - radii[2] + k, y1}, {x1 - radii[2], y1}}})
	}
	add(out, &n, {verb = .Line, p = {{x0 + radii[3], y1}, {}, {}}})
	if radii[3] > 0 {
		k := radii[3] * CORNER_K
		add(out, &n, {verb = .Cubic, p = {{x0 + radii[3] - k, y1}, {x0, y1 - radii[3] + k}, {x0, y1 - radii[3]}}})
	}
	add(out, &n, {verb = .Line, p = {{x0, y0 + radii[0]}, {}, {}}})
	if radii[0] > 0 {
		k := radii[0] * CORNER_K
		add(out, &n, {verb = .Cubic, p = {{x0, y0 + radii[0] - k}, {x0 + radii[0] - k, y0}, {x0 + radii[0], y0}}})
	}
	add(out, &n, {verb = .Close})
	return n
}
