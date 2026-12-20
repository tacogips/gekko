package picking_test

import "core:testing"
import "base:runtime"
import paths "../../paths"

@(test)
transformed_connector :: proc(t: ^testing.T) {
 zooms := [3]f64{0.25, 1, 4}
 pans := [2]paths.Point{{73, -19}, {-41, 27}}
 for pan in pans {
 for zoom in zooms {
  vertices := [3]paths.Point{{pan.x, pan.y}, {pan.x + 40 * zoom, pan.y}, {pan.x + 40 * zoom, pan.y + 20 * zoom}}
  query := paths.Point{pan.x + 20 * zoom, pan.y + 3}
  result, ok := paths.nearest_on_polyline(vertices[:], query)
  testing.expect(t, ok && result.segment == 0 && result.t == 0.5 && result.distance_sq == 9)
  testing.expect(t, paths.hit_polyline_stroke(vertices[:], query, 3))
  testing.expect(t, !paths.hit_polyline_stroke(vertices[:], query, 2.99))
  testing.expect(t, result.point == (paths.Point{pan.x + 20 * zoom, pan.y}))
  second_query := paths.Point{pan.x + 40 * zoom + 3, pan.y + 10 * zoom}
  second, second_ok := paths.nearest_on_polyline(vertices[:], second_query)
  testing.expect(t, second_ok && second.segment == 1 && second.t == 0.5 && second.distance_sq == 9 && second.point == vertices[1] + (paths.Point{0, 10 * zoom}))
  testing.expect(t, paths.hit_polyline_stroke(vertices[:], second_query, 3))
  testing.expect(t, !paths.hit_polyline_stroke(vertices[:], second_query, 2.99))
  diagonal := paths.Point{pan.x + 20 * zoom, pan.y + 10 * zoom}
  testing.expect(t, !paths.hit_polyline_stroke(vertices[:], diagonal, zoom))
  testing.expect(t, !paths.hit_polyline_stroke(vertices[:], diagonal, 0))
 }
 }
}

@(test)
invalid_and_degenerate :: proc(t: ^testing.T) {
 vertices := [2]paths.Point{{1, 2}, {1, 2}}
 result, ok := paths.nearest_on_polyline(vertices[:], paths.Point{1, 2})
 testing.expect(t, ok && result.segment == 0 && result.t == 0 && result.distance_sq == 0)
 testing.expect(t, !paths.hit_polyline_stroke(vertices[:], paths.Point{1, 2}, -1))
 empty, empty_ok := paths.nearest_on_polyline(nil, paths.Point{1, 2})
 testing.expect(t, !empty_ok && empty == (paths.Polyline_Nearest{}))
 testing.expect(t, !paths.hit_polyline_stroke(nil, paths.Point{1, 2}, 0))
 empty, empty_ok = paths.nearest_on_polyline(vertices[:0], paths.Point{1, 2})
 testing.expect(t, !empty_ok && empty == (paths.Polyline_Nearest{}))
 testing.expect(t, !paths.hit_polyline_stroke(vertices[:0], paths.Point{1, 2}, 0))
}

// A zero-distance early winner must not hide invalid later vertices.
@(test)
late_invalid_and_stable_tie :: proc(t: ^testing.T) {
 vertices := [3]paths.Point{{0, 0}, {2, 0}, {0, 0}}
 result, ok := paths.nearest_on_polyline(vertices[:], paths.Point{1, 0})
 testing.expect(t, ok && result.segment == 0 && result.t == 0.5)
 vertices[2][1] = transmute(f64)u64(0x7ff8000000000000)
 invalid_result, valid := paths.nearest_on_polyline(vertices[:], paths.Point{1, 0})
 testing.expect(t, !valid && invalid_result == (paths.Polyline_Nearest{}))
 testing.expect(t, !paths.hit_polyline_stroke(vertices[:], paths.Point{1, 0}, 0))
}

