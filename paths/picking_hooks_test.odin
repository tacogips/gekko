#+test
package gekko_paths

@(private) PICKING_TEST_HOOKS :: #config(PICKING_TEST_HOOKS, false)
when PICKING_TEST_HOOKS {
 picking_test_wide_nearest :: proc(v: []Point, q: Point) -> (Polyline_Nearest, bool) {return picking_wide_nearest(v, q)}
 picking_test_wide_hit :: proc(v: []Point, q: Point, r: f64) -> bool {return picking_wide_hit(v, q, r)}
 picking_test_nearest_route :: proc(v: []Point, q: Point) -> bool {_, _, grid := picking_nearest_dispatch(v, q); return grid}
 picking_test_hit_route :: proc(v: []Point, q: Point, r: f64) -> bool {_, grid := picking_hit_dispatch(v, q, r); return grid}
 picking_test_round :: proc(p, d: u128) -> f64 {return grid_round(p, d, 0)}
 picking_test_grid :: proc(v: []Point, q: Point) -> bool {_, _, ok := grid_scan(v, q); return ok}
}
