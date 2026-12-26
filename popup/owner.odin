// Which popup owns an event: one stack per window, its presses, held keys and focus.
package gekko_popup

MAX_DEPTH :: 4

ID :: distinct u64 // chosen by the consumer, nonzero
Focus :: distinct u64 // opaque to Gekko
Part :: distinct u32 // a row or control inside a popup; 0 is none
Token :: struct {id: ID, serial: u64} // one opening; zero is none

Outside :: enum u8 {Consume, Pass, Keep, Pass_Keep} // Keep: stay open and consume. Pass_Keep: stay open and pass
Escape :: enum u8 {Close, Report}
Chord :: enum u8 {Consume, Close_Pass, Pass} // Command, Control or Option chords the popup does not own
Other :: enum u8 {Consume, Pass} // plain keys mapped to .Other
Wheel :: enum u8 {Trap, Close_Pass, Pass} // wheel outside every layer
Activate :: enum u8 {Release, Press}
Interrupt :: enum u8 {Blur, Hide, Resize}

// The zero value is the strictest: everything is consumed, and every interrupt closes.
Policy :: struct {
	outside:     Outside,
	escape:      Escape,
	chord:       Chord,
	other:       Other,
	wheel:       Wheel,
	activate:    Activate,
	stay:        bit_set[Interrupt;u8], // these do not close it
	needs_paint: bool, // choose nothing before mark_painted
	dismiss:     bool, // a choice closes this layer and each parent that also has dismiss
	text:        bool, // holds a text field: Return repeats are delivered
}

Reason :: enum u8 {None, Requested, Outside, Escape, Chord, Wheel, Chosen, Replaced, Blur, Hide, Resize, Ended}
Closed :: struct {
	tokens:  [MAX_DEPTH]Token, // top first
	count:   int,
	reason:  Reason,
	focus:   Focus, // meaningful only when restore
	restore: bool,
}

Opening :: struct {
	id:          ID,
	rect:        Rect,
	policy:      Policy,
	focus:       Focus, // what has focus now
	parent:      Token, // zero for the first popup, otherwise the current top
	claim_press: bool, // the press now being handled opened it
	claim_key:   bool, // the key press now being handled opened it
	key_code:    u16,
}
Open_Error :: enum u8 {None, Invalid_Argument, Occupied, Stale, Depth, Press_Held, Exhausted, Ended}

Pointer_Kind :: enum u8 {Enter, Leave, Move, Down, Drag, Up} // same meaning as window.Pointer_Kind
Pointer_Event :: struct {kind: Pointer_Kind, x, y: f64, part: Part}
Key :: enum u8 {Other, Escape, Enter, Up, Down, Left, Right, Home, End, Tab, Back_Tab}
Key_Event :: struct {
	code:      u16, // physical key
	key:       Key,
	up:        bool,
	repeat:    bool,
	chord:     bool, // Command, Control or Option is held
	owned:     bool, // the popup handles this chord or key itself
	composing: bool, // an input method has marked text
}

Reply :: struct {
	consumed: bool, // false: route the event to the content
	inside:   bool, // the point is in target
	blocked:  bool, // a popup refused to close, or refused a chord
	repeat:   bool,
	target:   Token, // live popup that handles the event
	key:      Key, // for target
	part:     Part,
	chosen:   Token, // this popup's part was chosen; it may already be closed
	closed:   Closed,
}

@(private)
Layer :: struct {token: Token, rect: Rect, policy: Policy, focus: Focus, painted: bool}
@(private)
Press :: enum u8 {None, Content, Swallow, Popup}
@(private)
Last_Key :: struct {code: u16, valid, passed: bool, target, top: Token}

// A plain value without pointers. Fields are internal by convention.
Owner :: struct {
	layers:      [MAX_DEPTH]Layer,
	depth:       int,
	serial:      u64,
	ended:       bool,
	press:       Press,
	press_token: Token,
	press_part:  Part,
	held:        [4]u64, // consumed key codes 0 ..= 255
	last:        Last_Key, // the last fresh key press, for repeats
}

