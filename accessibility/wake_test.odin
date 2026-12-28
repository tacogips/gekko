#+test
#+build darwin
package accessibility

import "base:intrinsics"
import "core:testing"
import NS "core:sys/darwin/Foundation"

@(private)
Wake_Probe :: struct {
	// lifetime: the test fixture owns the bridge and canvas until the wake is cleared.
	bridge: ^Bridge,
	canvas: ^Canvas,
	calls, last_count: int,
	reentered: bool,
}

@(private)
observe_wake :: proc(user: rawptr) {
	probe := cast(^Wake_Probe)user // lifetime: the test keeps the probe alive through each press.
	probe.calls += 1
	probe.last_count = bridge_state(probe.bridge).queue.count
	_, read := next_press(probe.bridge)
	_, read_canvas := canvas_next_action(probe.canvas)
	published := publish(probe.bridge, 2, nil)
	detached := detach(probe.bridge)
	detached_canvas := canvas_detach(probe.canvas)
	probe.reentered |= read || read_canvas || published || detached || detached_canvas
}

@(test)
press_queues_before_waking :: proc(t: ^testing.T) {
	pool := intrinsics.objc_send(^NS.Object, cast(^NS.Object)(intrinsics.objc_find_class("NSAutoreleasePool")), "new")
	defer intrinsics.objc_send(nil, pool, "drain")
	fixture: Canvas_Test_Window
	if !canvas_test_open(t, &fixture) {return}
	c: Canvas
	probe := Wake_Probe{bridge = &fixture.bridge, canvas = &c}
	defer canvas_test_close(&fixture)
	if !testing.expect_value(t, canvas_attach(&c, &fixture.bridge, "Canvas", CANVAS_TEST_VIEW, 1), Canvas_Error.None) {return}
	testing.expect(t, wake_on_press(&fixture.bridge, observe_wake, &probe))
	boxes := [2]Element{
		{id = 11, name = "Enabled", width = 15, height = 20, enabled = true, role = .Button},
		{id = 12, name = "Disabled", x = 20, width = 15, height = 20, role = .Button},
	}
	testing.expect(t, publish(&fixture.bridge, 1, boxes[:]))
	enabled := canvas_test_child(fixture.view, 0)
	disabled := canvas_test_child(fixture.view, 1)
	testing.expect(t, !intrinsics.objc_send(bool, disabled, "accessibilityPerformPress"))
	testing.expect_value(t, probe.calls, 0)
	testing.expect(t, intrinsics.objc_send(bool, enabled, "accessibilityPerformPress"))
	testing.expect(t, probe.calls == 1 && probe.last_count == 1, "wake must observe the queued press")
	testing.expect(t, !probe.reentered)
	press, queued := next_press(&fixture.bridge)
	testing.expect(t, queued && press == (Press{11, 1}))
	probe.calls = 0
	for _ in 0..<16 {testing.expect(t, intrinsics.objc_send(bool, enabled, "accessibilityPerformPress"))}
	testing.expect(t, !intrinsics.objc_send(bool, enabled, "accessibilityPerformPress"))
	testing.expect_value(t, probe.calls, 16)
	for _ in 0..<16 {
		press, queued = next_press(&fixture.bridge)
		testing.expect(t, queued && press.id == 11)
	}
	_, queued = next_press(&fixture.bridge)
	testing.expect(t, !queued && !probe.reentered)

	node := Canvas_Node{id = 1, name = "Card", role = .Link, frame = {1, 1, 4, 4}, actions = {.Press}}
	testing.expect_value(t, canvas_put(&c, node), Canvas_Error.None)
	card := canvas_test_child(canvas_test_child(fixture.view, 2), 0)
	testing.expect(t, intrinsics.objc_send(bool, card, "accessibilityPerformPress"))
	testing.expect_value(t, probe.calls, 17)
	event, ok := canvas_next_action(&c)
	testing.expect(t, ok && event == (Canvas_Event{1, .Press}) && !probe.reentered)

	testing.expect(t, wake_on_press(&fixture.bridge, nil, nil))
	testing.expect(t, intrinsics.objc_send(bool, enabled, "accessibilityPerformPress"))
	testing.expect_value(t, probe.calls, 17)
	_, queued = next_press(&fixture.bridge)
	testing.expect(t, queued)
}
