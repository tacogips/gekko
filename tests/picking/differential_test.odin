#+test
package picking_test
import "core:testing"
import "base:runtime"

import paths "../../paths"

when #config(PICKING_TEST_HOOKS, false) {
@(test)
grid_exact_radius_predecessor :: proc(t: ^testing.T) {
 vertices := [2]paths.Point{{0, 0}, {8, 0}}
 query := paths.Point{4, 5}
 radius := f64(5)
 previous := transmute(f64)(transmute(u64)radius - 1)
 testing.expect(t, paths.picking_test_hit_route(vertices[:], query, radius))
 testing.expect(t, !paths.picking_test_hit_route(vertices[:], query, previous))
 testing.expect(t, paths.hit_polyline_stroke(vertices[:], query, radius))
 testing.expect(t, !paths.hit_polyline_stroke(vertices[:], query, previous))
 radii := []f64{radius, previous}
 for r in radii {
  testing.expect(t, paths.hit_polyline_stroke(vertices[:], query, r) == paths.picking_test_wide_hit(vertices[:], query, r))
 }
}

@(test)
grid_differential :: proc(t: ^testing.T) {
 seed := u64(1234567)
 for iteration in 0..<300 {
  v: [8]paths.Point
  count := 2 + iteration % 7
  for &p in v {for axis in 0..<2 {seed = seed ~ (seed << 13); seed = seed ~ (seed >> 7); seed = seed ~ (seed << 17); p[axis] = f64(i64(seed % 32769)-16384); if iteration % 2 == 0 {p[axis] /= 16}}}
  q := paths.Point{f64(i64(seed % 524289)-262144)/16, f64(iteration-150)/16}
  a, ok := paths.nearest_on_polyline(v[:count], q)
  b, wide_ok := paths.picking_test_wide_nearest(v[:count], q)
  testing.expect(t, paths.picking_test_nearest_route(v[:count], q) && paths.picking_test_hit_route(v[:count], q, f64(iteration)/16) && ok == wide_ok && a.segment == b.segment && transmute(u64)a.t == transmute(u64)b.t && transmute(u64)a.distance_sq == transmute(u64)b.distance_sq && transmute(u64)a.point[0] == transmute(u64)b.point[0] && transmute(u64)a.point[1] == transmute(u64)b.point[1])
  radius := f64(iteration)/16
  testing.expect(t, paths.hit_polyline_stroke(v[:count], q, radius) == paths.picking_test_wide_hit(v[:count], q, radius))
 }
}

}

when #config(PICKING_TEST_HOOKS, false) {
@(test)
grid_dispatch_edge_cases :: proc(t: ^testing.T) {
 negzero := transmute(f64)u64(0x8000_0000_0000_0000)
 nan := transmute(f64)u64(0x7ff8_0000_0000_0000)
 cases := [][5]paths.Point{
  {{negzero, 0}, {negzero, 0}, {1, 0}, {1, 0}, {0, 0}},
  {{-1, 0}, {1, 0}, {-1, 0}, {1, 0}, {0, 1}},
  {{-16384, -16384}, {16384, 16384}, {16384, -16384}, {-16384, 16384}, {1.0/16, 0}},
  {{0, 0}, {3, 1}, {7, 2}, {8, 3}, {1, 1}},
  {{0, 0}, {1, 0}, {16384.0625, 0}, {2, 0}, {0, 1}},
  {{0, 0}, {1, 0}, {nan, 0}, {2, 0}, {0, 1}},
 }
 for &c in cases {
  v := c[:4]; q := c[4]
  a, ok := paths.nearest_on_polyline(v, q)
  b, wide_ok := paths.picking_test_wide_nearest(v, q)
  testing.expect(t, ok == wide_ok)
  if ok && wide_ok {
   testing.expect(t, a.segment == b.segment && transmute(u64)a.t == transmute(u64)b.t && transmute(u64)a.distance_sq == transmute(u64)b.distance_sq && transmute(u64)a.point[0] == transmute(u64)b.point[0] && transmute(u64)a.point[1] == transmute(u64)b.point[1])
  }
  radii := []f64{negzero, 0, 1, 1.0/16, 16384.0625, nan}
  for radius in radii {
   testing.expect(t, paths.hit_polyline_stroke(v, q, radius) == paths.picking_test_wide_hit(v, q, radius))
  }
 }
}
}