@(private)
rect_ok :: proc "contextless" (r: Rect) -> bool {
	return in_limit(r.x) && in_limit(r.y) && in_limit(r.w) && in_limit(r.h) && r.w > 0 && r.h > 0
}

@(private)
find :: proc "contextless" (o: ^Owner, t: Token) -> int {
	if t.serial == 0 {return -1}
	for i in 0 ..< o.depth {
		if o.layers[i].token == t {return i}
	}
	return -1
}

@(private)
hit_index :: proc "contextless" (o: ^Owner, x, y: f64) -> int {
	for i := o.depth - 1; i >= 0; i -= 1 {
		if contains(o.layers[i].rect, x, y) {return i}
	}
	return -1
}

// Closes layers[at:], top first, accumulating into c.
@(private)
cut :: proc "contextless" (o: ^Owner, at: int, reason: Reason, c: ^Closed) {
	for o.depth > at {
		l := o.layers[o.depth - 1]
		c.tokens[c.count] = l.token
		c.count += 1
		c.reason, c.focus, c.restore = reason, l.focus, reason != .Ended
		// The release of a press held by a closing layer must not reach the content.
		if o.press == .Popup && o.press_token == l.token {o.press, o.press_token, o.press_part = .Swallow, {}, 0}
		o.depth -= 1
		o.layers[o.depth] = {}
	}
}

@(private)
check :: proc "contextless" (o: ^Owner, p: Opening) -> Open_Error {
	if o.ended {return .Ended}
	if p.id == 0 || !rect_ok(p.rect) {return .Invalid_Argument}
	if o.press == .Content && !p.claim_press {return .Press_Held}
	if o.serial == max(u64) {return .Exhausted}
	return .None
}

@(private)
push :: proc "contextless" (o: ^Owner, p: Opening, focus: Focus) -> Token {
	o.serial += 1
	t := Token{p.id, o.serial}
	o.layers[o.depth] = {t, p.rect, p.policy, focus, false}
	o.depth += 1
	if p.claim_press && o.press == .Content {o.press = .Swallow}
	if p.claim_key {hold(o, p.key_code, true)}
	o.last = {}
	return t
}

open :: proc "contextless" (o: ^Owner, p: Opening) -> (Token, Open_Error) {
	if e := check(o, p); e != .None {return {}, e}
	if p.parent == {} {
		if o.depth > 0 {return {}, .Occupied}
	} else {
		i := find(o, p.parent)
		if i < 0 {return {}, .Stale}
		if i != o.depth - 1 {return {}, .Occupied}
		if o.depth == MAX_DEPTH {return {}, .Depth}
	}
	return push(o, p, p.focus), .None
}

// replace closes t and everything above it and opens p with the focus t saved.
replace :: proc "contextless" (o: ^Owner, t: Token, p: Opening) -> (n: Token, c: Closed, e: Open_Error) {
	e = check(o, p)
	if e != .None {return}
	i := find(o, t)
	if i < 0 {
		e = .Stale
		return
	}
	saved := o.layers[i].focus
	cut(o, i, .Replaced, &c)
	c.restore = false
	n = push(o, p, saved)
	return
}

// close closes t and everything above it; a stale token is a no-op.
close :: proc "contextless" (o: ^Owner, t: Token) -> (c: Closed) {
	if i := find(o, t); i >= 0 {cut(o, i, .Requested, &c)}
	return
}

interrupt :: proc "contextless" (o: ^Owner, why: Interrupt) -> (c: Closed) {
	if why != .Resize && o.press == .Content {o.press = .None}
	reason: Reason
	switch why {
	case .Blur:
		reason = .Blur
	case .Hide:
		reason = .Hide
	case .Resize:
		reason = .Resize
	}
	for o.depth > 0 && !(why in o.layers[o.depth - 1].policy.stay) {cut(o, o.depth - 1, reason, &c)}
	return
}

// end closes everything without restoring focus. Assign {} to reuse the storage.
end :: proc "contextless" (o: ^Owner) -> (c: Closed) {
	cut(o, 0, .Ended, &c)
	o.ended = true
	return
}

top :: proc "contextless" (o: ^Owner) -> Token {
	return o.layers[o.depth - 1].token if o.depth > 0 else {}
}

