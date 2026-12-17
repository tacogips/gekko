#+build darwin
package gekko_text

import CF "core:sys/darwin/CoreFoundation"
import CT "core:sys/darwin/CoreText"

// Logical leading and trailing edges of the safe cluster containing the byte.
// Both coordinates are points from the pen. RTL advances toward smaller x.
// A byte at or beyond the end has no cluster. The line retains all ownership.
cluster_edges :: proc(line: ^Line, byte_offset: int) -> (leading, trailing: f64, ok: bool) {
	if line == nil || !line.ready || byte_offset < 0 || byte_offset >= len(line.text) {
		return
	}
	i := stop_floor_byte(line.stops, byte_offset)
	if i+1 >= len(line.stops) {return}
	a, b := line.stops[i], line.stops[i+1]
	leading, trailing = a.primary, b.primary
	if !a.has_secondary && !b.has_secondary {return leading, trailing, true}

	// A bidi boundary has two insertion positions. Choose the one at the
	// edge of this cluster's run, which need not be the primary position.
	if line.ct_line == nil {return 0, 0, false}
	runs := CT.LineGetGlyphRuns(line.ct_line)
	if runs == nil {return 0, 0, false}
	need_a, need_b := a.has_secondary, b.has_secondary
	s0, sn := line.stops[0], line.stops[len(line.stops)-1]
	x := min(0.0, s0.primary, sn.primary)
	if s0.has_secondary {x = min(x, s0.secondary)}
	if sn.has_secondary {x = min(x, sn.secondary)}
	for j in 0..<int(CF.ArrayGetCount(runs)) {
		run := CT.RunRef(CF.ArrayGetValueAtIndex(runs, CF.Index(j)))
		if run == nil {return 0, 0, false}
		advance := f64(CT.RunGetTypographicBounds(run, {0, 0}, nil, nil, nil))
		left, right := x, x + advance
		if !finite(left) || !finite(advance) || advance < 0 || !finite(right) {return 0, 0, false}
		x = right
		span := CT.RunGetStringRange(run)
		first := need_a && int(span.location) == a.utf16_offset
		last := need_b && int(span.location + span.length) == b.utf16_offset
		if !(first || last) || span.length <= 0 {continue}
		rtl := .RightToLeft in CT.RunGetStatus(run)
		if first {
			edge := right if rtl else left
			if abs(edge-a.secondary) < abs(edge-a.primary) {leading = a.secondary}
			need_a = false
		}
		if last {
			edge := left if rtl else right
			if abs(edge-b.secondary) < abs(edge-b.primary) {trailing = b.secondary}
			need_b = false
		}
		if !need_a && !need_b {break}
	}
	return leading, trailing, !need_a && !need_b
}