when #config(PICKING_TEST_HOOKS, false) {
@(test)
grid_routes_and_rounding :: proc(t: ^testing.T) {
 v := [3]paths.Point{{0, 0}, {1, 0}, {2, 0}}
 q := paths.Point{0, 0}
 testing.expect(t, paths.picking_test_nearest_route(v[:], q))
 testing.expect(t, paths.picking_test_hit_route(v[:], q, 1))
 testing.expect(t, !paths.picking_test_hit_route(v[:], q, 1.01))
 v[2][0] = 1.01
 testing.expect(t, !paths.picking_test_nearest_route(v[:], q))
 testing.expect(t, !paths.picking_test_hit_route(v[:], q, 0))
 testing.expect(t, paths.picking_test_round((u128(1)<<53)+1, 2) == f64(4503599627370496))
 testing.expect(t, paths.picking_test_round((u128(1)<<53)+3, 2) == f64(4503599627370498))
 testing.expect(t, paths.picking_test_round((u128(1)<<54)-1, 2) == f64(9007199254740992))
}
}

when #config(PICKING_TEST_HOOKS, false) {
@(test)
grid_late_invalid_and_fallback_allocation :: proc(t: ^testing.T) {
 nan := transmute(f64)u64(0x7ff8_0000_0000_0000)
 vertices := [4]paths.Point{{0, 0}, {1, 0}, {2, 0}, {nan, 0}}
 q := paths.Point{0, 0}
 testing.expect(t, !paths.picking_test_nearest_route(vertices[:], q))
 testing.expect(t, !paths.picking_test_hit_route(vertices[:], q, 1))
 _, ok := paths.nearest_on_polyline(vertices[:], q)
 testing.expect(t, !ok && !paths.hit_polyline_stroke(vertices[:], q, 1))
 vertices[3] = {16384.0625, 0}
 testing.expect(t, !paths.picking_test_nearest_route(vertices[:], q))
 saved_allocator, saved_temp := context.allocator, context.temp_allocator
 track, temp_track: Attempt_Allocator
 context.allocator = runtime.Allocator{procedure = count_attempt, data = &track}
 context.temp_allocator = runtime.Allocator{procedure = count_attempt, data = &temp_track}
 _, ok = paths.nearest_on_polyline(vertices[:], q)
 hit := paths.hit_polyline_stroke(vertices[:], q, 1)
 context.allocator, context.temp_allocator = saved_allocator, saved_temp
 testing.expect(t, ok && hit && track.count == 0 && temp_track.count == 0)
}
}

when #config(PICKING_TEST_HOOKS, false) {
@(test)
grid_fast_path_allocation :: proc(t: ^testing.T) {
 vertices := [3]paths.Point{{-16384, -1}, {16384, 1}, {0, 2}}
 query := paths.Point{1.0/16, 1}
 testing.expect(t, paths.picking_test_nearest_route(vertices[:], query))
 testing.expect(t, paths.picking_test_hit_route(vertices[:], query, 1))
 saved_allocator, saved_temp := context.allocator, context.temp_allocator
 track, temp_track: Attempt_Allocator
 context.allocator = runtime.Allocator{procedure = count_attempt, data = &track}
 context.temp_allocator = runtime.Allocator{procedure = count_attempt, data = &temp_track}
 result, ok := paths.nearest_on_polyline(vertices[:], query)
 hit := paths.hit_polyline_stroke(vertices[:], query, 1)
 context.allocator, context.temp_allocator = saved_allocator, saved_temp
 wide, wide_ok := paths.picking_test_wide_nearest(vertices[:], query)
 testing.expect(t, ok && wide_ok && hit == paths.picking_test_wide_hit(vertices[:], query, 1))
 testing.expect(t, track.count == 0 && temp_track.count == 0)
 testing.expect(t, result.segment == wide.segment && transmute(u64)result.t == transmute(u64)wide.t && transmute(u64)result.distance_sq == transmute(u64)wide.distance_sq && transmute(u64)result.point[0] == transmute(u64)wide.point[0] && transmute(u64)result.point[1] == transmute(u64)wide.point[1])
}
}

