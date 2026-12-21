package main

// Isolated main-thread AppKit fixtures of the dialogs package. One scenario per process:
//
//   fixture SCENARIO
//
// Built with -define:DIALOGS_TEST_HOOKS=true so the package exposes its private
// auto-response fixtures. Each presentation is armed, observed on the actual key modal
// window and answered in process; no real user input, no preferences, no external
// process. Temporary files live under the TMPDIR of this process. The whole run is
// measured by a tracking allocator: any leaked or bad-freed allocation fails the run.
// Exit status: 0 only if every check passed and the scenario ran to its end.

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:thread"
import dlg "../../../dialogs"
import si "../../../status_item"

failures := 0
checks := 0

expect :: proc(ok: bool, what: string, loc := #caller_location) {
	checks += 1
	if !ok {
		failures += 1
		fmt.eprintfln("FAIL %s (line %d)", what, loc.line)
	}
}

LABELS := [4]string{"First", "Second", "Third", "Cancel"}

// ---- shared helpers ---------------------------------------------------------------------

start_accessory :: proc() {
	expect(si.begin_accessory() == .Ok, "begin_accessory")
	expect(dlg.test_policy() == 1, "accessory policy after startup")
}

settled :: proc(what: string) {
	m := dlg.test_machine()
	expect(m.phase == 0, fmt.tprintf("%s: machine idle", what))
	expect(m.admitted == m.completed, fmt.tprintf("%s: every admission completed once", what))
}

run_choose :: proc(count: int, action: dlg.Test_Action, idx := 0) -> (int, dlg.Result, dlg.Test_Observation) {
	dlg.test_arm(action, idx)
	i, r := dlg.choose("Gekko dialog test", "Deterministic fixture", LABELS[:count])
	return i, r, dlg.test_observation()
}

expect_presented :: proc(o: dlg.Test_Observation, what: string, policy := 1) {
	expect(o.presented && !o.timed_out && o.acted, fmt.tprintf("%s: presented and answered", what))
	// Real key/active focus is asserted on every presentation, including later ones. The
	// observer is passive: it never activates the app or keys the window itself.
	expect(o.modal_is_key && o.app_key_is_modal, fmt.tprintf("%s: modal window is key", what))
	expect(o.active, fmt.tprintf("%s: application active", what))
	expect(o.policy == policy, fmt.tprintf("%s: policy during presentation", what))
}

// Tmp directory under this process's TMPDIR without a trailing slash.
base_dir :: proc() -> string {
	raw := dlg.test_tmpdir()
	defer delete(raw)
	t := strings.trim_right(raw, "/")
	expect(len(t) > 0, "TMPDIR is set")
	// Debug and speed runs share one scratch TMPDIR; keep their files (and links) apart.
	return fmt.aprintf("%s/dialogs-fixture-%v", t, ODIN_OPTIMIZATION_MODE)
}

// ---- scenarios -------------------------------------------------------------------------

g_wres: [2]dlg.Result

worker :: proc(_: ^thread.Thread) {
	_, g_wres[0] = dlg.choose("t", "m", LABELS[:2])
	p: string
	p, g_wres[1] = dlg.open_file("t", "p")
	_ = p
}

scenario_no_app :: proc() {
	before := dlg.test_presentations()
	_, r := dlg.choose("t", "m", LABELS[:2])
	expect(r == .Unavailable, "choose without application")
	p, r2 := dlg.open_file("t", "p")
	expect(r2 == .Unavailable && p == "", "open_file without application")
	expect(dlg.test_presentations() == before, "no presentation without application")
	settled("no_app")
}

