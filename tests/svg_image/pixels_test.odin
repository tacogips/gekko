#+test
package svg_image_tests

import "../../image_codec"
import "../../image_codec/svg"
import "../../image_codec/svg/markup"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:sys/posix"
import "core:testing"

// PNGs of solid test colors and a 16 x 16 red JPEG.
QUADRANTS :: "iVBORw0KGgoAAAANSUhEUgAAACgAAAAUCAYAAAD/Rn+7AAAAMklEQVR4nO3OwQ0AMAwCMfZfOs0QVMrDoPs7k0yzDwcEBAQEPA0s+3apBggICAh4HPgADJUBYpPddagAAAAASUVORK5CYII="
SMALL_QUADRANTS :: "iVBORw0KGgoAAAANSUhEUgAAABQAAAAKCAYAAAC0VX7mAAAAIUlEQVR4nGP4z8DwnxhMAhw1kFIDiTQPCBiIwqMGUm4gAIYpwE7mWO3AAAAAAElFTkSuQmCC"
RED_PNG :: "iVBORw0KGgoAAAANSUhEUgAAACgAAAAUCAYAAAD/Rn+7AAAAL0lEQVR4nO3OMQ0AAAjAsPk3DSrIOHb0LwPzGXagYEE7ULCgHShY0A4ULGgHCl5biXs6G0TdvUkAAAAASUVORK5CYII="
RED_JPEG :: "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQH/2wBDAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQH/wAARCAAQABADAREAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSExBhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/9oADAMBAAIRAxEAPwD8X6/ynP8Av4CgAoAKAP/Z"
JPEG_NO_TABLES :: "/9j/4AAQSkZJRgABAQAAAQABAAD/wAARCAAQABADAREAAhEBAxEB/9oADAMBAAIRAxEAPwD8X6/ynP8Av4CgAoAKAP/Z"
JPEG_ORIENTATION_6 :: "/9j/4QAiRXhpZgAASUkqAAgAAAABABIBAwABAAAABgAAAAAAAAD/4AAQSkZJRgABAQAAAQABAAD/2wBDAAEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQH/2wBDAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQH/wAARCAAQABADAREAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSExBhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/9oADAMBAAIRAxEAPwD8X6/ynP8Av4CgAoAKAP/Z"

ROOT :: `<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="64" height="40">`
CLIP :: `<defs><clipPath id="c"><rect x="4" y="4" width="20" height="12"/></clipPath></defs>`

image_tag :: proc(attrs: string, data := QUADRANTS, kind := "png") -> string {
	return fmt.tprintf(`<image %s href="data:image/%s;base64,%s"/>`, attrs, kind, data)
}

rect :: proc(x,y,w,h: int, fill: string) -> string {
	return fmt.tprintf(`<rect x="%d" y="%d" width="%d" height="%d" fill="%s"/>`, x,y,w,h,fill)
}

combine :: proc(parts: ..string) -> string {
	text, err := strings.concatenate(parts, context.temp_allocator)
	assert(err == nil)
	return text
}

quad :: proc(x,y,w,h: int) -> string {
	return combine(rect(x,y,w/2,h/2,"#f00"), rect(x+w/2,y,w/2,h/2,"#0f0"),
	               rect(x,y+h/2,w/2,h/2,"#00f"), rect(x+w/2,y+h/2,w/2,h/2,"#ff0"))
}

group :: proc(attributes, body: string) -> string {
	return fmt.tprintf("<g %s>%s</g>", attributes, body)
}

same_pixels :: proc(t: ^testing.T, name, actual, expected, message: string, tolerance := 1) {
	got, err := svg.decode(transmute([]u8)(combine(ROOT,actual,"</svg>")), {box = {64,40}})
	if !testing.expectf(t, err == .None, "%s: %s actual failed: %v", message, name, err) {return}
	defer image_codec.destroy(&got)
	want, want_err := svg.decode(transmute([]u8)(combine(ROOT,expected,"</svg>")), {box = {64,40}})
	if !testing.expectf(t, want_err == .None, "%s: %s expected failed: %v", message, name, want_err) {return}
	defer image_codec.destroy(&want)
	if !testing.expectf(t, got.width == 64 && got.height == 40 && len(got.data) == len(want.data), "%s: %s size", message, name) {return}
	worst, at: int
	opaque := false
	for v, i in want.data {
		if i%4 == 3 && v == 255 {opaque = true}
		difference := abs(int(got.data[i])-int(v))
		if difference > worst {worst, at = difference, i}
	}
	testing.expectf(t, opaque && worst <= tolerance, "%s: %s maximum %d at (%d,%d) channel %d",
	                message, name, worst, at/4%64, at/4/64, at%4)
}

