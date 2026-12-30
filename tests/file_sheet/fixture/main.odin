#+build darwin
package main

// Production host fixture of dialogs/file_sheet (impl-plans/gekko-sheets/design.md, criteria 4
// and 5). One scenario per process, on the real main thread, no NSApplication, no window, no
// panel, no activation and no user file. It is compiled with -define:FILE_SHEET_TEST_HOOKS=true,
// which lets it replace ONLY the AppKit presenter. The host decisions, the state machine, the
// path extraction and the Objective-C completion blocks (copied, invoked and disposed here
// through the real block ABI) are the production code.
//
// What this does NOT automate: the actual NSOpenPanel sheet presentation, visual filtering by
// extension, and the timing of a system dismissal. Those remain a disclosed manual boundary.
//
//   fixture SCENARIO     prints `FIXTURE <name> OK checks=<n>` or a failure and exits 1

import "base:intrinsics"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:thread"
import NS "core:sys/darwin/Foundation"
import ObjC "core:sys/darwin/ObjectiveC"
import fs "../../../dialogs/file_sheet"

foreign import system_lib "system:System.framework"

@(default_calling_convention = "c")
foreign system_lib {
	pthread_main_np :: proc() -> i32 ---
	_Block_copy :: proc(block: rawptr) -> rawptr ---
	_Block_release :: proc(block: rawptr) ---
}

// The documented Objective-C block literal prefix.
Block_Literal :: struct {
	isa:        rawptr,
	flags:      i32,
	reserved:   i32,
	invoke:     rawptr,
	descriptor: rawptr,
}

Obj :: ^NS.Object

g_checks: int

check :: proc(ok: bool, what: string, loc := #caller_location) {
	g_checks += 1
	if !ok {
		fmt.eprintfln("FAIL %s (line %d)", what, loc.line)
		os.exit(1)
	}
}

cls :: proc(name: cstring) -> Obj {
	return cast(Obj)ObjC.objc_lookUpClass(name)
}

// ---- the controlled presenter ------------------------------------------------------------

Stage :: enum {
	None,
	Window,
	Observe,
	Panel,
	Setup,
	Block,
}

Url :: struct {
	file:    bool,
	missing: bool, // no filesystem representation
	buf:     [4200]u8,
}

Win :: struct {
	number:        int,
	open:          bool,
	foreign_sheet: bool, // a sheet this package did not start
	sheet:         rawptr, // the attached panel
}

Panel :: struct {
	live:       bool,
	title:      string,
	message:    string,
	prompt:     string,
	ext:        [64]string,
	ext_n:      int,
	configured: bool,
	creator:    mem.Allocator, // allocator that cloned the strings; set only when configured
	parent:     int,
	urls_set:   bool,
	url_n:      int,
	urls:       [4]Url,
}

// A completion block copy held by "AppKit", independent of the panel's lifetime.
Held :: struct {
	used:  bool,
	block: rawptr,
	panel: rawptr,
}

Observer :: struct {
	live:   bool,
	window: rawptr,
	block:  rawptr, // the center's copy
}

Counters :: struct {
	panels_new, panels_rel:   int,
	blocks_new, blocks_rel:   int,
	copies, disposed:         int,
	obs_new, obs_rel:         int,
	obs_copies, obs_disposed: int,
	begins, ends, end_misses: int,
	windows_queried:          int,
}

World :: struct {
	app_ready: bool,
	on_panel_new: proc(),
	fail:            Stage,
	wins:            [16]Win,
	panels:          [16]Panel,
	held:            [16]Held,
	observers:       [16]Observer,
	c:               Counters,
	inline_response: int, // -1 none; otherwise complete inside begin_sheet
	sync_end:        bool, // AppKit completes synchronously inside endSheet
	on_begin:        proc(),
	on_end:          proc(),
}

W: World
G: fs.Presenter // the production presenter, for delegation

Data :: struct {
	req:    fs.Request,
	reason: fs.Reason,
	began:  bool,
	status: fs.Status,
	n:      int,
	buf:    [8]u8,
	counts: fs.Test_Counts,
}

g_req: fs.Request
g_reentry: int
g_real_list: rawptr
g_object: rawptr
g_sheet: rawptr

install_fake :: proc() -> fs.Presenter {
	p := G
	p.app_ready = f_app_ready
	p.window = f_window
	p.has_sheet = f_has_sheet
	p.observe = f_observe
	p.unobserve = f_unobserve
	p.panel_new = f_panel_new
	p.panel_setup = f_panel_setup
	p.block_new = f_block_new
	p.begin_sheet = f_begin_sheet
	p.end_sheet = f_end_sheet
	p.release_panel = f_release_panel
	p.release_block = f_release_block
	p.urls = f_urls
	p.url_count = f_url_count
	p.url_at = f_url_at
	p.url_is_file = f_url_is_file
	p.url_path = f_url_path
	return p
}

new_world :: proc() {
	for i in 0 ..< len(W.panels) {
		clear_panel(&W.panels[i])
	}
	W = World {
		inline_response = -1,
	}
	for i in 0 ..< len(W.wins) {
		W.wins[i] = Win {
			number = 100 + i,
			open   = true,
		}
	}
	G = fs.test_production()
	fs.test_install(install_fake())
}