scenario_validation :: proc() {
	start_accessory()
	before := dlg.test_presentations()
	big, _ := strings.repeat("a", 4097)
	defer delete(big)
	nul := "a\x00b"
	bad8 := "\xff\xfe"
	for count in 0 ..= 5 {
		var_labels: [5]string = {"a", "b", "c", "d", "e"}
		if count < 2 || count > 4 {
			i, r := dlg.choose("t", "m", var_labels[:count])
			expect(r == .Invalid && i == -1, fmt.tprintf("count %d rejected", count))
		}
	}
	two := [2]string{"a", "b"}
	cases := [?]struct {
		title, message: string,
		labels:         []string,
		what:           string,
	}{
		{"", "m", two[:], "empty title"},
		{nul, "m", two[:], "NUL in title"},
		{"t", nul, two[:], "NUL in message"},
		{bad8, "m", two[:], "malformed title"},
		{"t", bad8, two[:], "malformed message"},
		{big[:257], "m", two[:], "title limit plus one"},
		{"t", big[:4097], two[:], "message limit plus one"},
		{"t", "m", []string{"a", ""}, "empty label"},
		{"t", "m", []string{"a", nul}, "NUL in label"},
		{"t", "m", []string{"a", bad8}, "malformed label"},
		{"t", "m", []string{"a", big[:257]}, "label limit plus one"},
	}
	for c in cases {
		i, r := dlg.choose(c.title, c.message, c.labels)
		expect(r == .Invalid && i == -1, c.what)
	}
	open_cases := [?][2]string{{"", "p"}, {"t", ""}, {nul, "p"}, {"t", nul}, {bad8, "p"}, {"t", bad8}, {big[:257], "p"}, {"t", big[:257]}}
	for c, k in open_cases {
		p, r := dlg.open_file(c[0], c[1])
		expect(r == .Invalid && p == "", fmt.tprintf("open_file invalid case %d", k))
	}
	expect(dlg.test_presentations() == before, "invalid arguments enter no modal loop")
	// Exactly at each limit the call is admitted and presented (answered with the escape).
	dlg.test_arm(.Click_Button, 1)
	i, r := dlg.choose(big[:256], big[:4096], []string{big[:256], big[:256]})
	expect(r == .Cancelled && i == -1, "limits are inclusive")
	expect_presented(dlg.test_observation(), "inclusive limits")
	expect(dlg.test_presentations() == before + 1, "inclusive limits present once")
	// Worker threads are refused without presenting.
	th := thread.create(worker)
	thread.start(th)
	thread.join(th)
	thread.destroy(th)
	expect(g_wres[0] == .Unavailable && g_wres[1] == .Unavailable, "worker-thread calls refused")
	expect(dlg.test_presentations() == before + 1, "worker threads present nothing")
	// A successful call follows every rejection.
	_, r2, o := run_choose(2, .Click_Button, 0)
	expect(r2 == .Accepted, "call after rejections")
	expect_presented(o, "after rejections")
	settled("validation")
}

scenario_choose_buttons :: proc() {
	start_accessory()
	for count in 2 ..= 4 {
		for b in 0 ..< count {
			i, r, o := run_choose(count, .Click_Button, b)
			what := fmt.tprintf("count %d button %d", count, b)
			expect_presented(o, what)
			expect(o.is_alert && o.buttons == count, fmt.tprintf("%s: alert with %d buttons", what, count))
			expect(o.first_is_return && o.escape_last_only, fmt.tprintf("%s: Return first, Escape last only", what))
			if b < count - 1 {
				expect(r == .Accepted && i == b, what)
			} else {
				expect(r == .Cancelled && i == -1, fmt.tprintf("%s: cancel escape", what))
			}
			settled(what)
		}
		i, r, o := run_choose(count, .Press_Return)
		expect_presented(o, "Return")
		expect(r == .Accepted && i == 0, fmt.tprintf("count %d Return activates the first", count))
		i, r, o = run_choose(count, .Press_Escape)
		expect_presented(o, "Escape")
		expect(r == .Cancelled && i == -1, fmt.tprintf("count %d Escape cancels", count))
		settled("keys")
	}
	_, r, o := run_choose(3, .None)
	expect(r == .Unavailable && o.presented, "aborted modal is Unavailable")
	settled("abort")
}