// Invalid input must never produce a hit, even when an earlier segment hits.
@(test)
nonfinite_inputs_and_tolerances :: proc(t: ^testing.T) {
 vertices := [2]paths.Point{{0, 0}, {2, 0}}
 infinity := transmute(f64)u64(0x7ff0000000000000)
 nan := transmute(f64)u64(0x7ff8000000000000)
 testing.expect(t, !paths.hit_polyline_stroke(vertices[:], paths.Point{1, 0}, infinity))
 testing.expect(t, !paths.hit_polyline_stroke(vertices[:], paths.Point{1, 0}, nan))
 invalid_query, query_ok := paths.nearest_on_polyline(vertices[:], paths.Point{nan, 0})
 testing.expect(t, !query_ok && invalid_query == (paths.Polyline_Nearest{}))
 testing.expect(t, !paths.hit_polyline_stroke(vertices[:], paths.Point{nan, 0}, 0))
 negative_infinity := -infinity
 invalid, invalid_ok := paths.nearest_on_polyline(vertices[:], paths.Point{negative_infinity, 0})
 testing.expect(t, !invalid_ok && invalid == (paths.Polyline_Nearest{}))
 testing.expect(t, !paths.hit_polyline_stroke(vertices[:], paths.Point{negative_infinity, 0}, 0))
 vertices[0][0] = negative_infinity
 invalid, invalid_ok = paths.nearest_on_polyline(vertices[:], paths.Point{1, 0})
 testing.expect(t, !invalid_ok && invalid == (paths.Polyline_Nearest{}))
 testing.expect(t, !paths.hit_polyline_stroke(vertices[:], paths.Point{1, 0}, 0))
 testing.expect(t, !paths.hit_polyline_stroke(vertices[:], paths.Point{1, 0}, negative_infinity))
 vertices[0][0] = infinity
 invalid_vertex, vertex_ok := paths.nearest_on_polyline(vertices[:], paths.Point{1, 0})
 testing.expect(t, !vertex_ok && invalid_vertex == (paths.Polyline_Nearest{}))
 testing.expect(t, !paths.hit_polyline_stroke(vertices[:], paths.Point{1, 0}, 0))
}

// A positive exact distance may round to zero but must not hit at radius zero.
@(test)
subnormal_distance_is_not_zero :: proc(t: ^testing.T) {
 s := transmute(f64)u64(1)
 vertices := [2]paths.Point{{0, 0}, {s, 0}}
 result, ok := paths.nearest_on_polyline(vertices[:], paths.Point{s, s})
 testing.expect(t, ok && result.segment == 0 && result.t == 1 && result.distance_sq == 0 && result.point == (paths.Point{s, 0}))
 testing.expect(t, !paths.hit_polyline_stroke(vertices[:], paths.Point{s, s}, 0))
 testing.expect(t, paths.hit_polyline_stroke(vertices[:], paths.Point{s, s}, s))
}

// An overflowing losing candidate must not prevent a later exact hit.
@(test)
overflowing_loser_and_winner :: proc(t: ^testing.T) {
 maximum := transmute(f64)u64(0x7fefffffffffffff)
 vertices := [3]paths.Point{{-maximum, 0}, {-maximum, 0}, {maximum, 0}}
 result, ok := paths.nearest_on_polyline(vertices[:], paths.Point{maximum, 0})
 testing.expect(t, ok && result.segment == 1 && result.t == 1 && result.distance_sq == 0 && result.point == (paths.Point{maximum, 0}))
 testing.expect(t, paths.hit_polyline_stroke(vertices[:], paths.Point{maximum, 0}, 0))
 failed, invalid := paths.nearest_on_polyline(vertices[:2], paths.Point{maximum, 0})
 testing.expect(t, !invalid && failed == (paths.Polyline_Nearest{}))
 testing.expect(t, !paths.hit_polyline_stroke(vertices[:2], paths.Point{maximum, 0}, maximum))
}

// Endpoints clamp independently, and a single vertex has no open segment.
@(test)
endpoint_clamps_and_singleton :: proc(t: ^testing.T) {
 vertices := [2]paths.Point{{0, 0}, {2, 0}}
 first, first_ok := paths.nearest_on_polyline(vertices[:], paths.Point{-1, 1})
 testing.expect(t, first_ok && first.segment == 0 && first.t == 0 && first.point == vertices[0] && first.distance_sq == 2)
 last, last_ok := paths.nearest_on_polyline(vertices[:], paths.Point{3, 1})
 testing.expect(t, last_ok && last.segment == 0 && last.t == 1 && last.point == vertices[1] && last.distance_sq == 2)
 singleton, singleton_ok := paths.nearest_on_polyline(vertices[:1], paths.Point{0, 0})
 testing.expect(t, !singleton_ok && singleton == (paths.Polyline_Nearest{}))
 testing.expect(t, !paths.hit_polyline_stroke(vertices[:1], paths.Point{0, 0}, 1))
}

// Shared endpoints and repeated vertices retain the earliest segment on ties.
@(test)
shared_endpoint_and_repeated_vertex_ties :: proc(t: ^testing.T) {
 vertices := [4]paths.Point{{0, 0}, {2, 0}, {2, 0}, {2, 2}}
 result, ok := paths.nearest_on_polyline(vertices[:], paths.Point{2, 0})
 testing.expect(t, ok && result.segment == 0 && result.t == 1 && result.distance_sq == 0)
 testing.expect(t, paths.hit_polyline_stroke(vertices[:], paths.Point{2, 0}, 0))
}

