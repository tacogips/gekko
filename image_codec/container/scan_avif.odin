package gekko_image_container

@(private) AVIF_MAX_ITEMS :: 1024

@(private)
AVIF_Box :: struct {
	kind: string, // lifetime: both fields borrow the encoded input for the scan.
	data: []u8,
}

@(private)
avif_box :: proc "contextless" (b: []u8, at: ^int, missing: Error) -> (AVIF_Box, Error) {
	if !have(b, at^, 8) {return {}, missing}
	start := at^
	size, head := u64(be32(b, start)), 8
	if size == 1 {
		head = 16
		if !have(b, start, head) {return {}, missing}
		size = u64(be32(b, start+8)) << 32 | u64(be32(b, start+12))
	} else if size == 0 {
		size = u64(len(b) - start)
	}
	if size < u64(head) {return {}, .Malformed}
	if !range_ok(u64(len(b)), u64(start), size) {return {}, missing}
	at^ = start + int(size)
	return {string(b[start+4:start+8]), b[start+head:at^]}, .None
}

@(private)
AVIF_Item :: struct {
	id: u32,
	kind: string,
	first: []u8, // lifetime: first extent borrows the encoded input until scan returns.
	extent_set, properties_set: bool,
	size, aperture: [2]u32,
	grid_targets: []u8, // lifetime: dimg IDs borrow the encoded input during scan.
	grid_id_bytes: int,
}

@(private)
AVIF_Meta :: struct {
	pitm, iinf, iloc, iprp, iref, idat: []u8, // lifetime: all slices borrow input during scan.
}

@(private)
avif_meta :: proc "contextless" (meta: []u8) -> (out: AVIF_Meta, err: Error) {
	if len(meta) < 4 {return {}, .Malformed}
	if be32(meta, 0) != 0 {return {}, .Unsupported}
	result: AVIF_Meta
	for at := 4; at < len(meta); {
		box := avif_box(meta, &at, .Malformed) or_return
		field: ^[]u8 // lifetime: points at one slice field of this call's result.
		switch box.kind {
		case "pitm": field = &result.pitm
		case "iinf": field = &result.iinf
		case "iloc": field = &result.iloc
		case "iprp": field = &result.iprp
		case "iref": field = &result.iref
		case "idat": field = &result.idat
		case: continue
		}
		if field^ != nil || len(box.data) == 0 {return {}, .Malformed}
		field^ = box.data
	}
	if len(result.pitm) < 6 || len(result.iinf) < 6 || len(result.iloc) < 8 || len(result.iprp) == 0 {
		return {}, .Malformed
	}
	return result, .None
}

@(private)
avif_read :: proc "contextless" (data: []u8, at: ^int, count: int) -> (u64, Error) {
	if !have(data, at^, count) {return 0, .Malformed}
	value: u64
	for byte in data[at^:at^+count] {
		value = value << 8 | u64(byte)
	}
	at^ += count
	return value, .None
}

@(private)
avif_find :: proc "contextless" (items: []AVIF_Item, id: u64) -> int {
	for item, index in items {
		if u64(item.id) == id {return index}
	}
	return -1
}

@(private)
avif_items :: proc "contextless" (b: []u8, storage: []AVIF_Item) -> (out: int, err: Error) {
	version := b[0]
	if version > 1 {return 0, .Unsupported}
	at := 4
	count := avif_read(b, &at, 2 if version == 0 else 4) or_return
	if count > u64(len(storage)) {return 0, .Unsupported}
	for i in 0..<int(count) {
		box := avif_box(b, &at, .Malformed) or_return
		if box.kind != "infe" || len(box.data) < 4 {return 0, .Malformed}
		info := box.data
		if info[0] != 2 && info[0] != 3 {return 0, .Unsupported}
		pos := 4
		id := avif_read(info, &pos, 2 if info[0] == 2 else 4) or_return
		protection := avif_read(info, &pos, 2) or_return
		if protection != 0 {return 0, .Unsupported}
		if id == 0 || avif_find(storage[:i], id) >= 0 || !have(info, pos, 5) {
			return 0, .Malformed
		}
		storage[i] = {id = u32(id), kind = string(info[pos:pos+4])}
	}
	if at != len(b) {return 0, .Malformed}
	return int(count), .None
}

