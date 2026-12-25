package alpha

import "core:testing"

@(test)
one :: proc(t: ^testing.T) {testing.expect_value(t, sum(1, 0), 1)}

@(test)
two :: proc(t: ^testing.T) {testing.expect_value(t, sum(1, 1), 2)}

@(test)
three :: proc(t: ^testing.T) {testing.expect(t, len(NOTE) > 0)}