// May run under runtime.default_context() (from an Objective-C block), so it frees with the
// allocator that made the strings, never with context.allocator. An unconfigured panel owns
// nothing and needs no allocator.
clear_panel :: proc(p: ^Panel) {
	if p.configured {
		a := p.creator
		delete(p.title, a)
		delete(p.message, a)
		delete(p.prompt, a)
		for i in 0 ..< p.ext_n {
			delete(p.ext[i], a)
		}
	}
	p^ = {}
}

win_of :: proc(number: int) -> ^Win {
	for i in 0 ..< len(W.wins) {
		if W.wins[i].number == number {
			return &W.wins[i]
		}
	}
	return nil
}

f_window :: proc(number: int) -> rawptr {
	W.c.windows_queried += 1
	if W.fail == .Window {
		return nil
	}
	w := win_of(number)
	if w == nil || !w.open {
		return nil
	}
	return rawptr(w)
}

f_has_sheet :: proc(window: rawptr) -> bool {
	w := (^Win)(window)
	return w.sheet != nil || w.foreign_sheet
}

f_observe :: proc(window: rawptr, id: u64) -> rawptr {
	if W.fail == .Observe {
		return nil
	}
	for i in 0 ..< len(W.observers) {
		o := &W.observers[i]
		if !o.live {
			blk := fs.test_close_block(id)
			o.block = _Block_copy(blk) // the center's own copy
			_Block_release(blk) // the creator's ownership
			W.c.obs_new += 1
			W.c.obs_copies += 1
			o.live, o.window = true, window
			return rawptr(o)
		}
	}
	return nil
}

f_unobserve :: proc(token: rawptr) {
	W.c.obs_rel += 1
	o := (^Observer)(token)
	check(o.live, "unobserve of a live observer")
	_Block_release(o.block)
	W.c.obs_disposed += 1
	o^ = {}
}

f_app_ready :: proc() -> bool {
	return W.app_ready
}

f_panel_new :: proc() -> rawptr {
	if W.on_panel_new != nil {
		callback := W.on_panel_new
		W.on_panel_new = nil
		callback()
	}
	if W.fail == .Panel {
		return nil
	}
	for i in 0 ..< len(W.panels) {
		if !W.panels[i].live {
			W.panels[i].live = true
			W.c.panels_new += 1
			return rawptr(&W.panels[i])
		}
	}
	return nil
}

f_panel_setup :: proc(panel: rawptr, title, message, prompt: string, extensions: []string) -> bool {
	if W.fail == .Setup {
		return false
	}
	p := (^Panel)(panel)
	a := context.allocator
	p.creator = a
	p.title, p.message, p.prompt = strings.clone(title, a), strings.clone(message, a), strings.clone(prompt, a)
	for e, i in extensions {
		if i < len(p.ext) {
			p.ext[i] = strings.clone(e, a)
			p.ext_n = i + 1
		}
	}
	p.configured = true
	return true
}

f_block_new :: proc(id: u64) -> rawptr {
	if W.fail == .Block {
		return nil
	}
	b := G.block_new(id)
	if b != nil {
		W.c.blocks_new += 1
	}
	return b
}

f_release_block :: proc(block: rawptr) {
	W.c.blocks_rel += 1
	G.release_block(block)
}

f_release_panel :: proc(panel: rawptr) {
	W.c.panels_rel += 1
	p := (^Panel)(panel)
	check(p.live, "release of a live panel")
	clear_panel(p)
}

// AppKit copies the block it is handed and holds the copy until it disposes it.
hold :: proc(panel, block: rawptr) {
	for i in 0 ..< len(W.held) {
		if !W.held[i].used {
			W.held[i] = Held {
				used  = true,
				block = _Block_copy(block),
				panel = panel,
			}
			W.c.copies += 1
			return
		}
	}
	check(false, "a free held-copy slot")
}

held_for :: proc(panel: rawptr) -> ^Held {
	for i in 0 ..< len(W.held) {
		if W.held[i].used && W.held[i].panel == panel {
			return &W.held[i]
		}
	}
	return nil
}

dispose :: proc(h: ^Held) {
	if h != nil && h.used {
		_Block_release(h.block)
		W.c.disposed += 1
		h^ = {}
	}
}

f_begin_sheet :: proc(panel, window, block: rawptr) {
	p := (^Panel)(panel)
	w := (^Win)(window)
	check(p.configured, "a configured panel is started")
	check(w.sheet == nil && !w.foreign_sheet, "the parent shows no sheet")
	hold(panel, block)
	p.parent = w.number
	w.sheet = panel
	W.c.begins += 1
	if W.on_begin != nil {
		W.on_begin()
	}
	if W.inline_response >= 0 {
		appkit_finish(w.number, W.inline_response)
	}
}

f_end_sheet :: proc(owner: int, panel: rawptr) {
	W.c.ends += 1
	w := win_of(owner)
	if w == nil || w.sheet != panel {
		W.c.end_misses += 1
		return
	}
	w.sheet = nil
	if W.on_end != nil {
		W.on_end()
	}
	if h := held_for(panel); W.sync_end && h != nil {
		invoke(h.block, 0)
		dispose(h)
	}
}

f_urls :: proc(panel: rawptr) -> rawptr {
	p := (^Panel)(panel)
	if !p.urls_set {
		return nil
	}
	return rawptr(p)
}

f_url_count :: proc(urls: rawptr) -> int {
	return (^Panel)(urls).url_n
}