@(private)
avif_locations :: proc "contextless" (b, file, idat: []u8, items: []AVIF_Item) -> Error {
	version := b[0]
	if version > 2 {return .Unsupported}
	offset_size := int(b[4] >> 4)
	length_size := int(b[4] & 15)
	base_size := int(b[5] >> 4)
	index_size := int(b[5] & 15)
	if max(offset_size, length_size, base_size, index_size) > 8 || (version == 0 && index_size != 0) {
		return .Unsupported
	}
	at := 6
	id_size := 4 if version == 2 else 2
	count := avif_read(b, &at, id_size) or_return
	if count > AVIF_MAX_ITEMS {return .Unsupported}
	for _ in 0..<count {
		id := avif_read(b, &at, id_size) or_return
		i := avif_find(items, id)
		if i < 0 || items[i].extent_set {return .Malformed}
		items[i].extent_set = true
		source := file
		missing := Error.Truncated
		if version != 0 {
			method := avif_read(b, &at, 2) or_return
			switch method {
			case 0:
			case 1: source, missing = idat, .Malformed
			case: return .Unsupported
			}
		}
		reference := avif_read(b, &at, 2) or_return
		if reference != 0 {return .Unsupported}
		base := avif_read(b, &at, base_size) or_return
		extents := avif_read(b, &at, 2) or_return
		if extents > AVIF_MAX_ITEMS {return .Unsupported}
		for extent in 0..<extents {
			if index_size != 0 { _ = avif_read(b, &at, index_size) or_return }
			offset := avif_read(b, &at, offset_size) or_return
			length := avif_read(b, &at, length_size) or_return
			if length == 0 {return .Malformed}
			if !range_ok(u64(len(source)), base, offset) ||
			   !range_ok(u64(len(source)), base+offset, length) {
				return missing
			}
			if extent == 0 {
				first := int(base+offset)
				items[i].first = source[first:first+int(length)]
			}
		}
	}
	return .None if at == len(b) else .Malformed
}

@(private)
avif_properties :: proc "contextless" (b: []u8, items: []AVIF_Item) -> Error {
	catalog, links: []u8 // lifetime: both borrow the iprp contents during this call.
	for at := 0; at < len(b); {
		box := avif_box(b, &at, .Malformed) or_return
		switch box.kind {
		case "ipco":
			if catalog != nil || len(box.data) == 0 {return .Malformed}
			catalog = box.data
		case "ipma":
			if links != nil || len(box.data) < 8 {return .Malformed}
			links = box.data
		}
	}
	if catalog == nil || links == nil {return .Malformed}
	properties: [AVIF_MAX_ITEMS]AVIF_Box
	count := 0
	for at := 0; at < len(catalog); {
		if count == len(properties) {return .Unsupported}
		properties[count] = avif_box(catalog, &at, .Malformed) or_return
		count += 1
	}
	version := links[0]
	flags := be32(links, 0) & 0xff_ffff
	if version > 1 || flags > 1 {return .Unsupported}
	at := 8
	entries := be32(links, 4)
	if entries > AVIF_MAX_ITEMS {return .Unsupported}
	for _ in 0..<entries {
		id := avif_read(links, &at, 2 if version == 0 else 4) or_return
		i := avif_find(items, id)
		if i < 0 || items[i].properties_set {return .Malformed}
		items[i].properties_set = true
		associations := avif_read(links, &at, 1) or_return
		for _ in 0..<associations {
			index := avif_read(links, &at, 1 if flags == 0 else 2) or_return
			index &= 0x7f if flags == 0 else 0x7fff
			if index == 0 {continue}
			if index > u64(count) {return .Malformed}
			prop := properties[index-1]
			switch prop.kind {
			case "ispe":
				if items[i].size != {} || len(prop.data) != 12 || be32(prop.data, 0) != 0 {
					return .Malformed
				}
				size := [2]u32{be32(prop.data, 4), be32(prop.data, 8)}
				if size.x == 0 || size.y == 0 {return .Malformed}
				items[i].size = size
			case "clap":
				if items[i].aperture != {} || len(prop.data) != 32 {return .Malformed}
				w, h := be32(prop.data, 0), be32(prop.data, 8)
				if w == 0 || h == 0 || be32(prop.data, 4) != 1 || be32(prop.data, 12) != 1 ||
				   be32(prop.data, 20) == 0 || be32(prop.data, 28) == 0 {
					return .Unsupported
				}
				items[i].aperture = {w, h}
			}
		}
	}
	return .None if at == len(links) else .Malformed
}

