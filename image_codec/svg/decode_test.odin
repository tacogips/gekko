#+test
#+build darwin
package gekko_image_svg

import "core:fmt"
import "core:mem"
import "core:net"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import codec ".."

@(private)
SVG :: `<svg xmlns="http://www.w3.org/2000/svg" width="40" height="20" viewBox="0 0 40 20"><rect width="40" height="20" fill="#0000ff"/><rect width="20" height="10" fill="#ff0000"/></svg>`

@(private)
HALF_SVG :: `<svg xmlns="http://www.w3.org/2000/svg" width="40" height="20"><rect width="40" height="20" fill="#ff0000" fill-opacity="0.5"/></svg>`

@(private)
svg_pixel :: proc(image: ^codec.Image, x, y: int) -> [4]u8 {
	at := y*image.stride + x*4
	return {image.data[at],image.data[at+1],image.data[at+2],image.data[at+3]}
}

@(private)
svg_worker :: proc(ok: ^bool) {
	image, err := decode(transmute([]u8)string(SVG), {box = {80,80}})
	defer codec.destroy(&image)
	ok^ = err == .None && image.width == 80 && image.height == 40 &&
		svg_pixel(&image, 10, 5) == [4]u8{255,0,0,255} &&
		svg_pixel(&image, 70, 35) == [4]u8{0,0,255,255}
}

@(test)
svg_pixels :: proc(t: ^testing.T) {
	if !testing.expect(t, available(), "AppKit must advertise SVG for this test") {return}
	for box in ([?][2]u32{{40,20},{80,40},{80,80}}) {
		image, err := decode(transmute([]u8)string(SVG), {box = box})
		defer codec.destroy(&image)
		if !testing.expect_value(t, err, codec.Error.None) {continue}
		w, h := int(image.width), int(image.height)
		testing.expect_value(t, [2]u32{image.width,image.height}, [2]u32{box.x,box.x/2})
		for q in ([?][2]int{{1,1},{3,1},{1,3},{3,3}}) {
			want := [4]u8{255,0,0,255} if q == [2]int{1,1} else [4]u8{0,0,255,255}
			testing.expect_value(t, svg_pixel(&image,q.x*w/4,q.y*h/4), want)
		}
	}
	for alpha in ([?]codec.Alpha{.Premultiplied,.Straight}) {
		image, err := decode(transmute([]u8)string(HALF_SVG), {box = {40,20}, layout = {.BGRA,alpha}})
		defer codec.destroy(&image)
		if !testing.expect_value(t, err, codec.Error.None) {continue}
		pixel := svg_pixel(&image,10,5)
		testing.expect_value(t, [2]u8{pixel[0], pixel[1]}, [2]u8{0,0})
		testing.expect(t, abs(int(pixel[3])-128) <= 1, "alpha near 128")
		testing.expect_value(t, pixel[2], u8(255) if alpha == .Straight else pixel[3])
	}

	image, err := decode(transmute([]u8)string(SVG), {box = {80,80}, limits = {output = 4}}, mem.nil_allocator())
	defer codec.destroy(&image)
	testing.expect_value(t, err, codec.Error.Too_Large)
	image, err = decode(transmute([]u8)string(SVG), {box = {codec.MAX_AXIS+1,1}}, mem.nil_allocator())
	testing.expect_value(t, err, codec.Error.Invalid_Argument)

	worker_ok := false
	// lifetime: the test owns worker_ok until thread.destroy joins the worker.
	worker := thread.create_and_start_with_poly_data(&worker_ok, svg_worker) // safety: joined before worker_ok leaves scope.
	if !testing.expect(t, worker != nil) {return}
	thread.destroy(worker)
	testing.expect(t, worker_ok, "worker must render the same pixels")
}

@(test)
svg_fetches_nothing :: proc(t: ^testing.T) {
	listener, listen_err := net.listen_tcp({address = net.IP4_Address{127,0,0,1}})
	if !testing.expect_value(t, listen_err, net.Network_Error(nil)) {return}
	defer net.close(listener)
	endpoint, endpoint_err := net.bound_endpoint(listener)
	if !testing.expect_value(t, endpoint_err, net.Socket_Info_Error(nil)) {return}
	for attribute in ([?]string{"href","xlink:href","x:href"}) {
		doc := fmt.tprintf(`<svg xmlns="http://www.w3.org/2000/svg" xmlns:x="http://www.w3.org/1999/xlink" xmlns:xlink="http://www.w3.org/1999/xlink" width="10" height="10"><use %s="http://127.0.0.1:%d/test"/></svg>`, attribute, endpoint.port)
		image, err := decode(transmute([]u8)doc, {box = {10,10}})
		defer codec.destroy(&image)
		testing.expect_value(t, err, codec.Error.Unsupported)
	}
	file :: `<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"><use href="file:///fixture.svg#r"/></svg>`
	image, err := decode(transmute([]u8)string(file), {box = {10,10}})
	defer codec.destroy(&image)
	testing.expect_value(t, err, codec.Error.Unsupported)
	query := posix.pollfd{fd = posix.FD(listener), events = {.IN}}
	testing.expect_value(t, posix.poll(&query, 1, 0), 0)
}