@(test)
picture_pixels :: proc(t: ^testing.T) {
	for row in ([?]struct{name, actual, expected: string}{
		{"plain", image_tag(`x="4" y="4" width="40" height="20"`), quad(4,4,40,20)},
		{"xlink", `<image xlink:href="data:image/png;base64,`+"\n"+QUADRANTS+`" x="4" y="4"/>`, quad(4,4,40,20)},
		{"wide meet", image_tag(`width="60" height="20"`), quad(10,0,40,20)},
		{"tall meet", image_tag(`width="40" height="40"`), quad(0,10,40,20)},
		{"natural size", image_tag(`x="4" y="4"`), quad(4,4,40,20)},
		{"width only", image_tag(`width="20"`, RED_PNG), rect(0,0,20,10,"red")},
		{"unaligned", image_tag(`width="60" height="40" preserveAspectRatio="none"`, RED_PNG), rect(0,0,60,40,"red")},
		{"min meet", image_tag(`width="60" height="20" preserveAspectRatio="xMinYMin"`), quad(0,0,40,20)},
		{"max meet", image_tag(`width="40" height="40" preserveAspectRatio="xMaxYMax meet"`), quad(0,20,40,20)},
		{"min slice", image_tag(`width="20" height="20" preserveAspectRatio="xMinYMin slice"`), combine(rect(0,0,20,10,"#f00"),rect(0,10,20,10,"#00f"))},
		{"mid slice", image_tag(`x="10" width="20" height="20" preserveAspectRatio="xMidYMid slice"`), quad(10,0,20,20)},
		{"flip", image_tag(`transform="scale(1 -1) translate(0 -20)" x="4" y="-4" width="40" height="20"`),
		 group(`transform="scale(1 -1) translate(0 -20)"`, quad(4,-4,40,20))},
		{"translate scale", image_tag(`width="40" height="20" transform="translate(4 4) scale(0.5)"`, RED_PNG), rect(4,4,20,10,"red")},
		{"own clip and transform", combine(CLIP,image_tag(`width="40" height="20" clip-path="url(#c)" transform="translate(10 10)"`)),
		 combine(CLIP,group(`transform="translate(10 10)"`, group(`clip-path="url(#c)"`, quad(0,0,40,20))))},
		{"own clip", combine(CLIP,image_tag(`width="40" height="20" clip-path="url(#c)"`)),
		 combine(CLIP,group(`clip-path="url(#c)"`, quad(0,0,40,20)))},
		{"parent clip", combine(CLIP,group(`clip-path="url(#c)"`, image_tag(`width="40" height="20"`))),
		 combine(CLIP,group(`clip-path="url(#c)"`, quad(0,0,40,20)))},
		{"zero", combine(image_tag(`width="0" height="20"`),rect(50,0,5,5,"black")), rect(50,0,5,5,"black")},
		{"opacity", combine(rect(0,0,64,40,"white"),image_tag(`width="40" height="20" opacity="0.5"`)),
		 combine(rect(0,0,64,40,"white"),group(`opacity="0.5"`, quad(0,0,40,20)))},
		{"use", combine("<defs>",image_tag(`id="r" width="40" height="20"`),`</defs><use href="#r" x="4" y="4"/>`), quad(4,4,40,20)},
		{"nested svg", combine(`<svg x="0" y="0" width="60" height="40" viewBox="0 0 30 20">`,
		 image_tag(`width="20" height="10"`),"</svg>"), quad(0,0,40,20)},
		{"in a pattern", pattern(USER+` width="20" height="10"`, image_tag(`width="20" height="10"`, SMALL_QUADRANTS), SHAPE_FILL),
		 flat_clip(SHAPE, tiles(0,0,20,10,64,40,quad(0,0,20,10)))},
	}) {same_pixels(t, row.name, row.actual, row.expected, "picture and flat drawing differ")}
	for horizontal, x in ([3]string{"Min", "Mid", "Max"}) {
		for vertical, y in ([3]string{"Min", "Mid", "Max"}) {
			align := fmt.tprintf("x%sY%s meet", horizontal, vertical)
			same_pixels(t, align,
			            image_tag(fmt.tprintf(`width="64" height="20" preserveAspectRatio="%s"`, align)),
			            quad(x*12,0,40,20), "picture and flat drawing differ")
			same_pixels(t, align,
			            image_tag(fmt.tprintf(`width="40" height="40" preserveAspectRatio="%s"`, align)),
			            quad(0,y*10,40,20), "picture and flat drawing differ")
		}
	}
	same_pixels(t, "JPEG", image_tag(`width="16" height="16"`, RED_JPEG, "jpeg"),
	            rect(0,0,16,16,"red"), "picture and flat drawing differ", 4)
}