@(private)
avif_references :: proc "contextless" (b: []u8, items: []AVIF_Item) -> Error {
	if b == nil {return .None}
	if len(b) < 4 {return .Malformed}
	if b[0] > 1 {return .Unsupported}
	id_bytes := 2 if b[0] == 0 else 4
	for at := 4; at < len(b); {
		box := avif_box(b, &at, .Malformed) or_return
		if box.kind != "dimg" {continue}
		pos := 0
		from := avif_read(box.data, &pos, id_bytes) or_return
		count := avif_read(box.data, &pos, 2) or_return
		i := avif_find(items, from)
		if i < 0 || count == 0 || count > AVIF_MAX_ITEMS || items[i].grid_targets != nil ||
		   len(box.data)-pos != int(count)*id_bytes {
			return .Malformed
		}
		items[i].grid_targets = box.data[pos:]
		items[i].grid_id_bytes = id_bytes
	}
	return .None
}

@(private)
avif_grid :: proc "contextless" (grid: AVIF_Item, items: []AVIF_Item) -> Error {
	b := grid.first
	if len(b) < 4 || b[0] != 0 || b[1] > 1 || grid.grid_id_bytes == 0 {
		return .Malformed
	}
	count := (int(b[2])+1) * (int(b[3])+1)
	width_bytes := 2 if b[1] == 0 else 4
	at := 4
	w := avif_read(b, &at, width_bytes) or_return
	h := avif_read(b, &at, width_bytes) or_return
	if w != u64(grid.size.x) || h != u64(grid.size.y) || count * grid.grid_id_bytes != len(grid.grid_targets) {
		return .Malformed
	}
	for pos := 0; pos < len(grid.grid_targets); {
		id := avif_read(grid.grid_targets, &pos, grid.grid_id_bytes) or_return
		target := avif_find(items, id)
		if target < 0 || items[target].kind != "av01" {return .Malformed}
	}
	return .None
}

@(private)
avif_bits :: proc "contextless" (b: []u8, pos: ^int, count: int) -> (u32, Error) {
	if !have(b, pos^/8, (pos^%8+count+7)/8) {return 0, .Malformed}
	value: u32
	for _ in 0..<count {
		value = value << 1 | u32((b[pos^/8] >> u32(7-pos^%8)) & 1)
		pos^ += 1
	}
	return value, .None
}

@(private)
avif_sequence_size :: proc "contextless" (b: []u8) -> (out: [2]u32, err: Error) {
	pos := 0
	_ = avif_bits(b, &pos, 4) or_return
	reduced := avif_bits(b, &pos, 1) or_return
	if reduced != 0 {
		_ = avif_bits(b, &pos, 5) or_return
	} else {
		timing := avif_bits(b, &pos, 1) or_return
		if timing != 0 {return {}, .Unsupported}
		delay := avif_bits(b, &pos, 1) or_return
		last := avif_bits(b, &pos, 5) or_return
		for _ in 0..=last {
			_ = avif_bits(b, &pos, 12) or_return
			level := avif_bits(b, &pos, 5) or_return
			if level > 7 { _ = avif_bits(b, &pos, 1) or_return }
			if delay != 0 {
				present := avif_bits(b, &pos, 1) or_return
				if present != 0 { _ = avif_bits(b, &pos, 4) or_return }
			}
		}
	}
	wbits := avif_bits(b, &pos, 4) or_return
	hbits := avif_bits(b, &pos, 4) or_return
	w := avif_bits(b, &pos, int(wbits)+1) or_return
	h := avif_bits(b, &pos, int(hbits)+1) or_return
	return {w+1, h+1}, .None
}

