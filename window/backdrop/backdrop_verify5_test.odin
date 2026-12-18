#+test
package backdrop

// Fifth-round independent tests from the test step.
//
// - `verify5_blend_bounded_return_order_regression`: direct regression
//   for the last verify failure, where `verify4_...` bound
//   `blend_bounded`'s first return (alpha numerator) to `chan_n` and
//   compared it against the channel oracle. The production signature
//   is `(alpha_num, channel_num, ok)`; the exhaustive check below
//   binds both returns by name and checks each against its own u128
//   oracle, plus explicit tuples where alpha != channel so a swapped
//   binding cannot pass.
// - `verify5_alpha_channel_affine_steps`: exact finite-difference
//   steps of the alpha/channel numerators (affine in each input),
//   derived from the rearranged fraction forms, exhaustive for
//   d <= 20. Earlier suites cover monotonicity of these outputs and
//   the premul step, not the channel/alpha step sizes.
// - `verify5_plan_nesting_and_token_inverse`: setup/release inverse
//   agreement over out-of-range indices and exact plan nesting
//   (opaque {{1,2,7}} subset of transparent subset of blurred, with
//   the two-token growths {3,6} and {4,5}).
// - `verify5_open_bijection_and_interleaved_drains`: the Quint open
//   argument encoding is a bijection onto (r, red, cap, title), and
//   interleaved full/partial opens on two carried candidates drain
//   independently without disturbing publication of the other.

import "core:testing"

@(test)
verify5_blend_bounded_return_order_regression :: proc(t: ^testing.T) {
	for di in 1 ..= 16 {
		d := u64(di)
		for ci in 0 ..= di {
			c := u64(ci)
			for ai in 0 ..= di {
				a := u64(ai)
				for ki in 0 ..= di {
					k := u64(ki)
					for bi in 0 ..= di {
						b := u64(bi)
						alpha_num, channel_num, ok := blend_bounded(d, c, a, k, b)
						testing.expect(t, ok, "bounded blend accepted")
						testing.expect(t, u128(alpha_num) == ind_oracle_alpha(d, a, b), "first return is the alpha numerator")
						testing.expect(t, u128(channel_num) == ind_oracle_channel(d, c, a, k, b), "second return is the channel numerator")
						testing.expect(t, u128(over_alpha_byte(d, a, b)) == ind_oracle_byte(alpha_num, d * d), "alpha byte from first return")
						testing.expect(t, u128(over_channel_byte(d, c, a, k, b)) == ind_oracle_byte(channel_num, d * d * d), "channel byte from second return")
					}
				}
			}
		}
	}
	// Distinguishing tuples (alpha != channel): a swapped binding
	// fails these exact values.
	{
		alpha_num, channel_num, ok := blend_bounded(4, 4, 1, 0, 2)
		testing.expect(t, ok)
		testing.expect_value(t, alpha_num, u64(10)) // 1*4 + 3*2
		testing.expect_value(t, channel_num, u64(16)) // 4*1*4 + 3*0*2
	}
	{
		alpha_num, channel_num, ok := blend_bounded(256, 255, 128, 64, 32)
		testing.expect(t, ok)
		testing.expect_value(t, alpha_num, u64(36864)) // 128*256 + 128*32
		testing.expect_value(t, channel_num, u64(8617984)) // 255*128*256 + 128*64*32
	}
	{
		// Rejection zeroes both returns, in both positions.
		alpha_num, channel_num, ok := blend_bounded(16, 0, 17, 0, 0)
		testing.expect(t, !ok && alpha_num == 0 && channel_num == 0, "rejected blend zeroes both returns")
		_, chan2, ok2 := blend_bounded(16, 17, 0, 0, 0)
		testing.expect(t, !ok2 && chan2 == 0, "rejected blend zeroes channel return")
	}
}

@(test)
verify5_alpha_channel_affine_steps :: proc(t: ^testing.T) {
	for di in 1 ..= 20 {
		d := u64(di)
		for ai in 0 ..= di {
			a := u64(ai)
			for bi in 0 ..= di {
				b := u64(bi)
				if a < d {
					testing.expect_value(t, over_alpha(d, a + 1, b) - over_alpha(d, a, b), d - b)
				}
				if b < d {
					testing.expect_value(t, over_alpha(d, a, b + 1) - over_alpha(d, a, b), d - a)
				}
				for ci in 0 ..= di {
					c := u64(ci)
					for ki in 0 ..= di {
						k := u64(ki)
						if c < d {
							testing.expect_value(t, over_channel(d, c + 1, a, k, b) - over_channel(d, c, a, k, b), a * d)
						}
						if k < d {
							testing.expect_value(t, over_channel(d, c, a, k + 1, b) - over_channel(d, c, a, k, b), b * (d - a))
						}
						if b < d {
							testing.expect_value(t, over_channel(d, c, a, k, b + 1) - over_channel(d, c, a, k, b), k * (d - a))
						}
					}
				}
			}
		}
	}
}