f_url_at :: proc(urls: rawptr, index: int) -> rawptr {
	p := (^Panel)(urls)
	if index < 0 || index >= p.url_n {
		return nil
	}
	return rawptr(&p.urls[index])
}

f_url_is_file :: proc(url: rawptr) -> bool {
	return (^Url)(url).file
}

f_url_path :: proc(url: rawptr) -> cstring {
	u := (^Url)(url)
	if u.missing {
		return nil
	}
	return cstring(raw_data(u.buf[:]))
}

// ---- the system side: block ABI ----------------------------------------------------------

// Invokes a block through its documented literal: invoke(block, response).
invoke :: proc(block: rawptr, response: int) {
	lit := (^Block_Literal)(block)
	check(lit.isa != nil && lit.invoke != nil, "a genuine block literal")
	f := (proc "c" (rawptr, rawptr))(lit.invoke)
	f(block, rawptr(uintptr(response)))
}

// The user (or the system) ends the sheet of window `number` with a response, once.
appkit_finish :: proc(number: int, response: int) {
	w := win_of(number)
	check(w != nil && w.sheet != nil, "a sheet to finish")
	h := held_for(w.sheet)
	check(h != nil, "a held completion copy")
	w.sheet = nil
	invoke(h.block, response)
	dispose(h)
}

// The system disposes its copies of blocks it will never invoke.
dispose_all :: proc() {
	for i in 0 ..< len(W.held) {
		dispose(&W.held[i])
	}
}

// The parent closes: the real observer blocks run through the block ABI, then the window goes.
close_window :: proc(number: int) {
	w := win_of(number)
	check(w != nil, "a window to close")
	for i in 0 ..< len(W.observers) {
		o := &W.observers[i]
		if o.live && o.window == rawptr(w) {
			b := _Block_copy(o.block) // the center keeps the block alive while it runs
			invoke(b, 0) // a nil notification
			_Block_release(b)
		}
	}
	w.open = false
}

panel_of :: proc(number: int) -> ^Panel {
	w := win_of(number)
	check(w != nil && w.sheet != nil, "an attached sheet")
	return (^Panel)(w.sheet)
}

held_of :: proc(number: int) -> ^Held {
	h := held_for(panel_of(number))
	check(h != nil, "a held completion copy")
	return h
}

set_url :: proc(p: ^Panel, index: int, path: string, file := true) {
	u := &p.urls[index]
	u^ = {}
	u.file = file
	copy(u.buf[:], path)
	if index >= p.url_n {
		p.url_n = index + 1
	}
	p.urls_set = true
}

// ---- helpers ---------------------------------------------------------------------------

OWNER :: 100
OWNER_B :: 101
OWNER_C :: 102

// The extension backing store outlives every request (a slice literal in a returning
// procedure would dangle).
OPT_EXTENSIONS := [2]string{"pdf", "epub"}

opts :: proc() -> fs.Options {
	return fs.Options{title = "Choose", message = "Pick one file", prompt = "Open", extensions = OPT_EXTENSIONS[:]}
}

begin_ok :: proc(owner: int, o: fs.Options) -> fs.Request {
	r, _, ok := fs.begin(owner, o)
	check(ok && r != 0, "begin succeeds")
	return r
}

start :: proc(owner: int) -> fs.Request {
	return begin_ok(owner, opts())
}

begin_fails :: proc(owner: int, want: fs.Reason, o: fs.Options) {
	r, why, ok := fs.begin(owner, o)
	if ok || r != 0 || why != want {
		fmt.eprintfln("begin(owner=%d) rejected with an unexpected reason (%v, wanted %v)", owner, why, want)
	}
	check(!ok && r == 0 && why == want, "begin is rejected with the documented reason")
}

SENTINEL :: 0xA5

poll_text :: proc(r: fs.Request, cap_bytes := 64) -> (status: fs.Status, text: string) {
	buf := make([]u8, cap_bytes)
	defer delete(buf)
	for i in 0 ..< len(buf) {
		buf[i] = SENTINEL
	}
	s, n := fs.poll(r, buf)
	if s != .Chosen {
		check(n == 0, "no count without a chosen result")
		for b in buf {
			check(b == SENTINEL, "a non-chosen result writes nothing")
		}
		return s, ""
	}
	for i in n ..< len(buf) {
		check(buf[i] == SENTINEL, "nothing is written past the count")
	}
	return s, strings.clone(string(buf[:n]), context.temp_allocator)
}

baseline :: proc(name: string) {
	dispose_all()
	n := fs.test_counts()
	check(n.records == 0 && n.observers == 0 && n.sheets == 0 && n.pins == 0, name)
	check(n.acquired == n.released, "every acquired resource was released")
	check(fs.test_native_clear(), "no native reference is kept")
	c := W.c
	check(c.panels_new == c.panels_rel, "panels balance")
	check(c.blocks_new == c.blocks_rel, "creator block ownership balances")
	check(c.copies == c.disposed, "AppKit's block copies balance")
	check(c.obs_new == c.obs_rel && c.obs_copies == c.obs_disposed, "observers balance")
	for p in W.panels {
		check(!p.live, "no panel left alive")
	}
	for o in W.observers {
		check(!o.live, "no observer left alive")
	}
}

// ---- scenarios -------------------------------------------------------------------------