when #config(PICKING_TEST_HOOKS, false) {
@(test)
grid_review_fixtures :: proc(t: ^testing.T) {
 negzero := transmute(f64)u64(0x8000_0000_0000_0000)
 nan := transmute(f64)u64(0x7ff8_0000_0000_0000)
 inf := transmute(f64)u64(0x7ff0_0000_0000_0000)
 tiny := transmute(f64)u64(1)
 above := transmute(f64)(transmute(u64)f64(16384) + 1)
 below := transmute(f64)(transmute(u64)f64(16384) - 1)
 fixtures := [][5]paths.Point{
  {{-16384,-16384},{16384,-16383.9375},{16384,-16383.9375},{16384,-16383.9375},{0,16384}},
  {{1,0},{negzero,negzero},{negzero,negzero},{negzero,negzero},{-1,0}},
  {{0,0},{1,0},{0,0},{2,0},{0,1}},
  {{0,0},{1,0},{2,0},{inf,0},{0,0}},
  {{0,0},{1,0},{2,0},{nan,0},{0,0}},
  {{0,0},{1,0},{2,0},{above,0},{0,0}},
  {{0,0},{1,0},{2,0},{below,0},{0,0}},
  {{0,0},{1,0},{2,0},{tiny,0},{0,0}},
  {{0,0},{1,0},{2,0},{3,0},{inf,0}},
  {{1e200,0},{1e200,1},{1e200,2},{1e200,3},{-1e200,0}},
 }
 for &fixture, index in fixtures {
  original := fixture
  v := fixture[:4]; q := fixture[4]
  expected_grid := index < 3
  testing.expect(t, paths.picking_test_nearest_route(v,q) == expected_grid)
  a, ok := paths.nearest_on_polyline(v,q)
  b, bok := paths.picking_test_wide_nearest(v,q)
  testing.expect(t, ok == bok && a.segment == b.segment && transmute(u64)a.t == transmute(u64)b.t && transmute(u64)a.distance_sq == transmute(u64)b.distance_sq && transmute(u64)a.point[0] == transmute(u64)b.point[0] && transmute(u64)a.point[1] == transmute(u64)b.point[1])
  radii := []f64{0, 1, transmute(f64)(transmute(u64)f64(1)-1), -1, nan, inf, tiny, 16384.0625}
  for radius in radii {
   expected_hit_grid := expected_grid && (radius == 0 || radius == 1)
   testing.expect(t, paths.picking_test_hit_route(v,q,radius) == expected_hit_grid)
   testing.expect(t, paths.hit_polyline_stroke(v,q,radius) == paths.picking_test_wide_hit(v,q,radius))
  }
  for p, i in fixture {for component, j in p {testing.expect(t, transmute(u64)component == transmute(u64)original[i][j])}}
 }
}
}

when #config(PICKING_TEST_HOOKS, false) {
@(test)
grid_unequal_tie_and_negative_neighbors :: proc(t: ^testing.T) {
 v := [4]paths.Point{{-2,0},{2,0},{2,2},{-1,2}}
 q := paths.Point{0,1}
 a, ok := paths.nearest_on_polyline(v[:], q)
 b, bok := paths.picking_test_wide_nearest(v[:], q)
 testing.expect(t, ok && bok && a.segment == 0 && a.segment == b.segment && transmute(u64)a.t == transmute(u64)b.t && transmute(u64)a.distance_sq == transmute(u64)b.distance_sq && transmute(u64)a.point[0] == transmute(u64)b.point[0] && transmute(u64)a.point[1] == transmute(u64)b.point[1])
 limit := transmute(u64)f64(-16384)
 neighbors := [2]u64{limit-1, limit+1}
 for bits in neighbors {
  vertices := [2]paths.Point{{0,0},{transmute(f64)bits,0}}
  testing.expect(t, !paths.picking_test_nearest_route(vertices[:], q) && !paths.picking_test_hit_route(vertices[:], q, 1))
  x, xok := paths.nearest_on_polyline(vertices[:], q)
  y, yok := paths.picking_test_wide_nearest(vertices[:], q)
  testing.expect(t, xok == yok && x.segment == y.segment && transmute(u64)x.t == transmute(u64)y.t && transmute(u64)x.distance_sq == transmute(u64)y.distance_sq && transmute(u64)x.point[0] == transmute(u64)y.point[0] && transmute(u64)x.point[1] == transmute(u64)y.point[1])
  testing.expect(t, paths.hit_polyline_stroke(vertices[:], q, 1) == paths.picking_test_wide_hit(vertices[:], q, 1))
 }
}
}

when #config(PICKING_TEST_HOOKS, false) {
@(test)
grid_round_midpoint_neighbors :: proc(t: ^testing.T) {
 // Values immediately below, at, and above the midpoint between 1 and its successor.
 denominator := u128(1) << 54
 expected := [3]u64{0x3ff0_0000_0000_0000, 0x3ff0_0000_0000_0000, 0x3ff0_0000_0000_0001}
 for offset in 1..=3 {
  actual := paths.picking_test_round(denominator + u128(offset), denominator)
  testing.expect(t, transmute(u64)actual == expected[offset-1])
 }
}
}