@(test)
verify5_plan_nesting_and_token_inverse :: proc(t: ^testing.T) {
	surfs := [3]Surface{.Opaque, .Transparent, .Blurred}
	counts := [3]int{3, 5, 7}
	for si in 0 ..< 3 {
		surf := surfs[si]
		testing.expect_value(t, setup_count(surf), counts[si])
		for i in -2 ..= 9 {
			tok, ok := setup_token(surf, i)
			testing.expect_value(t, ok, 0 <= i && i < counts[si])
			if ok {
				rt, rok := release_token(surf, i + 1)
				testing.expect(t, rok && rt == tok, "release_token inverts setup_token")
			} else {
				_, rok := release_token(surf, i + 1)
				testing.expect(t, !rok, "no release token outside the plan")
			}
		}
	}
	// Nesting: token sets grow by exactly {3,6} then {4,5}.
	contains :: proc(surf: Surface, want: Token) -> bool {
		for i in 0 ..< setup_count(surf) {
			tok, ok := setup_token(surf, i)
			if ok && tok == want {return true}
		}
		return false
	}
	for i in 0 ..< setup_count(.Opaque) {
		tok, _ := setup_token(.Opaque, i)
		testing.expect(t, contains(.Transparent, tok), "opaque plan subset of transparent")
		testing.expect(t, contains(.Blurred, tok), "opaque plan subset of blurred")
	}
	for i in 0 ..< setup_count(.Transparent) {
		tok, _ := setup_token(.Transparent, i)
		testing.expect(t, contains(.Blurred, tok), "transparent plan subset of blurred")
	}
	testing.expect(t, contains(.Transparent, .Root) && !contains(.Opaque, .Root), "transparent growth token 3")
	testing.expect(t, contains(.Transparent, .Metal_Parent) && !contains(.Opaque, .Metal_Parent), "transparent growth token 6")
	testing.expect(t, contains(.Blurred, .Effect) && !contains(.Transparent, .Effect), "blurred growth token 4")
	testing.expect(t, contains(.Blurred, .Effect_Parent) && !contains(.Transparent, .Effect_Parent), "blurred growth token 5")
	testing.expect_value(t, setup_count(.Transparent) - setup_count(.Opaque), 2)
	testing.expect_value(t, setup_count(.Blurred) - setup_count(.Transparent), 2)
}

@(test)
verify5_open_bijection_and_interleaved_drains :: proc(t: ^testing.T) {
	// The Quint open encoding r + 3*red + 6*cap + 12*title hits every
	// (r, red, cap, title) tuple exactly once over k in 0..23.
	seen: [24]bool
	for k in 0 ..= 23 {
		r := k % 3
		red := (k / 3) % 2
		cap := (k / 6) % 2
		title := k / 12
		key := r + 3 * red + 6 * cap + 12 * title
		testing.expect_value(t, key, k)
		testing.expect(t, !seen[key], "open encoding is injective")
		seen[key] = true
	}
	for s in seen {
		testing.expect(t, s, "open encoding is surjective")
	}
	// Interleaved opens: A fully taken, B taken to one short of full.
	// Publishing/draining B must not disturb A's publication gate.
	for k in 0 ..= 23 {
		ka := k
		kb := 23 - k
		cand_a := resolve({Surface(ka % 3), ka / 12 == 1}, (ka / 3) % 2 == 1, (ka / 6) % 2 == 1)
		cand_b := resolve({Surface(kb % 3), kb / 12 == 1}, (kb / 3) % 2 == 1, (kb / 6) % 2 == 1)
		na := setup_count(cand_a.surface)
		nb := setup_count(cand_b.surface)
		// B partial (one short) never publishes; A full publishes.
		_, pub_b := snapshot(cand_b, nb - 1, true)
		testing.expect(t, !pub_b, "partial B does not publish")
		got_a, pub_a := snapshot(cand_a, na, true)
		testing.expect(t, pub_a && got_a == cand_a, "full A publishes")
		// Drain B deep-first: exactly its held prefix, each token once.
		for depth := nb - 1; depth >= 1; depth -= 1 {
			rt, rok := release_token(cand_b.surface, depth)
			tok, tok_ok := setup_token(cand_b.surface, depth - 1)
			testing.expect(t, rok && tok_ok && rt == tok, "B drains deep-first")
		}
		_, rok0 := release_token(cand_b.surface, 0)
		testing.expect(t, !rok0, "drained B emits nothing further")
		// A is untouched by B's drain and still publishes.
		testing.expect_value(t, published(cand_a, na, true), true)
		testing.expect_value(t, published(cand_a, na, false), false)
		// Drain A deep-first as well; afterwards neither publishes.
		for depth := na; depth >= 1; depth -= 1 {
			rt, rok := release_token(cand_a.surface, depth)
			tok, tok_ok := setup_token(cand_a.surface, depth - 1)
			testing.expect(t, rok && tok_ok && rt == tok, "A drains deep-first")
		}
		_, after_a := snapshot(cand_a, 0, true)
		_, after_b := snapshot(cand_b, 0, true)
		testing.expect(t, !after_a && !after_b, "drained candidates do not publish")
	}
}