validation :: proc() {
	new_world()
	bad_text := [?]string{"a\x00b", "\xff\xfe", "\xc3"}
	for s in bad_text {
		begin_fails(OWNER, .Invalid, fs.Options{title = s})
		begin_fails(OWNER, .Invalid, fs.Options{message = s})
		begin_fails(OWNER, .Invalid, fs.Options{prompt = s})
	}
	bad_ext := [?]string{"", ".pdf", "p.df", "p df", "*", "*.pdf", "a/b", "é", "pdf\x00", "abcdefghijklmnopq"}
	for e in bad_ext {
		list := [2]string{"pdf", e}
		begin_fails(OWNER, .Invalid, fs.Options{extensions = list[:]})
		one := [1]string{e}
		begin_fails(OWNER, .Invalid, fs.Options{extensions = one[:]})
	}
	begin_fails(0, .Invalid, opts())
	begin_fails(-4, .Invalid, opts())
	check(W.c.panels_new == 0 && W.c.obs_new == 0 && W.c.blocks_new == 0, "no native object for a malformed request")
	check(W.c.windows_queried == 0, "the parent is not even resolved")
	baseline("table empty after rejections")
	// An empty extension list and empty optional texts are valid and unrestricted.
	r := begin_ok(OWNER, fs.Options{prompt = "Go"})
	check(W.panels[0].ext_n == 0 && W.panels[0].prompt == "Go" && W.panels[0].title == "", "unrestricted request")
	fs.cancel(r)
	baseline("unrestricted request cancelled")
	check(fs.MAX_EXTENSIONS == 64, "public limit is 64")
	// Distinct suffixes make both truncation and reordering observable.
	text: [65][3]u8
	filters: [65]string
	for &bytes, i in text {
		bytes = {'x', '0' + u8(i / 10), '0' + u8(i % 10)}
		filters[i] = string(bytes[:])
	}
	for count in ([2]int{48, 64}) {
		r = begin_ok(OWNER, fs.Options{extensions = filters[:count]})
		panel := panel_of(OWNER)
		check(panel.ext_n == count, "all extensions reach the presenter")
		for ext, i in filters[:count] {
			check(panel.ext[i] == ext, "extensions retain their order")
		}
		fs.cancel(r)
		baseline("long filter cancelled")
	}
	begin_fails(OWNER, .Invalid, fs.Options{extensions = filters[:]})
	baseline("65 extensions rejected")
	// An unknown parent is unavailable, a closed parent too.
	begin_fails(9999, .Unavailable, opts())
	W.wins[0].open = false
	begin_fails(OWNER, .Unavailable, opts())
	baseline("missing and closed parents")
}

worker :: proc() {
	new_world()
	check(pthread_main_np() == 1, "the fixture runs on the main thread")
	r := start(OWNER)
	d := Data {
		req = r,
	}
	for i in 0 ..< len(d.buf) {
		d.buf[i] = SENTINEL
	}
	before := fs.test_counts()
	win_calls := W.c.windows_queried
	{
		th := thread.create_and_start_with_data(&d, worker_main)
		thread.join(th)
		thread.destroy(th)
	}
	check(d.reason == .Unavailable && !d.began, "a worker begin is unavailable")
	check(d.status == .Unavailable && d.n == 0, "a worker poll is unavailable")
	for b in d.buf {
		check(b == SENTINEL, "a worker poll writes nothing")
	}
	check(W.c.windows_queried == win_calls, "a worker never reaches AppKit")
	check(d.counts == before && fs.test_counts() == before, "a worker touches no shared state")
	// The request survived the worker's cancel and poll: the main thread still completes it.
	s, _ := poll_text(r)
	check(s == .Pending, "still pending after worker calls")
	set_url(panel_of(OWNER), 0, "/gekko/worker.pdf")
	appkit_finish(OWNER, 1)
	text: string
	s, text = poll_text(r)
	check(s == .Chosen && text == "/gekko/worker.pdf", "the main thread consumes the result")
	baseline("worker rejection")
}

worker_main :: proc(p: rawptr) {
	d := (^Data)(p)
	nr, why, ok := fs.begin(OWNER_B, opts())
	d.reason, d.began = why, ok || nr != 0
	d.status, d.n = fs.poll(d.req, d.buf[:])
	fs.cancel(d.req)
	d.counts = fs.test_counts()
}

lifecycle :: proc() {
	new_world()
	r := start(OWNER)
	p := panel_of(OWNER)
	check(p.parent == OWNER && p.configured, "the sheet starts on the requested parent")
	check(p.title == "Choose" && p.message == "Pick one file" && p.prompt == "Open", "options reach the panel")
	check(p.ext_n == 2 && p.ext[0] == "pdf" && p.ext[1] == "epub", "the whole filter reaches the panel")
	n := fs.test_counts()
	check(n.records == 1 && n.observers == 1 && n.sheets == 1 && n.pins == 0, "one pending request")
	check(W.c.blocks_new == 1 && W.c.blocks_rel == 1, "the creator's block ownership ended after handoff")
	check(W.c.copies == 1 && W.c.disposed == 0, "AppKit holds one copy")
	s, _ := poll_text(r)
	check(s == .Pending, "pending")
	set_url(p, 0, "/Users/example/Documents/é book.pdf")
	appkit_finish(OWNER, 1)
	n = fs.test_counts()
	check(n.records == 1 && n.observers == 1 && n.sheets == 0, "an unread result keeps only the owner and the observer")
	check(W.c.panels_new == W.c.panels_rel, "the panel is released at completion, without polling")
	check(W.c.copies == W.c.disposed, "the delivered block copy is gone")
	// The owner is still reserved until consumed.
	begin_fails(OWNER, .Busy, opts())
	text: string
	s, text = poll_text(r)
	check(s == .Chosen && text == "/Users/example/Documents/é book.pdf", "exact bytes")
	s, _ = poll_text(r)
	check(s == .Stale, "a consumed handle is stale")
	fs.cancel(r) // stale: no effect
	baseline("one full lifecycle")
	// Reuse of the parent after consumption gets a fresh, larger request.
	r2 := start(OWNER)
	check(r2 > r, "request ids increase")
	s, _ = poll_text(r)
	check(s == .Stale, "the old handle stays stale")
	fs.cancel(r2)
	check(fs.test_counts().records == 0, "cancel consumes at once")
	baseline("reuse")
}