live :: proc "contextless" (o: ^Owner, t: Token) -> bool {return find(o, t) >= 0}

// hit returns the topmost layer under the point, or zero.
hit :: proc "contextless" (o: ^Owner, x, y: f64) -> Token {
	i := hit_index(o, x, y)
	return o.layers[i].token if i >= 0 else {}
}

set_policy :: proc "contextless" (o: ^Owner, t: Token, p: Policy) -> bool {
	i := find(o, t)
	if i < 0 {return false}
	o.layers[i].policy = p
	return true
}

set_rect :: proc "contextless" (o: ^Owner, t: Token, r: Rect) -> bool {
	i := find(o, t)
	if i < 0 || !rect_ok(r) {return false}
	if o.layers[i].rect != r {
		o.layers[i].rect = r
		o.layers[i].painted = false
	}
	return true
}

mark_painted :: proc "contextless" (o: ^Owner, t: Token) -> bool {
	i := find(o, t)
	if i < 0 {return false}
	o.layers[i].painted = true
	return true
}

// Only passive layers are above layer i.
@(private)
uncovered :: proc "contextless" (o: ^Owner, i: int) -> bool {
	for j in i + 1 ..< o.depth {
		if o.layers[j].policy.outside != .Pass_Keep {return false}
	}
	return true
}

@(private)
ready :: proc "contextless" (l: Layer) -> bool {return l.painted || !l.policy.needs_paint}

@(private)
pick :: proc "contextless" (o: ^Owner, i: int, part: Part, r: ^Reply) {
	l := o.layers[i]
	r.chosen, r.part = l.token, part
	if !l.policy.dismiss {return}
	low := i
	for low > 0 && o.layers[low - 1].policy.dismiss {low -= 1}
	cut(o, low, .Chosen, &r.closed)
}

// choose is keyboard activation of the top layer.
choose :: proc "contextless" (o: ^Owner, t: Token, part: Part) -> (r: Reply) {
	i := find(o, t)
	if part == 0 || i < 0 || i != o.depth - 1 || !ready(o.layers[i]) {return}
	r.consumed, r.target = true, t
	pick(o, i, part, &r)
	return
}

pointer :: proc "contextless" (o: ^Owner, e: Pointer_Event) -> (r: Reply) {
	switch e.kind {
	case .Enter, .Leave:
	case .Move:
		o.press, o.press_token, o.press_part = .None, {}, 0
		if o.depth == 0 {return}
		if i := hit_index(o, e.x, e.y); i >= 0 {
			r.consumed, r.inside, r.target, r.part = true, true, o.layers[i].token, e.part
			return
		}
		for i in 0 ..< o.depth {
			outside := o.layers[i].policy.outside
			r.consumed |= outside != .Pass && outside != .Pass_Keep
		}
	case .Down:
		o.press, o.press_token, o.press_part = .None, {}, 0
		if o.depth == 0 {
			o.press = .Content
			return
		}
		k := hit_index(o, e.x, e.y)
		// Decide from the top down to the layer that contains the point. Keep blocks,
		// the lowest Consume or Pass closes it and everything above, Pass_Keep is skipped.
		pass, low, kept := true, o.depth, -1
		walk: for i := o.depth - 1; i > k; i -= 1 {
			switch o.layers[i].policy.outside {
			case .Keep:
				kept = i
				break walk
			case .Consume:
				pass, low = false, i
			case .Pass:
				low = i
			case .Pass_Keep:
			}
		}
		cut(o, low, .Outside, &r.closed)
		if kept >= 0 {
			o.press = .Swallow
			r.consumed, r.blocked, r.target = true, true, o.layers[kept].token
			return
		}
		if k < 0 {
			o.press = .Content if pass else .Swallow
			r.consumed = !pass
			return
		}
		l := o.layers[k]
		r.consumed, r.inside, r.target = true, true, l.token
		o.press, o.press_token = .Popup, l.token
		if !ready(l) {return}
		r.part = e.part
		if l.policy.activate == .Press {
			if e.part != 0 {pick(o, k, e.part, &r)}
		} else {
			o.press_part = e.part
		}
	case .Drag, .Up:
		press, t, part := o.press, o.press_token, o.press_part
		if e.kind == .Up {o.press, o.press_token, o.press_part = .None, {}, 0}
		switch press {
		case .None:
			r.consumed = o.depth > 0
		case .Content:
		case .Swallow:
			r.consumed = true
		case .Popup:
			r.consumed, r.target = true, t
			i := find(o, t)
			r.inside = i >= 0 && contains(o.layers[i].rect, e.x, e.y)
			if r.inside {r.part = e.part}
			// The host numbers the part under the pointer: only the captured layer's own parts count.
			if e.kind == .Up && r.inside && part != 0 && part == e.part && hit_index(o, e.x, e.y) == i &&
			   uncovered(o, i) && ready(o.layers[i]) {
				pick(o, i, part, &r)
			}
		}
	}
	return
}

