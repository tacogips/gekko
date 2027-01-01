package state

Click :: enum {
	Busy,
	Ignored,
	Opened,
	Closed,
	Menu,
	Primary,
}

// lifetime: the caller owns the registry for this call.
click :: proc(r: ^Registry, t: Token, receiver_ok, secondary: bool) -> (Click, Send_Outcome) {
	if enter(r, .Action) != .Ok {
		return .Busy, .Busy
	}
	defer leave(r, .Action)
	s := slot_of(r, Handle{t.slot, t.lifetime})
	if s == nil || s.revision != t.revision || !receiver_ok || (!s.popover && s.primary == 0) {
		return .Ignored, .Stale
	}
	if !secondary && s.primary != 0 {
		for i in 0 ..< s.nroutes {
			if s.routes[i].id == s.primary {
				s.open = false
				return .Primary, send_entered(r, t, receiver_ok, i)
			}
		}
	}
	if !s.popover {
		return .Menu, .Stale
	}
	s.open = !s.open
	return (.Opened if s.open else .Closed), .Stale
}

// lifetime: the caller owns the registry for this call.
press :: proc(r: ^Registry, t: Token, receiver_ok: bool, row: int) -> (out: Send_Outcome, closed: bool) {
	if enter(r, .Action) != .Ok {
		return .Busy, false
	}
	defer leave(r, .Action)
	s := slot_of(r, Handle{t.slot, t.lifetime})
	if s == nil || s.revision != t.revision || !s.open {
		return .Stale, false
	}
	out = send_entered(r, t, receiver_ok, row)
	if out == .Accepted || out == .Full {
		s.open = s.routes[row].keep_open
		return out, !s.open
	}
	return out, false
}

// lifetime: the caller owns the registry for this call.
dismiss :: proc(r: ^Registry, slot: u32) -> Result {
	if enter(r, .Action) != .Ok {
		return .Busy
	}
	defer leave(r, .Action)
	if slot >= MAX_SLOTS || !r.slots[slot].open {
		return .Empty
	}
	r.slots[slot].open = false
	return .Ok
}

secondary_click :: proc(event_type, modifiers: u64) -> bool {
	return event_type == 3 || event_type == 4 || (modifiers & (1 << 18)) != 0
}

Look :: enum {
	Separator,
	Command,
	Value,
	Header,
	Detail,
}

@(private)
has_prefix :: proc(text, prefix: string) -> bool {
	return len(text) >= len(prefix) && text[:len(prefix)] == prefix
}

look_of :: proc(f: Flat) -> Look {
	if f.kind == .Separator { return .Separator }
	if f.enabled { return .Command }
	if has_prefix(f.title, "Reset:") || has_prefix(f.title, "Refreshing") { return .Detail }
	if pair_absent(f.images) && !has_prefix(f.title, "Daily ") && !has_prefix(f.title, "Weekly ") {
		return .Header
	}
	return .Value
}

look_height :: proc(l: Look) -> f64 {
	switch l {
	case .Separator: return 12
	case .Command:   return 28
	case .Value, .Header: return 21
	case .Detail:    return 18
	}
	return 0
}

PANEL_WIDTH :: f64(284)

// lifetime: the caller owns the validated plan and its rows for this call.
panel_height :: proc(p: ^Plan) -> f64 {
	h := 20.0
	for i in 0 ..< p.n {
		h += look_height(look_of(p.rows[i]))
	}
	return max(h, 40.0)
}

Rect :: struct {
	x, y, w, h: f64,
}

place :: proc(button, visible: Rect, h: f64) -> (x, y: f64) {
	x, y = button.x, button.y - h - 4.0
	if visible.w > 0 && visible.h > 0 {
		x = min(x, visible.x + visible.w - PANEL_WIDTH - 6.0)
		x = max(x, visible.x + 6.0)
		y = max(y, visible.y + 6.0)
	}
	return
}