// Opposite extreme endpoints have an exact, representable midpoint.
@(test)
extreme_midpoint :: proc(t: ^testing.T) {
 maximum := transmute(f64)u64(0x7fefffffffffffff)
 vertices := [2]paths.Point{{-maximum, 0}, {maximum, 0}}
 result, ok := paths.nearest_on_polyline(vertices[:], paths.Point{0, 1})
 testing.expect(t, ok && result.segment == 0 && result.t == 0.5 && result.point == (paths.Point{0, 0}) && result.distance_sq == 1)
 testing.expect(t, paths.hit_polyline_stroke(vertices[:], paths.Point{0, 1}, 1))
 testing.expect(t, !paths.hit_polyline_stroke(vertices[:], paths.Point{0, 1}, 0))
 testing.expect(t, paths.hit_polyline_stroke(vertices[:], paths.Point{0, 1}, maximum))
 extended := [3]paths.Point{{-maximum, 0}, {maximum, 0}, {maximum, 1}}
 winner, winner_ok := paths.nearest_on_polyline(extended[:], paths.Point{maximum, 1})
 testing.expect(t, winner_ok && winner.segment == 1 && winner.t == 1 && winner.point == (paths.Point{maximum, 1}) && winner.distance_sq == 0)
 testing.expect(t, paths.hit_polyline_stroke(extended[:], paths.Point{maximum, 1}, 0))
}

// Rounded squared distances can tie even when the exact scores differ.
@(test)
rounded_score_tie_selects_exact_winner :: proc(t: ^testing.T) {
 s := transmute(f64)u64(1)
 vertices := [3]paths.Point{{0, s}, {0, s}, {0, 0}}
 result, ok := paths.nearest_on_polyline(vertices[:], paths.Point{0, 0})
 testing.expect(t, ok && result.segment == 1 && result.t == 1 && result.distance_sq == 0)
 testing.expect(t, paths.hit_polyline_stroke(vertices[:], paths.Point{0, 0}, 0))
}

// Independent integer enumeration for horizontal segments on a small grid.
@(test)
horizontal_grid_oracle :: proc(t: ^testing.T) {
 for x in -3..=3 {
  for y in -3..=3 {
   vertices := [2]paths.Point{{-2, 0}, {2, 0}}
   expected_x := max(-2, min(2, x))
   dx := x - expected_x
   expected_score := dx*dx + y*y
   result, ok := paths.nearest_on_polyline(vertices[:], paths.Point{f64(x), f64(y)})
   testing.expect(t, ok && result.point == (paths.Point{f64(expected_x), 0}) && result.distance_sq == f64(expected_score))
   for radius in 0..=3 {
    testing.expect(t, paths.hit_polyline_stroke(vertices[:], paths.Point{f64(x), f64(y)}, f64(radius)) == (expected_score <= radius*radius))
   }
  }
 }
}

@(test)
rounding_and_exact_radius :: proc(t: ^testing.T) {
 s := transmute(f64)u64(1)
 vertices := [2]paths.Point{{0, 0}, {2, 0}}
 result, ok := paths.nearest_on_polyline(vertices[:], paths.Point{s, 0})
 testing.expect(t, ok && result.segment == 0 && result.distance_sq == 0 && result.t == 0 && result.point == (paths.Point{s, 0}))
 testing.expect(t, paths.hit_polyline_stroke(vertices[:], paths.Point{s, 0}, 0))
 vertices = [2]paths.Point{{1, (1.0 / 1073741824.0)}, {1, (1.0 / 1073741824.0)}}
 result, ok = paths.nearest_on_polyline(vertices[:], paths.Point{0, 0})
 testing.expect(t, ok && result.segment == 0 && result.t == 0 && result.point == vertices[0] && result.distance_sq == 1)
 testing.expect(t, !paths.hit_polyline_stroke(vertices[:], paths.Point{0, 0}, 1))
 vertices = [2]paths.Point{{-18014398509481984.0, 0}, {1, 0}}
 result, ok = paths.nearest_on_polyline(vertices[:], paths.Point{0, 0})
 testing.expect(t, ok && result.segment == 0 && result.distance_sq == 0 && result.t == 1 && result.point == (paths.Point{0, 0}))
 testing.expect(t, paths.hit_polyline_stroke(vertices[:], paths.Point{0, 0}, 0))
}