wheel :: proc "contextless" (o: ^Owner, x, y: f64) -> (r: Reply) {
	if i := hit_index(o, x, y); i >= 0 {
		r.consumed, r.inside, r.target = true, true, o.layers[i].token
		return
	}
	for o.depth > 0 {
		switch o.layers[o.depth - 1].policy.wheel {
		case .Trap:
			r.consumed, r.blocked, r.target = true, true, top(o)
			return
		case .Pass:
			return
		case .Close_Pass:
			cut(o, o.depth - 1, .Wheel, &r.closed)
		}
	}
	return
}

@(private)
held :: proc "contextless" (o: ^Owner, code: u16) -> bool {
	return code < 256 && o.held[code / 64] & (1 << (code % 64)) != 0
}

@(private)
hold :: proc "contextless" (o: ^Owner, code: u16, on: bool) {
	if code >= 256 {return}
	if on {
		o.held[code / 64] |= 1 << (code % 64)
	} else {
		o.held[code / 64] &~= 1 << (code % 64)
	}
}

key :: proc "contextless" (o: ^Owner, e: Key_Event) -> (r: Reply) {
	if e.up {
		r.consumed = held(o, e.code)
		hold(o, e.code, false)
		// Released: a later repeat has no press to follow.
		if o.last.code == e.code {o.last = {}}
		return
	}
	same := o.last.valid && o.last.code == e.code
	if e.repeat {
		if same && o.last.passed && o.last.top == top(o) {return}
		r.consumed = o.depth > 0 || held(o, e.code)
		if !held(o, e.code) || !same || o.depth == 0 || o.last.target != top(o) {return}
		if e.key == .Escape || (e.key == .Enter && !o.layers[o.depth - 1].policy.text) {return}
		r.target, r.key, r.repeat = top(o), e.key, true
		return
	}
	fresh_key(o, e, &r)
	hold(o, e.code, r.consumed)
	// A refused chord was not delivered, so its repeats are not either.
	o.last = {e.code, true, !r.consumed, {} if r.blocked else r.target, top(o)}
	return
}

@(private)
fresh_key :: proc "contextless" (o: ^Owner, e: Key_Event, r: ^Reply) {
	if o.depth == 0 {return}
	if e.chord && !e.owned && !e.composing {
		for o.depth > 0 {
			switch o.layers[o.depth - 1].policy.chord {
			case .Consume:
				r.consumed, r.blocked, r.target = true, true, top(o)
				return
			case .Pass:
				return
			case .Close_Pass:
				cut(o, o.depth - 1, .Chord, &r.closed)
			}
		}
		return
	}
	l := o.layers[o.depth - 1]
	if !e.composing {
		if e.key == .Escape && l.policy.escape == .Close {
			r.consumed = true
			cut(o, o.depth - 1, .Escape, &r.closed)
			return
		}
		if e.key == .Other && !e.owned && l.policy.other == .Pass {return}
		if e.key == .Enter && !ready(l) {
			r.consumed = true
			return
		}
	}
	r.consumed, r.target, r.key = true, l.token, e.key
}

// claims_key answers key(o, e).consumed without changing o.
claims_key :: proc "contextless" (o: ^Owner, e: Key_Event) -> bool {
	copied := o^
	return key(&copied, e).consumed
}