responses :: proc() {
	new_world()
	r := start(OWNER)
	appkit_finish(OWNER, 0) // NSModalResponseCancel
	s, _ := poll_text(r)
	check(s == .Cancelled, "user cancel")
	for response in ([]int{2, -1, 1000, 7}) {
		r = start(OWNER)
		appkit_finish(OWNER, response)
		s, _ = poll_text(r)
		check(s == .Failed, "an unexpected response fails")
	}
	baseline("responses")
}

owners :: proc() {
	new_world()
	a := start(OWNER)
	b := start(OWNER_B)
	check(a != b, "distinct requests")
	begin_fails(OWNER, .Busy, opts())
	begin_fails(OWNER_B, .Busy, opts())
	// A parent already showing a foreign sheet is busy before any native object is made.
	win_of(OWNER_C).foreign_sheet = true
	panels := W.c.panels_new
	begin_fails(OWNER_C, .Busy, opts())
	check(W.c.panels_new == panels && W.c.obs_new == 2, "a busy parent creates nothing")
	check(fs.test_counts().records == 2, "the rejected reservation was rolled back")
	win_of(OWNER_C).foreign_sheet = false
	// Complete B; A is unaffected.
	set_url(panel_of(OWNER_B), 0, "/gekko/b.txt")
	appkit_finish(OWNER_B, 1)
	s, _ := poll_text(a)
	check(s == .Pending, "owner A unaffected")
	text: string
	s, text = poll_text(b)
	check(s == .Chosen && text == "/gekko/b.txt", "owner B result")
	fs.cancel(a)
	check(fs.test_counts().records == 0, "both consumed")
	// Fill the record storage: the next owner cannot allocate; nothing leaks.
	reqs: [8]fs.Request
	for i in 0 ..< 8 {
		reqs[i] = start(100 + i)
	}
	begin_fails(108, .Allocation, opts())
	check(fs.test_counts().records == 8, "a full table holds")
	for q in reqs {
		fs.cancel(q)
	}
	baseline("owners")
}

setup_failures :: proc() {
	for stage in ([]Stage{.Window, .Observe, .Panel, .Setup, .Block}) {
		new_world()
		W.fail = stage
		want := fs.Reason.Unavailable if stage == .Window else fs.Reason.Allocation
		begin_fails(OWNER, want, opts())
		check(W.c.begins == 0, "the sheet was never started")
		check(W.c.ends == 0, "a sheet that never started is never ended")
		baseline("rollback after a failed acquisition")
		// The parent is immediately usable again.
		W.fail = .None
		r := start(OWNER)
		fs.cancel(r)
		baseline("reuse after rollback")
	}
}

inline_completion :: proc() {
	new_world()
	// A chosen result delivered while begin_sheet is still running.
	W.inline_response = 1
	W.on_begin = proc() {
		set_url(&W.panels[0], 0, "/gekko/inline.pdf")
	}
	r := start(OWNER)
	n := fs.test_counts()
	check(n.records == 1 && n.sheets == 0 && n.observers == 1 && n.pins == 0, "inline completion releases the sheet at once")
	s, text := poll_text(r)
	check(s == .Chosen && text == "/gekko/inline.pdf", "the inline result")
	baseline("inline chosen")
	// Inline user cancel.
	W.inline_response = 0
	W.on_begin = nil
	r = start(OWNER)
	s, _ = poll_text(r)
	check(s == .Cancelled, "inline cancel")
	baseline("inline cancel")
	// Inline completion and a cancel before any poll: still balanced.
	W.inline_response = 0
	r = start(OWNER)
	fs.cancel(r)
	baseline("inline then cancel")
}

duplicates :: proc() {
	new_world()
	r := start(OWNER)
	p := panel_of(OWNER)
	h := held_of(OWNER)
	set_url(p, 0, "/gekko/one.pdf")
	invoke(h.block, 1) // the real completion
	invoke(h.block, 0) // a duplicate with a different response
	check(fs.test_counts().records == 1, "a duplicate resolves the same record once")
	s, text := poll_text(r)
	check(s == .Chosen && text == "/gekko/one.pdf", "the first completion wins")
	// A late invocation of the same copy after consumption resolves nothing.
	invoke(h.block, 1)
	check(fs.test_counts().records == 0, "a late invocation after consumption creates nothing")
	win_of(OWNER).sheet = nil
	dispose(h)
	// A late invocation after cancel resolves no record and cannot reach a newer request.
	r2 := start(OWNER)
	h2 := held_of(OWNER)
	b2 := _Block_copy(h2.block) // this copy outlives the discard, as a delayed AppKit callback would
	W.c.copies += 1
	fs.cancel(r2)
	dispose(h2) // AppKit drops its own copy; the delayed one below is still alive
	r3 := start(OWNER)
	set_url(panel_of(OWNER), 0, "/gekko/new.pdf")
	invoke(b2, 1) // the discarded request's completion arrives late
	s, _ = poll_text(r3)
	check(s == .Pending, "a discarded request's late completion cannot reach a newer request")
	appkit_finish(OWNER, 1)
	s, text = poll_text(r3)
	check(s == .Chosen && text == "/gekko/new.pdf", "the newer request is its own")
	_Block_release(b2)
	W.c.disposed += 1
	baseline("duplicates and late completions")
}