@(test)
input_preserved_on_success_and_failure :: proc(t: ^testing.T) {
 vertices := [3]paths.Point{{-3, 4}, {5, 6}, {8, -2}}
 original := vertices
 _, ok := paths.nearest_on_polyline(vertices[:], paths.Point{0, 1})
 testing.expect(t, ok && vertices == original)
 _ = paths.hit_polyline_stroke(vertices[:], paths.Point{0, 1}, 2)
 testing.expect(t, vertices == original)
 _, ok = paths.nearest_on_polyline(vertices[:1], paths.Point{0, 1})
 testing.expect(t, !ok && vertices == original)
 _ = paths.hit_polyline_stroke(vertices[:], paths.Point{0, 1}, -1)
 testing.expect(t, vertices == original)
}

Attempt_Allocator :: struct { count: int }
count_attempt :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
 counter := (^Attempt_Allocator)(data)
 #partial switch mode {
 case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
  counter.count += 1
 }
 return nil, .Out_Of_Memory
}

@(test)
no_allocator_attempts :: proc(t: ^testing.T) {
 vertices := [3]paths.Point{{-3, 4}, {5, 6}, {8, -2}}
 original := vertices
 saved_allocator, saved_temp := context.allocator, context.temp_allocator
 track, temp_track: Attempt_Allocator
 context.allocator = runtime.Allocator{procedure = count_attempt, data = &track}
 context.temp_allocator = runtime.Allocator{procedure = count_attempt, data = &temp_track}
 for _ in 0..<100 {
  _, _ = paths.nearest_on_polyline(vertices[:], paths.Point{0, 1})
  _ = paths.hit_polyline_stroke(vertices[:], paths.Point{0, 1}, 2)
  _, _ = paths.nearest_on_polyline(vertices[:1], paths.Point{0, 1})
  _ = paths.hit_polyline_stroke(vertices[:], paths.Point{0, 1}, -1)
 }
 context.allocator, context.temp_allocator = saved_allocator, saved_temp
 testing.expect(t, track.count == 0 && temp_track.count == 0 && vertices == original)
}

@(test)
cancellation_and_unequal_denominator_tie :: proc(t: ^testing.T) {
 a := [2]paths.Point{{1, 0}, {36028797018963968.0, 36028797018963968.0}}
 q := paths.Point{18014398509481984.0, 18014398509481984.0}
 r, ok := paths.nearest_on_polyline(a[:], q)
 testing.expect(t, ok && r.segment == 0 && r.t == 0.5 && r.point == q && r.distance_sq == 0.125 && !paths.hit_polyline_stroke(a[:], q, 0) && paths.hit_polyline_stroke(a[:], q, 0.5))
 b := [2]paths.Point{{0, 0}, {134217728, 134217727}}
 q = paths.Point{134217727, 134217726}
 r, ok = paths.nearest_on_polyline(b[:], q)
 testing.expect(t, ok && r.segment == 0 && transmute(u64)r.t == 0x3feffffffc000000 && r.point == q && transmute(u64)r.distance_sq == 0x3c80000002000000 && !paths.hit_polyline_stroke(b[:], q, 0) && paths.hit_polyline_stroke(b[:], q, 1.0 / 67108864.0))
 c := [4]paths.Point{{-2, 1}, {2, 1}, {2, 3}, {-3, 3}}
 q = paths.Point{0, 2}
 r, ok = paths.nearest_on_polyline(c[:], q)
 testing.expect(t, ok && r.segment == 0 && r.t == 0.5 && r.point == (paths.Point{0, 1}) && r.distance_sq == 1 && paths.hit_polyline_stroke(c[:], q, 1))
 testing.expect(t, !paths.hit_polyline_stroke(c[:], q, transmute(f64)u64(0x3fefffffffffffff)))
}

@(test)
finite_large_distance_and_signed_zero :: proc(t: ^testing.T) {
 negative_zero := transmute(f64)u64(0x8000000000000000)
 vertices := [2]paths.Point{{negative_zero, 0}, {1, 0}}
 result, ok := paths.nearest_on_polyline(vertices[:], paths.Point{-1, 0})
 testing.expect(t, ok && transmute(u64)result.point.x == 0x8000000000000000)
 vertices = [2]paths.Point{{0, 0}, {0, 0}}
 q := paths.Point{1.0e154, 0}
 result, ok = paths.nearest_on_polyline(vertices[:], q)
 testing.expect(t, ok && result.distance_sq > 0 && paths.hit_polyline_stroke(vertices[:], q, 1.0e154))
 testing.expect(t, !paths.hit_polyline_stroke(vertices[:], q, 1.0e153))
}

