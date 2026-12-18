#+build darwin
package main

// Independent public collector checks: expected outputs and fallback calls are
// specified explicitly, without reading the collector's staged representation.
import "core:fmt"
import "core:os"
import CF "core:sys/darwin/CoreFoundation"
import text "../.."

Lookup :: struct { calls: [8]int, count: int }
lookup :: proc(ctx: rawptr, index: CF.Index) -> (f64, f64, bool) {
	l := (^Lookup)(ctx)
	l.calls[l.count] = int(index)
	l.count += 1
	return f64(index), f64(index) + 0.5, true
}
fail :: proc(name: string) {
	fmt.eprintfln("REGRESSION_FAIL %s", name)
	os.exit(1)
}
Event :: struct { index: int, leading: bool, offset: f64 }
run :: proc(name: string, events: []Event, fallback: bool) {
	units := [1]int{2}
	stops: [1]text.Stop
	c: text.Position_Collector
	if text.position_collector_init(&c, 10, 5, units[:], stops[:]) != .None { fail(name) }
	for e in events { text.position_collector_push(&c, CF.Index(e.index), e.leading, e.offset) }
	l: Lookup
	if text.position_collector_finish(&c, &l, lookup) != .None { fail(name) }
	if fallback {
		if l.count != 1 || l.calls[0] != 12 || stops[0].primary != 12 || stops[0].secondary != 12.5 || !stops[0].has_secondary { fail(name) }
	} else {
		if l.count != 0 || stops[0].primary != 7 || stops[0].secondary != 7 || stops[0].has_secondary { fail(name) }
	}
	if stops[0].utf16_offset != 2 || stops[0].byte_offset != 0 { fail(name) }
}
main :: proc() {
	run("ordered", []Event{{12, true, 7}, {11, false, 7}}, false)
	run("reordered", []Event{{11, false, 7}, {12, true, 7}}, false)
	run("missing", []Event{{12, true, 7}}, true)
	run("duplicate", []Event{{12, true, 7}, {12, true, 7}, {11, false, 7}}, true)
	run("conflict", []Event{{12, true, 7}, {11, false, 8}}, true)
	run("poisoned", []Event{{15, true, 7}, {12, true, 7}, {11, false, 7}}, true)
	fmt.println("POSITIONS_REGRESSION cases=6")
}