cancel_reentry :: proc() {
	new_world()
	// AppKit completes synchronously inside endSheet; the application's own reaction polls and
	// cancels again from inside the callback chain.
	W.sync_end = true
	r := start(OWNER)
	g_req = r
	W.on_end = proc() {
		g_reentry += 1
		fs.cancel(g_req) // reentrant cancel: the handle is already consumed
		s, _ := fs.poll(g_req, nil)
		check(s == .Stale, "reentrant poll sees a stale handle")
	}
	fs.cancel(r)
	check(g_reentry == 1, "the sheet was ended exactly once")
	check(W.c.ends == 1, "one end call")
	baseline("cancel reentry")
	// Cancel without any callback ever arriving: nothing depends on one.
	W.sync_end = false
	W.on_end = nil
	r = start(OWNER)
	fs.cancel(r)
	check(fs.test_counts().records == 0 && fs.test_counts().sheets == 0, "released without a callback")
	check(W.c.panels_new == W.c.panels_rel, "the panel is gone before AppKit calls back")
	dispose_all() // AppKit drops its never-invoked copy
	baseline("disposal without invocation")
}

parent_close :: proc() {
	// Close with a pending sheet: ended once, everything released, no polling needed.
	new_world()
	r := start(OWNER)
	close_window(OWNER)
	check(W.c.ends == 1, "the matching sheet was ended once")
	s, _ := poll_text(r)
	check(s == .Stale, "closed parent: stale")
	baseline("close pending")
	// Close with an unread choice: revoked, not delivered.
	new_world()
	r = start(OWNER)
	set_url(panel_of(OWNER), 0, "/gekko/unread.pdf")
	appkit_finish(OWNER, 1)
	check(fs.test_counts().records == 1 && fs.test_counts().observers == 1, "unread result and its observer wait")
	close_window(OWNER)
	check(W.c.ends == 0, "no sheet is left to end")
	s, _ = poll_text(r)
	check(s == .Stale, "an unread choice is revoked by parent close")
	baseline("close unread")
	// Close during setup: begin fails, no handle, nothing leaks, the end is requested at most once.
	new_world()
	W.on_begin = proc() {
		close_window(OWNER)
	}
	rq, why, ok := fs.begin(OWNER, opts())
	check(!ok && rq == 0 && why == .Unavailable, "a parent closed during setup rejects the request")
	check(W.c.ends <= 1, "at most one end")
	baseline("close during setup")
}

Url_Case :: struct {
	name:   string,
	setup:  proc(p: ^Panel),
	status: fs.Status,
	text:   string,
}

urls :: proc() {
	new_world()
	// zero URLs, one non-file, two files, a missing and an empty representation
	cases := [?]Url_Case {
		{"no url list", proc(_: ^Panel) {}, .Failed, ""},
		{"empty list", proc(p: ^Panel) {p.urls_set = true}, .Failed, ""},
		{"nonfile", proc(p: ^Panel) {set_url(p, 0, "/x/y.pdf", false)}, .Failed, ""},
		{"two files", proc(p: ^Panel) {
				set_url(p, 0, "/x/a.pdf")
				set_url(p, 1, "/x/b.pdf")
			}, .Failed, ""},
		{"missing representation", proc(p: ^Panel) {
				set_url(p, 0, "/x")
				p.urls[0].missing = true
			}, .Failed, ""},
		{"empty path", proc(p: ^Panel) {set_url(p, 0, "")}, .Failed, ""},
		{"one file", proc(p: ^Panel) {set_url(p, 0, "/x/a b/é.pdf")}, .Chosen, "/x/a b/é.pdf"},
	}
	for c in cases {
		r := start(OWNER)
		c.setup(panel_of(OWNER))
		appkit_finish(OWNER, 1)
		s, text := poll_text(r)
		check(s == c.status && text == c.text, c.name)
	}
	// 4095 bytes plus the NUL fit; 4096 bytes without a NUL in the bounded buffer are truncated.
	long := make([]u8, 4096)
	defer delete(long)
	for i in 0 ..< len(long) {
		long[i] = 'a'
	}
	long[0] = '/'
	r := start(OWNER)
	set_url(panel_of(OWNER), 0, string(long[:4095]))
	appkit_finish(OWNER, 1)
	s, text := poll_text(r, 8192)
	check(s == .Chosen && len(text) == 4095 && text == string(long[:4095]), "4095 bytes fit exactly")
	r = start(OWNER)
	set_url(panel_of(OWNER), 0, string(long[:4096]))
	appkit_finish(OWNER, 1)
	s, text = poll_text(r, 8192)
	check(s == .Failed && text == "", "4096 bytes are truncated and refused")
	// A short output slice consumes as failed and writes nothing; the result is not delivered twice.
	r = start(OWNER)
	set_url(panel_of(OWNER), 0, "/gekko/short.pdf")
	appkit_finish(OWNER, 1)
	s, text = poll_text(r, 5)
	check(s == .Failed && text == "", "short output")
	s, _ = poll_text(r, 64)
	check(s == .Stale, "a short poll still consumed the result")
	// Exactly fitting output.
	r = start(OWNER)
	set_url(panel_of(OWNER), 0, "/gekko/fit.pdf")
	appkit_finish(OWNER, 1)
	s, text = poll_text(r, 14)
	check(s == .Chosen && text == "/gekko/fit.pdf", "exact capacity")
	// The source changes after completion: the copy is already made.
	r = start(OWNER)
	p := panel_of(OWNER)
	set_url(p, 0, "/gekko/before.pdf")
	appkit_finish(OWNER, 1)
	for i in 0 ..< len(p.urls[0].buf) {
		p.urls[0].buf[i] = 'Z'
	}
	s, text = poll_text(r)
	check(s == .Chosen && text == "/gekko/before.pdf", "source mutation after the copy")
	baseline("urls")
}

