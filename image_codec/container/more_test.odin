#+test
package gekko_image_container

import "core:testing"
import fx "../../tests/image_codec/fixtures"

@(test)
scan_bmp_prefixes :: proc(t: ^testing.T) {
	for header in ([?]int{40, 52, 56, 108, 124}) {
		for depth in ([?]u16{1, 4, 8, 16, 24, 32}) {
			for height in ([?]i32{-2, 2}) {
				data := fx.bmp(depth, height, header, allocator = context.temp_allocator)
				if !testing.expect(t, data != nil) {return}
				want := Scan{format = .BMP, width = 2, height = 2, end = len(data)}
				s, err := scan(data)
				testing.expectf(t, s == want && err == .None, "BMP header %d depth %d: %v %v", header, depth, s, err)
				for n in 0..<len(data) {
					_, e := scan(data[:n])
					if !testing.expect(t, e == .Truncated, "BMP pixel or header prefix must be truncated") {break}
				}
			}
		}
	}
}

@(test)
scan_bmp_rules :: proc(t: ^testing.T) {
	for c in ([?]struct{at: int, v: u32, n: int, want: Error}{
		{14,12,4,.Unsupported}, {18,0,4,.Malformed}, {18,0xffffffff,4,.Malformed},
		{22,0,4,.Malformed}, {22,0x80000000,4,.Malformed}, {26,2,2,.Malformed},
		{28,2,2,.Malformed}, {30,1,4,.Unsupported}, {30,2,4,.Unsupported},
		{30,3,4,.Malformed}, {30,4,4,.Unsupported}, {30,5,4,.Unsupported},
		{30,6,4,.Unsupported}, {46,3,4,.Malformed}, {10,54,4,.Malformed},
	}) {
		data := fx.bmp(1, 2, allocator = context.temp_allocator)
		if !testing.expect(t, data != nil) {return}
		fx.put_le(data, c.at, c.v, c.n)
		_, err := scan(data)
		testing.expectf(t, err == c.want, "BMP field at %d set to %d: got %v expected %v", c.at, c.v, err, c.want)
	}
	data := fx.bmp(32, 2, allocator = context.temp_allocator)
	if !testing.expect(t, data != nil) {return}
	fx.put_le(data, 18, u32(max(i32)), 4)
	fx.put_le(data, 22, u32(max(i32)), 4)
	_, err := scan(data)
	testing.expect_value(t, err, Error.Truncated)
	fx.put_le(data, 46, 257, 4)
	_, err = scan(data)
	testing.expect_value(t, err, Error.Malformed)
	for depth in ([?]u16{16,32}) {
		fields := fx.bmp(depth, 2, bitfields = true, allocator = context.temp_allocator)
		if !testing.expect(t, fields != nil) {return}
		_, err = scan(fields)
		testing.expect_value(t, err, Error.None)
		fx.put_le(fields, 10, 54, 4)
		_, err = scan(fields)
		testing.expect_value(t, err, Error.Malformed)
	}
}

@(test)
scan_avif_prefixes :: proc(t: ^testing.T) {
	for file, i in fx.more_files() {
		s, err := scan(file.data)
		if !testing.expectf(t, err == .None, "%s: %v", file.name, err) {continue}
		wants := [?][2]u32{{65,33},{65,33},{3000,2000}}
		testing.expect_value(t, [2]u32{s.width,s.height}, wants[i])
		testing.expect_value(t, s.end, len(file.data))
		if i < 2 {testing.expect_value(t, s.coded, u64(66*34*(i+1)))}
		for n in 0..<len(file.data) {
			_, e := scan(file.data[:n])
			if !testing.expectf(t, e == .Truncated, "%s prefix %d: %v", file.name, n, e) {break}
		}
	}
}

@(test)
scan_avif_mismatch :: proc(t: ^testing.T) {
	src := fx.more_files()[0].data
	data, aerr := make([]u8, len(src), context.temp_allocator)
	if !testing.expect(t, aerr == nil) {return}
	copy(data, src)
	ispe := fx.field_at(data, "ispe")
	if !testing.expect(t, ispe >= 0) {return}
	fx.put_be(data, ispe+8, 4096, 4)
	_, err := scan(data)
	testing.expect(t, err == .Malformed, "AV1 sequence size must agree with ispe")

	copy(data, src)
	mdat := fx.field_at(data, "mdat")
	if !testing.expect(t, mdat >= 0 && mdat+7 < len(data)) {return}
	// Remove the sequence header OBU from the start of the item.
	at := mdat+4
	if data[at] == 0x12 {at += 2}
	data[at] = 0x32
	_, err = scan(data)
	testing.expect_value(t, err, Error.Malformed)
}

@(test)
scan_avif_rules :: proc(t: ^testing.T) {
	small := fx.more_files()[0].data
	grid := fx.more_files()[2].data
	for c in ([?]struct{which: string, offset: int, data: []u8, replacement: string, want: Error}{
		{"ftyp",4,small,"mif1",.Unsupported},
		{"mdat",0,small,"moov",.Unsupported},
		{"iinf",8,small,"\x04\x01",.Unsupported},
		{"iloc",15,small,"\x01",.Unsupported},
		{"iloc",18,small,"\xff",.Truncated},
		{"iloc",22,small,"\x00\x00\x00\x00",.Malformed},
		{"dimg",7,grid,"\x0b",.Malformed},
		{"iloc",15,grid,"\x02",.Unsupported},
		{"iloc",23,grid,"\xff",.Malformed},
	}) {
		data, e := make([]u8, len(c.data), context.temp_allocator)
		if !testing.expect(t, e == nil) {return}
		copy(data, c.data)
		at := fx.field_at(data, c.which)
		if !testing.expect(t, at >= 0) {return}
		copy(data[at+c.offset:], c.replacement)
		_, err := scan(data)
		testing.expectf(t, err == c.want, "patched %s got %v expected %v", c.which, err, c.want)
	}
}