@(private)
avif_coded_size :: proc "contextless" (b: []u8) -> (out: [2]u32, err: Error) {
	for at := 0; at < len(b); {
		header := b[at]
		at += 1
		if header & 0x83 != 2 {return {}, .Malformed}
		if header & 4 != 0 {
			if !have(b, at, 1) {return {}, .Malformed}
			at += 1
		}
		size: u64
		terminated := false
		for i in 0..<8 {
			if !have(b, at, 1) {return {}, .Malformed}
			byte := b[at]
			at += 1
			size |= u64(byte & 127) << u32(7*i)
			if byte & 128 == 0 {
				terminated = true
				break
			}
		}
		if !terminated || !range_ok(u64(len(b)), u64(at), size) {return {}, .Malformed}
		switch (header >> 3) & 15 {
		case 1: return avif_sequence_size(b[at:at+int(size)])
		case 2:
			if size != 0 {return {}, .Malformed}
		case: return {}, .Malformed
		}
		at += int(size)
	}
	return {}, .Malformed
}

@(private)
scan_avif :: proc "contextless" (b: []u8) -> (out: Scan, err: Error) {
	at := 0
	ftyp := avif_box(b, &at, .Truncated) or_return
	if len(ftyp.data) < 8 || len(ftyp.data) % 4 != 0 {return {}, .Malformed}
	if string(ftyp.data[:4]) != "avif" {return {}, .Unsupported}
	meta: []u8 // lifetime: borrows the meta payload of b for this scan.
	for at < len(b) {
		box := avif_box(b, &at, .Truncated) or_return
		switch box.kind {
		case "moov": return {}, .Unsupported
		case "meta":
			if meta != nil || len(box.data) == 0 {return {}, .Malformed}
			meta = box.data
		}
	}
	if meta == nil {return {}, .Truncated}
	m := avif_meta(meta) or_return
	if m.pitm[0] > 1 {return {}, .Unsupported}
	at = 4
	primary := avif_read(m.pitm, &at, 2 if m.pitm[0] == 0 else 4) or_return
	storage: [AVIF_MAX_ITEMS]AVIF_Item
	count := avif_items(m.iinf, storage[:]) or_return
	items := storage[:count]
	index := avif_find(items, primary)
	if index < 0 {return {}, .Malformed}
	picture := items[index].kind
	if picture != "av01" && picture != "grid" {return {}, .Unsupported}
	avif_locations(m.iloc, b, m.idat, items) or_return
	avif_properties(m.iprp, items) or_return
	avif_references(m.iref, items) or_return

	coded: u64
	for item in items {
		switch item.kind {
		case "av01":
			size := avif_coded_size(item.first) or_return
			if size != item.size {return {}, .Malformed}
			pixels := u64(size.x) * u64(size.y)
			if pixels > max(u64)-coded {return {}, .Too_Large}
			coded += pixels
		case "grid":
			avif_grid(item, items) or_return
		}
	}
	size := items[index].size
	if size.x == 0 || size.y == 0 {return {}, .Malformed}
	aperture := items[index].aperture
	if aperture != {} {
		if aperture.x > size.x || aperture.y > size.y {return {}, .Unsupported}
		size = aperture
	}
	return Scan{format = .AVIF, width = size.x, height = size.y, end = len(b), coded = coded}, .None
}