exhaustion :: proc() {
	new_world()
	fs.test_set_last_id(max(u64))
	before := fs.test_counts()
	begin_fails(OWNER, .Unavailable, opts())
	check(fs.test_counts() == before && W.c.obs_new == 0, "id exhaustion fails closed without state")
	fs.test_set_last_id(max(u64) - 1)
	r := start(OWNER)
	check(u64(r) == max(u64), "the last id is still issued once")
	fs.cancel(r)
	begin_fails(OWNER, .Unavailable, opts())
	baseline("exhaustion")
}

// The production URL accessors against real Foundation objects (no panel, no file access).
real_urls :: proc() {
	new_world()
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	path := NS.String.alloc()->initWithOdinString("/gekko-sheet-fixture/a b/book.pdf")
	defer path->release()
	web := NS.String.alloc()->initWithOdinString("https://example.invalid/a.pdf")
	defer web->release()
	url_cls := cls("NSURL")
	file_url := rawptr(intrinsics.objc_send(Obj, url_cls, "fileURLWithPath:", path))
	web_url := rawptr(intrinsics.objc_send(Obj, url_cls, "URLWithString:", web))
	check(file_url != nil && web_url != nil, "real URLs")
	check(G.url_is_file(file_url) && !G.url_is_file(web_url), "production file URL classification")
	rep := G.url_path(file_url)
	check(rep != nil && string(rep) == "/gekko-sheet-fixture/a b/book.pdf", "production filesystem representation")
	arr_cls := cls("NSArray")
	one := rawptr(intrinsics.objc_send(Obj, arr_cls, "arrayWithObject:", (Obj)(file_url)))
	check(G.url_count(one) == 1 && G.url_at(one, 0) == file_url, "production URL list access")
	// Hybrid presenter: fake panel and sheet, real NSArray of real NSURLs read by production code.
	hybrid := install_fake()
	hybrid.urls = proc(_: rawptr) -> rawptr {return g_real_list}
	hybrid.url_count = G.url_count
	hybrid.url_at = G.url_at
	hybrid.url_is_file = G.url_is_file
	hybrid.url_path = G.url_path
	fs.test_install(hybrid)
	g_real_list = one
	r := start(OWNER)
	appkit_finish(OWNER, 1)
	s, text := poll_text(r)
	check(s == .Chosen && text == "/gekko-sheet-fixture/a b/book.pdf", "real NSURL through the production extraction")
	g_real_list = rawptr(intrinsics.objc_send(Obj, arr_cls, "arrayWithObject:", (Obj)(web_url)))
	r = start(OWNER)
	appkit_finish(OWNER, 1)
	s, _ = poll_text(r)
	check(s == .Failed, "a real nonfile URL fails")
	g_real_list = rawptr(intrinsics.objc_send(Obj, arr_cls, "array"))
	r = start(OWNER)
	appkit_finish(OWNER, 1)
	s, _ = poll_text(r)
	check(s == .Failed, "a real empty list fails")
	baseline("real urls")
}

// Real NSNotificationCenter delivery of the parent-close observer, with a plain NSObject as the
// notification object. No window exists.
real_observer :: proc() {
	new_world()
	pool := NS.AutoreleasePool.alloc()->init()
	defer pool->drain()
	object := intrinsics.objc_send(Obj, intrinsics.objc_send(Obj, cls("NSObject"), "alloc"), "init")
	defer intrinsics.objc_send(nil, object, "release")
	other := intrinsics.objc_send(Obj, intrinsics.objc_send(Obj, cls("NSObject"), "alloc"), "init")
	defer intrinsics.objc_send(nil, other, "release")
	g_object = rawptr(object)
	// The plain object stands in for the parent window; the real center and block observe it.
	h := install_fake()
	h.window = proc(number: int) -> rawptr {
		if number == OWNER {
			return g_object
		}
		return nil
	}
	h.has_sheet = proc(_: rawptr) -> bool {return false}
	h.observe = G.observe
	h.unobserve = G.unobserve
	h.begin_sheet = proc(panel, _, block: rawptr) {
		hold(panel, block)
		g_sheet = panel
	}
	h.end_sheet = proc(_: int, panel: rawptr) {
		W.c.ends += 1
		check(g_sheet == panel, "the matching sheet is ended")
		g_sheet = nil
	}
	fs.test_install(h)
	r := start(OWNER)
	name := NS.String.alloc()->initWithOdinString("NSWindowWillCloseNotification")
	defer name->release()
	center := intrinsics.objc_send(Obj, cls("NSNotificationCenter"), "defaultCenter")
	intrinsics.objc_send(nil, center, "postNotificationName:object:", name, other) // another object closes
	s, _ := poll_text(r)
	check(s == .Pending && W.c.ends == 0, "another window's close does not touch the request")
	intrinsics.objc_send(nil, center, "postNotificationName:object:", name, object)
	check(W.c.ends == 1, "the parent's close ended the sheet once")
	s, _ = poll_text(r)
	check(s == .Stale, "closed through the real notification center")
	intrinsics.objc_send(nil, center, "postNotificationName:object:", name, object)
	check(W.c.ends == 1, "the removed observer is silent")
	baseline("real observer")
}