scenario_open_panel :: proc() {
	start_accessory()
	base := base_dir()
	defer delete(base)
	expect(dlg.test_fs_dir(base), "create fixture directory")
	name := fmt.aprintf("%s/report é 日本 file.txt", base)
	defer delete(name)
	expect(dlg.test_fs_file(name, "x"), "create fixture file")
	dlg.test_arm(.Panel_Select, 0, name)
	p, r := dlg.open_file("Gekko open", "Choose")
	o := dlg.test_observation()
	expect(o.presented && o.is_panel && !o.timed_out, "open panel presented")
	expect(o.modal_is_key && o.policy == 1, "open panel key, accessory kept")
	// Byte-exact, or at least canonically equivalent text (normalization form only).
	expect(r == .Accepted && (p == name || dlg.test_canonically_equal(p, name)), fmt.tprintf("exact path with spaces and non-ASCII: got %q want %q", p, name))
	expect(len(p) > 0 && dlg.test_validate_path(p), "returned path names the existing regular file")
	if p != name {
		fmt.eprintfln("got bytes %v", transmute([]u8)p)
		fmt.eprintfln("want bytes %v", transmute([]u8)name)
	}
	delete(p)
	settled("open ok")
	dlg.test_arm(.Panel_Cancel)
	p, r = dlg.open_file("Gekko open", "Choose")
	expect(r == .Cancelled && p == "", "panel cancel")
	expect(dlg.test_observation().presented, "cancel presented")
	settled("open cancel")
	// Selections the validation boundary refuses surface as Unavailable.
	for a in ([?]dlg.Test_Action{.Panel_Select_Two, .Panel_Select_None}) {
		dlg.test_arm(a, 0, name)
		p, r = dlg.open_file("Gekko open", "Choose")
		expect(r == .Unavailable && p == "", "unusable selection count")
	}
	dlg.test_arm(.Panel_Select, 0, base)
	p, r = dlg.open_file("Gekko open", "Choose")
	expect(r == .Unavailable && p == "", "directory selection refused")
	dlg.test_arm(.Panel_Select, 0, "url:https://example.com/a.txt")
	p, r = dlg.open_file("Gekko open", "Choose")
	expect(r == .Unavailable && p == "", "remote selection refused")
	settled("open refused")
	// The validation boundary itself.
	link := fmt.aprintf("%s/link-to-file", base)
	dlink := fmt.aprintf("%s/link-to-dir", base)
	app := fmt.aprintf("%s/Thing.app", base)
	defer delete(link)
	defer delete(dlink)
	defer delete(app)
	expect(dlg.test_fs_symlink(link, name), "symlink to file")
	expect(dlg.test_fs_symlink(dlink, base), "symlink to directory")
	expect(dlg.test_fs_dir(app), "bundle-like directory")
	missing := fmt.aprintf("%s/missing.txt", base)
	defer delete(missing)
	expect(dlg.test_validate_path(name), "regular file accepted")
	expect(dlg.test_validate_path(link), "symlink to a regular file accepted")
	expect(!dlg.test_validate_path(dlink), "symlink to directory rejected")
	expect(!dlg.test_validate_path(base), "directory rejected")
	expect(!dlg.test_validate_path(app), "bundle rejected")
	expect(!dlg.test_validate_path("/dev/null"), "special file rejected")
	expect(!dlg.test_validate_path(missing), "missing target rejected")
	expect(!dlg.test_validate_url("https://example.com/a.txt"), "non-file URL rejected")
	expect(!dlg.test_validate_url("file://remote.example/etc/hosts"), "remote authority rejected")
	expect(!dlg.test_validate_url("file:///definitely/not/here.txt"), "missing file URL rejected")
	plain := fmt.aprintf("%s/plain.txt", base)
	defer delete(plain)
	expect(dlg.test_fs_file(plain, "y"), "plain file")
	enc, _ := strings.replace_all(plain, " ", "%20")
	defer delete(enc)
	local := fmt.aprintf("file://localhost%s", enc)
	defer delete(local)
	expect(dlg.test_validate_url(local), "localhost authority accepted")
	settled("validation boundary")
}

Fail_Alloc :: struct {
	backing:       runtime.Allocator,
	fail:          bool,
	calls:         int,
	reentered:     bool,
	reenter_choose: dlg.Result,
	reenter_open:  dlg.Result,
}

