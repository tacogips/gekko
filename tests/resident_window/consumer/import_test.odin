#+build darwin
#+test
package main

import "core:testing"

// The consumer's checks that need no native session: scenario names and expectations stay
// consistent. The native scenarios run as separate processes under check.py.
@(test)
scenario_names_and_expectations :: proc(t: ^testing.T) {
	for name in ([]string{"reopen", "menu_close", "idle_quit", "rejected", "cycles", "ordinary"}) {
		s, ok := parse_scenario(name)
		testing.expectf(t, ok, "scenario %s parses", name)
		testing.expectf(t, expected_milestones(s) >= 1, "scenario %s expects milestones", name)
		testing.expectf(t, expected_ended(s) >= 0, "scenario %s expects a count", name)
	}
	_, ok := parse_scenario("nope")
	testing.expect(t, !ok)
}