prewarm_worker :: proc(result: ^bool) {
	reason, ok := fs.prewarm()
	fs.discard_prewarmed()
	result^ = reason == .Unavailable && !ok
}

prewarm_reentry :: proc() {
	reason, ok := fs.prewarm()
	check(reason == .Busy && !ok, "nested prewarm is busy")
	r, _, began := fs.begin(101, {})
	check(began, "nested begin makes an independent panel")
	fs.cancel(r)
}

prewarm :: proc() {
	new_world()
	reason, ok := fs.prewarm()
	check(reason == .Unavailable && !ok && W.c == {}, "prewarm requires the existing application")
	W.app_ready = true
	W.fail = .Panel
	reason, ok = fs.prewarm()
	check(reason == .Allocation && !ok && !fs.test_prewarmed(), "failed prewarm leaves an empty slot")
	W.fail = .None
	_, ok = fs.prewarm()
	check(ok && fs.test_prewarmed(), "prewarm stores a panel")
	_, ok = fs.prewarm()
	check(ok && W.c == Counters{panels_new = 1}, "prewarm twice creates one panel without a window query or begin")

	worker_refused := false
	// lifetime: the fixture owns worker_refused until thread.destroy joins the worker.
	worker := thread.create_and_start_with_poly_data(&worker_refused, prewarm_worker) // safety: joined before worker_refused leaves scope.
	check(worker != nil, "prewarm worker starts")
	if worker == nil {return}
	thread.destroy(worker)
	check(worker_refused && W.c == Counters{panels_new = 1} && fs.test_prewarmed(), "worker prewarm and discard touch nothing")

	r, _, began := fs.begin(100, {title = "First"})
	check(began && !fs.test_prewarmed(), "begin clears the prewarmed slot")
	check(W.c.panels_new == 1 && W.c.begins == 1, "begin uses the prewarmed panel")
	fs.cancel(r)
	r, _, began = fs.begin(100, {})
	check(began && W.c.panels_new == 2 && W.c.begins == 2, "next begin builds its own panel")
	for panel in W.panels {
		if panel.live {check(panel.title == "", "new panel has no old title")}
	}
	fs.cancel(r)

	W.on_panel_new = prewarm_reentry
	_, ok = fs.prewarm()
	check(ok && fs.test_prewarmed() && W.c.panels_new == 4 && W.c.begins == 3, "outer warming survives reentry")
	W.fail = .Setup
	before := W.c.panels_rel
	_, reason, began = fs.begin(100, {})
	check(!began && reason == .Allocation && W.c.panels_rel == before+1, "failed setup releases the prewarmed panel once")
	W.fail = .None
	_, ok = fs.prewarm()
	check(ok, "prewarm after a setup failure succeeds")
	before = W.c.panels_rel
	fs.discard_prewarmed()
	fs.discard_prewarmed()
	check(!fs.test_prewarmed() && W.c.panels_rel == before+1, "discard twice releases once")
	baseline("prewarm")
}

main :: proc() {
	if pthread_main_np() != 1 || len(os.args) != 2 {
		fmt.eprintln("usage: fixture SCENARIO (on the main thread)")
		os.exit(2)
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)
	name := os.args[1]
	switch name {
	case "prewarm":
		prewarm()
	case "validation":
		validation()
	case "worker":
		worker()
	case "lifecycle":
		lifecycle()
	case "responses":
		responses()
	case "owners":
		owners()
	case "setup_failures":
		setup_failures()
	case "inline":
		inline_completion()
	case "duplicates":
		duplicates()
	case "cancel_reentry":
		cancel_reentry()
	case "parent_close":
		parent_close()
	case "urls":
		urls()
	case "exhaustion":
		exhaustion()
	case "real_urls":
		real_urls()
	case "real_observer":
		real_observer()
	case:
		fmt.eprintln("unknown scenario", name)
		os.exit(2)
	}
	for i in 0 ..< len(W.panels) {
		clear_panel(&W.panels[i])
	}
	free_all(context.temp_allocator)
	if len(track.allocation_map) > 0 || len(track.bad_free_array) > 0 {
		fmt.eprintfln("FAIL %s: %d leaked allocations, %d bad frees", name, len(track.allocation_map), len(track.bad_free_array))
		for _, a in track.allocation_map {
			fmt.eprintfln("  leak %d bytes at %v", a.size, a.location)
		}
		os.exit(3)
	}
	fmt.printfln("FIXTURE %s OK checks=%d", name, g_checks)
	os.exit(0)
}
