package window

// The values match NSApplicationActivationPolicy.
Policy :: enum u8 {Regular, Accessory, Prohibited}

Activation :: struct {
	asked: bool,
}

@(private)
activation_step :: proc(asked, wanted, running, active: bool) -> (call, next_asked: bool) {
	return !asked && wanted && running && !active, asked || (wanted && running)
}

@(private)
// lifetime: the caller owns the backend and its activation state through the native callbacks.
preflight_policy :: proc(b: ^Backend, nonactivating: bool) -> Failure {
	if b.policy == nil || b.set_policy == nil do return .None
	now := b.policy(b)
	if now == .Regular do return .None
	want := Policy.Accessory if nonactivating else Policy.Regular
	if now == want do return .None
	b.set_policy(b, want)
	return .None if b.policy(b) == want else .Bad_Config
}

@(private)
// lifetime: the backend's owner keeps the activation state alive through the turn.
activation_turn :: proc(b: ^Backend, wanted: bool) {
	if b.activation == nil || b.app_state == nil || b.activate == nil do return
	running, active := b.app_state(b)
	call, asked := activation_step(b.activation.asked, wanted, running, active)
	b.activation.asked = asked
	if call do b.activate(b)
}