USER :: `patternUnits="userSpaceOnUse"`
SHAPE :: `<rect x="5" y="5" width="50" height="30"/>`
SHAPE_FILL :: `<rect x="5" y="5" width="50" height="30" fill="url(#p)"/>`
CELL :: `<rect width="5" height="5" fill="#f00"/><rect x="5" y="5" width="5" height="5" fill="#00f"/>`
// Keep the ellipse's color blocks off tile seams to compare geometry independently of seam rounding.
INSET_CELL :: `<rect x="1" y="1" width="3" height="3" fill="#f00"/><rect x="7" y="5" width="4" height="4" fill="#00f"/>`

pattern :: proc(attrs, content, shape: string) -> string {
	return fmt.tprintf(`<defs><pattern id="p" %s>%s</pattern></defs>%s`, attrs, content, shape)
}

flat_clip :: proc(shape, drawing: string) -> string {
	return fmt.tprintf(`<defs><clipPath id="k">%s</clipPath></defs><g clip-path="url(#k)">%s</g>`, shape, drawing)
}

tiles :: proc(x0,y0,w,h,right,bottom: int, body: string) -> string {
	text := ""
	for y := y0-h if y0 > 0 else y0; y < bottom; y += h {
		for x := x0-w if x0 > 0 else x0; x < right; x += w {
			text = combine(text, group(fmt.tprintf(`transform="translate(%d %d)"`, x, y), body))
		}
	}
	return text
}

