#+build darwin
package main
import "core:testing"

@(test)
witness_attribution :: proc(t: ^testing.T) {
 testing.expect(t, witness_ok(0, 0, 42, false, false, false, false))
 testing.expect(t, !witness_ok(0, 0, 42, true, false, false, false))
 testing.expect(t, !witness_ok(0, 0, 42, false, true, false, false))
 testing.expect(t, !witness_ok(0, 0, 42, false, false, true, false))
 testing.expect(t, !witness_ok(0, 0, 42, false, false, false, true))
 testing.expect(t, !witness_ok(5, 0, 42, false, false, false, false))
 testing.expect(t, witness_ok(5, 5, 42, false, false, false, false))
 testing.expect(t, !witness_ok(6, 5, 42, false, false, false, false))
 testing.expect(t, !witness_ok(0, 5, 42, false, false, false, false))
 testing.expect(t, !witness_ok(42, 42, 42, false, false, false, false))
}
