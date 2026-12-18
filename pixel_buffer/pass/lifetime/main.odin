package main

import "core:fmt"
import d "../../decisions"

emit :: proc(tag: string, initial: d.Pass_State, input: u64, s: d.Pass_State, status: d.Status, event := false) {
	fmt.println(tag, u8(initial.phase), u8(initial.first_error), input, u8(s.phase),
	            s.last_serial, s.active_serial, u8(s.first_error), u8(s.end_owed), u8(status), u8(event))
}

main :: proc() {
	for phase in d.Pass_Phase {
		for prior in d.Status {
			s := d.Pass_State{phase, max(u64), max(u64), prior, true}
			for n in ([3]u64{0, max(u64)-1, max(u64)}) {
				a := s
				a.last_serial, a.active_serial = n, 0
				st := d.pass_reserve(&a)
				emit("reserve", s, n, a, st)
			}
			for m in u64(0) ..< 64 {
				p := d.Pass_Admission{m&1 != 0, m&2 != 0, m&4 != 0, m&8 != 0, m&16 != 0, m&32 != 0}
				a := s
				st := d.pass_admit(&a, p)
				emit("admit", s, m, a, st)
				for kind in ([3]d.Pass_Phase{.Painting, .Drawing, .Closing}) {
					a = s
					st = d.pass_child_enter(&a, p, kind)
					emit("enter", s, m*10+u64(kind), a, st)
				}
			}
			for m in u64(0) ..< 8 {
				a := s
				r := d.pass_prepare_paint(&a, m&1 != 0, m&2 != 0, m&4 != 0)
				emit("paint", s, m, a, r.status, r.invoke)
				emit("observe", s, m, s, d.pass_open_observation(m&1 != 0, m&2 != 0, m&4 != 0))
			}
			for made in ([2]bool{false, true}) {
				for result in d.Status {
					a := s
					st := d.pass_open_result(&a, made, result)
					emit("open", s, u64(made)*100+u64(result), a, st)
				}
				a := s
				a.end_owed = made
				event := d.pass_take_end(&a)
				emit("take", s, u64(made), a, .Ok, event)
				a = s
				a.end_owed = made
				st := d.pass_finish_close(&a)
				emit("finish", s, u64(made), a, st)
			}
			for raw in ([5]u8{0, 1, 22, 23, 255}) {
				a := s
				st := d.pass_child_exit(&a, raw)
				emit("return", s, u64(raw), a, st)
				for m in u64(0) ..< 4 {
					a = s
					st = d.pass_body_exit(&a, m&1 != 0, m&2 != 0, raw)
					emit("leave", s, u64(raw)*10+m, a, st)
				}
			}
		}
	}
}