@(test)
pattern_pixels :: proc(t: ^testing.T) {
	standard :: USER+` width="10" height="10"`
	for row in ([?]struct{name, actual, expected: string}{
		{"user-space", pattern(standard,CELL,SHAPE_FILL), flat_clip(SHAPE,tiles(0,0,10,10,64,40,CELL))},
		{"origin", pattern(standard+` x="3" y="4"`, CELL, SHAPE_FILL),
		 flat_clip(SHAPE,tiles(3,4,10,10,64,40,CELL))},
		{"scale", pattern(standard+` patternTransform="translate(2 3) scale(0.8)"`,CELL,SHAPE_FILL),
		 flat_clip(SHAPE,tiles(2,3,8,8,64,40,group(`transform="scale(0.8)"`,CELL)))},
		{"quarter turn", pattern(standard+` patternTransform="rotate(90)"`,CELL,SHAPE_FILL),
		 flat_clip(SHAPE,tiles(0,0,10,10,64,40,combine(rect(5,0,5,5,"#f00"),rect(0,5,5,5,"#00f"))))},
		{"viewBox", pattern(USER+` width="20" height="20" viewBox="0 0 10 10"`,CELL,SHAPE_FILL),
		 flat_clip(SHAPE,tiles(0,0,20,20,64,40,group(`transform="scale(2)"`,CELL)))},
		{"href", combine(`<defs><pattern id="q" `+standard+">"+CELL+"</pattern></defs>",
		 pattern(`xlink:href="#q"`,"",SHAPE_FILL)), flat_clip(SHAPE,tiles(0,0,10,10,64,40,CELL))},
		{"stroke", pattern(standard,CELL,`<path d="M5 20H55" stroke="url(#p)" stroke-width="20"/>`),
		 flat_clip(`<rect x="5" y="10" width="50" height="20"/>`,tiles(0,0,10,10,64,40,CELL))},
		{"inherited", pattern(standard,CELL,group(`fill="url(#p)"`,SHAPE)), flat_clip(SHAPE,tiles(0,0,10,10,64,40,CELL))},
		{"nested", combine(`<defs><pattern id="i" `+USER+` width="2" height="2"><rect width="1" height="2" fill="#f00"/></pattern></defs>`,
		 pattern(standard,`<rect width="6" height="6" fill="url(#i)"/>`,SHAPE_FILL)),
		 flat_clip(SHAPE,tiles(0,0,10,10,64,40,tiles(0,0,2,2,6,6,rect(0,0,1,2,"#f00"))))},
		{"use in content", combine(`<defs><rect id="r" width="5" height="5"/></defs>`,
		 pattern(standard,`<use href="#r" fill="#f00"/><use href="#r" x="5" y="5" fill="#00f"/>`,SHAPE_FILL)),
		 flat_clip(SHAPE,tiles(0,0,10,10,64,40,CELL))},
		{"larger content", pattern(standard,combine(rect(0,0,11,11,"#0a0"),rect(0,0,5,5,"#f00")),SHAPE_FILL),
		 flat_clip(SHAPE,tiles(0,0,10,10,64,40,combine(rect(0,0,10,10,"#0a0"),rect(0,0,5,5,"#f00"))))},
		{"box rect", pattern(`width="20%" height="50%"`,CELL,`<rect x="5" y="5" width="50" height="30" stroke="#0a0" stroke-width="2" fill="url(#p)"/>`),
		 combine(flat_clip(SHAPE,tiles(5,5,10,15,64,40,CELL)),`<rect x="5" y="5" width="50" height="30" stroke="#0a0" stroke-width="2" fill="none"/>`)},
		{"box circle", pattern(`width="0.5" height="0.5"`,CELL,`<circle cx="20" cy="20" r="10" transform="translate(2 3)" fill="url(#p)"/>`),
		 flat_clip(`<circle cx="22" cy="23" r="10"/>`,tiles(12,13,10,10,64,40,CELL))},
		{"box ellipse", pattern(`width="0.5" height="0.5"`,INSET_CELL,`<ellipse cx="30" cy="20" rx="20" ry="10" transform="translate(2 3)" fill="url(#p)"/>`),
		 flat_clip(`<ellipse cx="32" cy="23" rx="20" ry="10"/>`,tiles(12,13,20,10,64,40,INSET_CELL))},
	}) {same_pixels(t, row.name, row.actual, row.expected, "pattern and flat drawing differ")}
}

@(test)
picture_refusals :: proc(t: ^testing.T) {
	for row in ([?]struct{name, body: string, inspect_ok: bool}{
		{"missing JPEG tables", image_tag("",JPEG_NO_TABLES,"jpeg"), true},
		{"JPEG orientation 6", image_tag("",JPEG_ORIENTATION_6,"jpeg"), true},
		{"SVG disguised as PNG", image_tag("","PHN2ZyB4bWxucz0iaHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmciLz4="), false},
	}) {
		source := transmute([]u8)(combine(ROOT,row.body,"</svg>"))
		_, probe_err := markup.inspect(source)
		testing.expectf(t, (probe_err == .None) == row.inspect_ok, "portable probe %s: %v", row.name, probe_err)
		image, err := svg.decode(source, {box = {64,40}})
		defer image_codec.destroy(&image)
		testing.expectf(t, err != .None, "an undecodable picture must be refused: %s", row.name)
	}

	listener, listen_err := net.listen_tcp({address = net.IP4_Address{127,0,0,1}})
	if !testing.expect_value(t, listen_err, net.Network_Error(nil)) {return}
	defer net.close(listener)
	endpoint, endpoint_err := net.bound_endpoint(listener)
	if !testing.expect_value(t, endpoint_err, net.Socket_Info_Error(nil)) {return}
	body := fmt.tprintf(`<image href="http://127.0.0.1:%d/picture.png"/>`, endpoint.port)
	image, err := svg.decode(transmute([]u8)(combine(ROOT,body,"</svg>")), {box = {64,40}})
	defer image_codec.destroy(&image)
	testing.expect_value(t, err, image_codec.Error.Unsupported)
	query := posix.pollfd{fd = posix.FD(listener), events = {.IN}}
	testing.expect_value(t, posix.poll(&query, 1, 0), 0)
}