// Rational boundary expectations use IEEE round-to-nearest, ties-to-even.
@(test)
binary64_boundaries :: proc(t: ^testing.T) {
 vertices := [2]paths.Point{{0, 0}, {0, 0}}
 high := transmute(f64)u64(0x5ff0000000000000) // 2^512
 below := transmute(f64)u64(0x5fefffffffffffff)
 r, ok := paths.nearest_on_polyline(vertices[:], paths.Point{0, high})
 testing.expect(t, !ok && r == (paths.Polyline_Nearest{}))
 testing.expect(t, !paths.hit_polyline_stroke(vertices[:], paths.Point{0, high}, high))
 r, ok = paths.nearest_on_polyline(vertices[:], paths.Point{0, below})
 testing.expect(t, ok && r.segment == 0 && r.t == 0 && r.point == vertices[0] && transmute(u64)r.distance_sq == 0x7feffffffffffffe)
 testing.expect(t, paths.hit_polyline_stroke(vertices[:], paths.Point{0, below}, high))
 tiny := transmute(f64)u64(0x1e50000000000000) // 2^-538
 twice := tiny * 2
 r, ok = paths.nearest_on_polyline(vertices[:], paths.Point{tiny, tiny})
 testing.expect(t, ok && r.segment == 0 && r.t == 0 && r.point == vertices[0] && transmute(u64)r.distance_sq == 0)
 testing.expect(t, !paths.hit_polyline_stroke(vertices[:], paths.Point{tiny, tiny}, tiny) && paths.hit_polyline_stroke(vertices[:], paths.Point{tiny, tiny}, twice))
 r, ok = paths.nearest_on_polyline(vertices[:], paths.Point{twice, 0})
 testing.expect(t, ok && r.segment == 0 && r.t == 0 && r.point == vertices[0] && transmute(u64)r.distance_sq == 1)
 testing.expect(t, paths.hit_polyline_stroke(vertices[:], paths.Point{twice, 0}, twice) && !paths.hit_polyline_stroke(vertices[:], paths.Point{twice, 0}, transmute(f64)(transmute(u64)twice - 1)))
}

@(test)
reversed_and_signed_zero :: proc(t: ^testing.T) {
 vertices := [2]paths.Point{{1, 0}, {-18014398509481984.0, 0}}
 r, ok := paths.nearest_on_polyline(vertices[:], paths.Point{0, 0})
 testing.expect(t, ok && r.segment == 0 && r.t == 1.0 / 18014398509481984.0 && r.point == (paths.Point{0, 0}) && r.distance_sq == 0)
 testing.expect(t, paths.hit_polyline_stroke(vertices[:], paths.Point{0, 0}, 0))
 neg := transmute(f64)u64(0x8000000000000000)
 vertices = [2]paths.Point{{neg, 0}, {0, neg}}
 r, ok = paths.nearest_on_polyline(vertices[:], paths.Point{0, 0})
 testing.expect(t, ok && r.segment == 0 && r.t == 0 && transmute(u64)r.point.x == 0x8000000000000000 && transmute(u64)r.point.y == 0 && transmute(u64)r.distance_sq == 0)
 testing.expect(t, paths.hit_polyline_stroke(vertices[:], paths.Point{0, 0}, 0) && paths.hit_polyline_stroke(vertices[:], paths.Point{0, 0}, neg))
}

@(test)
rounded_one_score_ordering :: proc(t: ^testing.T) {
 vertices := [3]paths.Point{{1, 1.0 / 1073741824.0}, {1, 1.0 / 1073741824.0}, {1, 0}}
 q := paths.Point{0, 0}
 r, ok := paths.nearest_on_polyline(vertices[:], q)
 testing.expect(t, ok && r.segment == 1 && r.t == 1 && r.point == (paths.Point{1, 0}) && r.distance_sq == 1)
 testing.expect(t, paths.hit_polyline_stroke(vertices[:], q, 1) && !paths.hit_polyline_stroke(vertices[:], q, transmute(f64)u64(0x3fefffffffffffff)))
}

// Nonadjacent segments cross in both interiors; the earlier segment wins.
@(test)
self_crossing_stable_tie :: proc(t: ^testing.T) {
 vertices := [4]paths.Point{{0, 0}, {4, 4}, {0, 4}, {4, 0}}
 query := paths.Point{2, 2}
 result, ok := paths.nearest_on_polyline(vertices[:], query)
 testing.expect(t, ok && result.segment == 0 && result.t == 0.5 && result.point == query && result.distance_sq == 0)
 testing.expect(t, paths.hit_polyline_stroke(vertices[:], query, 0))
}