fail_alloc_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	s := (^Fail_Alloc)(data)
	if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
		s.calls += 1
		if !s.reentered {
			s.reentered = true
			// Allocator callbacks run under the same guard: nested entry is refused.
			_, s.reenter_choose = dlg.choose("nested", "", LABELS[:2])
			p: string
			p, s.reenter_open = dlg.open_file("nested", "nested")
			_ = p
		}
		if s.fail {
			return nil, .Out_Of_Memory
		}
	}
	return s.backing.procedure(s.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

scenario_allocation :: proc() {
	start_accessory()
	base := base_dir()
	defer delete(base)
	expect(dlg.test_fs_dir(base), "create fixture directory")
	a := fmt.aprintf("%s/a é.txt", base)
	b := fmt.aprintf("%s/b 日.txt", base)
	defer delete(a)
	defer delete(b)
	expect(dlg.test_fs_file(a, "1") && dlg.test_fs_file(b, "2"), "create files")

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	fa := Fail_Alloc {
		backing = mem.tracking_allocator(&track),
	}
	alloc := runtime.Allocator{fail_alloc_proc, &fa}

	// success, cancellation, allocation failure, success
	dlg.test_arm(.Panel_Select, 0, a)
	p1, r1 := dlg.open_file("t", "p", alloc)
	expect(r1 == .Accepted && (p1 == a || dlg.test_canonically_equal(p1, a)), fmt.tprintf("first success: got %q want %q", p1, a))
	if p1 != a {
		fmt.eprintfln("got bytes %v", transmute([]u8)p1)
		fmt.eprintfln("want bytes %v", transmute([]u8)a)
	}
	snap := fmt.aprintf("%s", p1)
	defer delete(snap)
	expect(fa.reentered && fa.reenter_choose == .Unavailable && fa.reenter_open == .Unavailable, "allocator callback reentry refused")
	dlg.test_arm(.Panel_Cancel)
	calls := fa.calls
	p2, r2 := dlg.open_file("t", "p", alloc)
	expect(r2 == .Cancelled && p2 == "" && fa.calls == calls, "cancellation allocates nothing")
	fa.fail = true
	dlg.test_arm(.Panel_Select, 0, b)
	p3, r3 := dlg.open_file("t", "p", alloc)
	expect(r3 == .Allocation && p3 == "", "allocation failure")
	fa.fail = false
	dlg.test_arm(.Panel_Select, 0, b)
	p4, r4 := dlg.open_file("t", "p", alloc)
	expect(r4 == .Accepted && p4 == b, "success after failure")
	// the first copy is still exact after another call and after pool drains
	expect(p1 == snap, "first path intact")
	expect(len(track.allocation_map) == 2, "exactly the two owned copies live")
	settled("allocation")
	delete(p1, alloc)
	delete(p4, alloc)
	expect(len(track.allocation_map) == 0, "no live allocation after release")
	expect(len(track.bad_free_array) == 0, "no bad free")
}

scenario_reentry :: proc() {
	start_accessory()
	before := dlg.test_presentations()
	dlg.test_arm(.Click_Button, 0, "", true)
	i, r := dlg.choose("outer", "m", LABELS[:3])
	o := dlg.test_observation()
	expect(r == .Accepted && i == 0, "outer result intact")
	expect(o.reentered && o.reentry_choose == .Unavailable && o.reentry_index == -1, "nested choose refused")
	expect(o.reentry_open == .Unavailable && o.reentry_path == "", "nested open_file refused")
	expect(dlg.test_presentations() == before + 1, "nested calls present nothing")
	settled("reentry choose")
	base := base_dir()
	defer delete(base)
	expect(dlg.test_fs_dir(base), "dir")
	f := fmt.aprintf("%s/r.txt", base)
	defer delete(f)
	expect(dlg.test_fs_file(f, "r"), "file")
	dlg.test_arm(.Panel_Select, 0, f, true)
	p, r2 := dlg.open_file("outer", "p")
	o = dlg.test_observation()
	expect(r2 == .Accepted && p == f, "outer open_file intact")
	expect(o.reentered && o.reentry_choose == .Unavailable && o.reentry_open == .Unavailable, "nested calls from the panel refused")
	delete(p)
	settled("reentry open")
	_, r3, o3 := run_choose(2, .Click_Button, 0)
	expect(r3 == .Accepted, "call after reentry")
	expect_presented(o3, "after reentry")
}

host_cb :: proc() {
	before := dlg.test_presentations()
	i, r := dlg.choose("inside host modal", "m", LABELS[:2])
	expect(r == .Unavailable && i == -1, "choose inside host modal")
	p, r2 := dlg.open_file("inside host modal", "p")
	expect(r2 == .Unavailable && p == "", "open_file inside host modal")
	expect(dlg.test_presentations() == before, "host modal blocks new presentation")
}

scenario_host_modal :: proc() {
	start_accessory()
	expect(dlg.test_run_host_modal(host_cb), "host modal observed")
	settled("host modal")
	_, r, o := run_choose(2, .Click_Button, 0)
	expect(r == .Accepted, "call after host modal")
	expect_presented(o, "after host modal")
}

scenario_prohibited :: proc() {
	start_accessory()
	expect(dlg.test_set_policy(2), "prohibit activation")
	before := dlg.test_presentations()
	_, r := dlg.choose("t", "m", LABELS[:2])
	expect(r == .Unavailable, "prohibited policy refuses choose")
	p, r2 := dlg.open_file("t", "p")
	expect(r2 == .Unavailable && p == "", "prohibited policy refuses open_file")
	expect(dlg.test_presentations() == before, "prohibited policy presents nothing")
	expect(dlg.test_policy() == 2, "policy untouched")
	settled("prohibited")
}

// Focus and host state: no prior window, then a prior key window, in the given policy.
focus_round :: proc(policy: int, with_window: bool) {
	what := fmt.tprintf("policy %d window %v", policy, with_window)
	if policy != 1 {
		expect(dlg.test_set_policy(policy), fmt.tprintf("%s: set policy", what))
	}
	delegate := dlg.test_install_delegate()
	expect(delegate != nil, "delegate installed")
	win: rawptr
	if with_window {
		win = dlg.test_make_key_window()
		expect(win != nil, "prior window created")
		for _ in 0 ..< 20 {
			if dlg.test_window_is_key(win) {
				break
			}
			_ = dlg.test_pump()
		}
		expect(dlg.test_window_is_key(win), fmt.tprintf("%s: prior window is key", what))
	} else {
		expect(dlg.test_key_window() == nil, fmt.tprintf("%s: no prior key window", what))
	}
	for k in 0 ..< 2 {
		// choose then open_file, each from this focus state
		_, r, o := run_choose(2, .Click_Button, 0)
		expect(r == .Accepted, fmt.tprintf("%s: choose", what))
		expect_presented(o, what, policy)
		expect(dlg.test_policy() == policy, fmt.tprintf("%s: policy preserved", what))
		expect(dlg.test_delegate() == delegate, fmt.tprintf("%s: delegate preserved", what))
		restored := false
		for _ in 0 ..< 40 {
			_ = dlg.test_pump()
			key := dlg.test_key_window()
			if (with_window && key == win) || (!with_window && key == nil) {
				restored = true
				break
			}
		}
		expect(restored, fmt.tprintf("%s: prior key focus restored (round %d)", what, k))
		expect(dlg.test_pump(), fmt.tprintf("%s: host event delivery continues", what))
		settled(what)
		dlg.test_arm(.Panel_Cancel)
		p, r2 := dlg.open_file("Gekko open", "Choose")
		o = dlg.test_observation()
		expect(r2 == .Cancelled && p == "", fmt.tprintf("%s: panel cancel", what))
		expect(o.presented && o.modal_is_key && o.policy == policy, fmt.tprintf("%s: panel key, policy kept", what))
		expect(dlg.test_delegate() == delegate && dlg.test_policy() == policy, fmt.tprintf("%s: host state after panel", what))
		settled(what)
	}
	dlg.test_close_window(win)
}

scenario_focus :: proc() {
	start_accessory()
	focus_round(1, false)
	focus_round(1, true)
	focus_round(0, true)
}

scenario_stale :: proc() {
	start_accessory()
	before := dlg.test_presentations()
	_, r, _ := run_choose(4, .Click_Button, 2)
	expect(r == .Accepted, "first call")
	for _ in 0 ..< 10 {
		_ = dlg.test_pump()
	}
	m := dlg.test_machine()
	expect(m.phase == 0 && m.admitted == 1 && m.completed == 1, "no completion after the call returned")
	expect(dlg.test_presentations() == before + 1, "no late presentation")
	i, r2, _ := run_choose(2, .Press_Escape)
	expect(r2 == .Cancelled && i == -1, "second call carries no stale payload")
	settled("stale")
}

main :: proc() {
	if len(os.args) != 2 {
		fmt.eprintln("usage: fixture SCENARIO")
		os.exit(2)
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)
	name := os.args[1]
	switch name {
	case "no_app":
		scenario_no_app()
	case "validation":
		scenario_validation()
	case "choose_buttons":
		scenario_choose_buttons()
	case "open_panel":
		scenario_open_panel()
	case "allocation":
		scenario_allocation()
	case "reentry":
		scenario_reentry()
	case "host_modal":
		scenario_host_modal()
	case "prohibited":
		scenario_prohibited()
	case "focus":
		scenario_focus()
	case "stale":
		scenario_stale()
	case:
		fmt.eprintln("unknown scenario", name)
		os.exit(2)
	}
	leaks := len(track.allocation_map)
	bad := len(track.bad_free_array)
	if leaks != 0 {
		for _, e in track.allocation_map {
			fmt.eprintfln("LEAK %d bytes at %v", e.size, e.location)
		}
	}
	expect(leaks == 0, "no leaked allocation")
	expect(bad == 0, "no bad free")
	if failures != 0 {
		fmt.printfln("FIXTURE %s FAIL checks=%d failures=%d", name, checks, failures)
		os.exit(1)
	}
	fmt.printfln("FIXTURE %s OK checks=%d", name, checks)
}
