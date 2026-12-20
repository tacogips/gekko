# Open connector picking

Design stage only. The change belongs in gekko_paths on macOS with Odin dev-2026-12. No production or workflow changes in this stage.

## Findings and boundary

The migration table in paths/design.md maps render.rs, draw_canvas.rs and lasso_overlay.rs to caller-projected logical positions, separate open subpaths and caller-owned selection. The referenced .raven/path-baseline sources were absent here. No separate picking migration plan or previous picking report was present. ODIN-PACKAGES.md and the paths.prepare call in text/interleave_test.odin agree on ownership. The latter uses paths.Point but also builds a closed triangle and needs a painter. Neither is required to query a connector. docs/metal-import-probe.md concerns renderer transfers only.

Reuse Point = [2]f64 and private finite from paths/types.odin. In paths/geometry.odin, hyp rescales a norm but cannot repair a subtraction that already overflowed. unit_dir conflates zero and invalid lengths. bez_flat measures cross-track error with a separate length test in physical pixels. add_vertex can discard duplicates. None returns an original segment and projection. paths/oracle_test.odin's private seg_hit tests a strip with separate caps and excludes zero length. Keep these helpers, MIN_EDGE_PIXELS, FLAT_TOLERANCE and rendering behavior intact. paths/Geometry.lean explicitly leaves floating arithmetic to tests.

## Proposed minimal change

Add paths/picking.odin with doc comments, one result and two operations. Keep all other declarations @(private = "file"). Proposed signatures follow.

~~~odin
Polyline_Nearest :: struct {
    point: Point,
    segment: int,
    t: f64,
    distance_sq: f64,
}
nearest_on_polyline :: proc(vertices: []Point, query: Point) -> (nearest: Polyline_Nearest, ok: bool)
hit_polyline_stroke :: proc(vertices: []Point, query: Point, tolerance: f64) -> bool
~~~

Borrow read-only for the call. Return only copied values. O(n) time, constant stack space, zero heap or temporary allocator calls, no retained state. Use one private scan for both calls. No document, camera, selection, clip, z-order, dash, painter, device or Metal argument. Keep the current paths → metal dependency from the renderer. Add no imports of ui, window or application code. The consumer imports paths and uses no graphics device. No renderer edits or new package for the primitive.

Use absolute logical screen points for vertices, query, result and nonnegative finite radius tolerance. Squared distance is in points squared. The hit region is the union of closed segment capsules, including round ends and bends. The caller can pass half the projected stroke width plus pointer slop. Zoom world geometry once, keep screen slop fixed and omit backing scale. Query separate subpaths separately. The caller owns picking priority and visibility.

## Invariant

For every prefix of finite adjacent pairs, the scan retains the
lexicographic minimum of (exact squared Euclidean distance, original
zero-based pair index). Visit pairs in ascending index order and replace the
winner only on strict improvement. Keep duplicates and never close the
polyline implicitly. Validate through the last vertex even if the winner has
distance zero. Nil, empty, singleton, a nonfinite coordinate, or an exact
winning score that rounds to infinity returns ({}, false). Hit has the same
input and score validity and also requires a finite nonnegative radius.
Negative zero is a valid zero radius. For a valid scan, hit iff the exact
minimum is at most the exact square of the radius.

### Exact scan from the original coordinates

Use fixed-capacity integer arithmetic for all decisions in the first
implementation. Set g = 2^-1074 and decode every finite input component
directly from its binary64 bits as g times a signed integer I. For raw
exponent E = 0 the magnitude is the fraction field. For 1 <= E <= 2046
the magnitude is (2^52 + fraction) shifted left by E-1 bits. Apply the sign
to nonzero magnitudes and normalize both signed zeros to integer zero.
Decode tolerance in the same units. Carry the original endpoint values for
endpoint returns. No floating subtraction precedes decoding.

For integer vertices A, B and query Q, form e = B-A, w = Q-A, d = e·e,
and n = w·e. If d = 0 or n <= 0, classify at A with parameter 0. Otherwise
if n >= d, classify at B with parameter 1. Otherwise classify as interior
with parameter n/d. For endpoint candidates represent the score as
(N,D) = (|Q-endpoint|², 1). For interior candidates compute
c = e.x*w.y - e.y*w.x and use (N,D) = (c²,d). The physical score is
g²*N/D. Each D is positive. Compare candidate and incumbent by exact
N_candidate*D_best < N_best*D_candidate. For radius g*R compare
N_best <= R²*D_best. Cross multiplication uses positive denominators and
cancels the same g² on both sides. These operations settle equality,
incidence, near ties and inclusive tolerance without a filter or an
inconclusive case.

Use private signed magnitude with 400 little-endian u32 limbs per magnitude
(12,800 bits), a sign, and the active limb bounds. Provide comparison,
addition/subtraction, shifts and schoolbook multiplication over the active
limbs. Trim zero boundary limbs, including whole low zero limbs, so ordinary
scaled binary64 values do not require scanning all 400 limbs in each
operation. Treat limbs outside the active range as zero. Signed combinations
use magnitude addition or magnitude comparison and subtraction. Each
multiplication step uses a u64 accumulator for one limb product plus the
current output limb and carry, bounded by 2^64-1. Keep a fixed set of local
scratch values reused per pair, with no recursion, per-pair storage,
allocator calls or extent-dependent stack usage. O(n) counts segments
with a constant arithmetic bound set by the binary64 format.

Capacity follows from the following strict magnitude bounds, including
opposite-sign maximum finite coordinates.

| Quantity | Magnitude < |
| --- | --- |
| An input integer, including the radius | 2^2098 |
| A coordinate difference | 2^2099 |
| d, n, c and an endpoint squared offset | 2^4199 |
| c² | 2^8398 |
| Score comparison cross product | 2^12597 |
| R²*D | 2^8395 |
| Interior coordinate numerator (d-n)*A + n*B, each axis | 2^6297 |

The interior coordinate bound follows from positive weights with sum d.
No finite input can overflow this workspace. A capacity check guards an
implementation invariant and must be covered by extreme tests. It is not a
validity condition on otherwise supported input. Use the extreme fixtures
to exercise carries, borrows and subtraction across widely separated limbs.

### Projection and public rounding

Round each returned field independently to nearest binary64, ties to even.
For an exact endpoint classification copy its original Point bits and
return the corresponding parameter (0 for a duplicate). For an exact
interior classification round the rational parameter n/d and each coordinate
g*((d-n)*A + n*B)/d. Recompute these from the selected pair once after
scanning, or retain the exact classification and operands in fixed scratch.
Never branch on the public t or use it to reconstruct the point. It may
round to 0 or 1 for an interior projection. Round distance_sq from g²*N/D
even if rounding point or t moves the represented projection. A positive
score may round to +0. Such a score stays positive for ordering and radius
tests. Interior exact zero coordinates round to +0 and a negative nonzero
coordinate that underflows retains its sign.

For a nonzero magnitude x = (P/D)*2^k, k is 0 for t, -1074 for a
coordinate, or -2148 for distance_sq. Compute floor(log2(P/D)) from the
difference of integer bit lengths and one exact shifted comparison, then add
k to obtain e2. An e2 above 1023 rounds to infinity. Otherwise use binary
quantum 2^j with j = max(e2-52,-1074). Shift P or D by the signed difference
k-j, then divide by shifted-denominator comparison/subtraction from
quotient bit 52 through bit 0 to obtain the integer quotient and remainder.
The quotient is below 2^53 before rounding. Increment it when twice the
remainder exceeds the divisor or equals it with an odd quotient. Pack the
bits directly, handling a carry into the next binade or from subnormal to
normal. A carry past the maximum finite binade rounds to infinity. Encode
zero directly when P is zero. Shifted operands need less than 2^9473 for
this rounding path (numerator shift at most 1074, divisor shift at most
3119). The initial bit-length comparison and the quotient-bit divisor
shifts also fit: the first aligns the operand bit lengths and the latter
adds at most 52 bits. This conversion uses no float intermediate.

The supported input range is the full finite binary64 range on each axis,
including subnormals and signed zeros, with at least two vertices. Within
it, the sole numerical result failure is a winning squared distance that
rounds to infinity. Interior coordinates lie between the finite endpoints.
A losing score outside binary64 range never invalidates the scan. The hit
procedure need only check the winning score's finite-rounding condition
by testing N < ((2^3172 - 2^3118)*D), which is the exact overflow midpoint
2^1024 - 2^970 expressed in g² units and cross multiplied. The right-hand
side is below 2^7371. It may omit output point and parameter conversion.
A finite radius whose square exceeds binary64 range still uses the exact
comparison. The scope is
the coordinates the caller supplied after its screen transform.

## Executable obligations

Picking.lean proves numerator bounds, both clamps, interior identity and minimal squared offset for any integer competitor u in [0,d]. This is the exact rational model after clearing common denominators. For the ordered update of two rational scores, instantiate the theorem with N_best*D_candidate and N_candidate*D_best in the common positive denominator. The comparisons and equality are the same as in the exact scan. Multiplying |w-(u/d)e|² by d² gives d²|w|²-dn²+d(u-n)². Thus the constant drops out. Common positive scaling covers rational competitors. The separate stable theorem proves minimum score and left bias for one ordered update. Applying it to the prefix winner and the next index gives the scan invariant. Zero-length handling, machine rounding and Odin equivalence remain native obligations.

picking.qnt models just the scan, with -1 for an invalid candidate. Its safe predicate recomputes validity and checks the winning index against every prefix entry, including after invalidation. This is a bounded simulation, with no editor state machine or claim of native replay. Run from checkout root after mise run build:raven.

~~~sh
mise exec -- .raven/raven lean prove docs/odin-followup-gekko-picking/Picking.lean
mise exec -- .raven/raven quint check docs/odin-followup-gekko-picking/picking.qnt
mise exec -- .raven/raven quint simulate docs/odin-followup-gekko-picking/picking.qnt safe 20 8 12345
~~~

## Acceptance and wiring for implementation

1. Add tests/picking/consumer_test.odin and oracle_test.odin in a single external test package importing paths by relative path. Call both exported procedures. Use local fixed arrays and rejecting/counting allocators for both context allocators around repeated calls, restoring before assertions. Require zero attempts and unchanged input.
2. Project world [(0,0),(40,0),(40,20)] by origin (73,-19) plus zoom times position at 0.25, 1 and 4. Query origin + (20 zoom, 3). Expect segment 0, t = 0.5, projected midpoint, distance_sq = 9 and hit at 3, miss just below 3. Repeat on segment 1 with offset (3,0) from its midpoint. A probe halfway along the missing closing diagonal at zero tolerance must miss. Exercise a changed pan.
3. Include both endpoint clamps, diagonal interior, reversed order,
   self-crossings, shared vertices, retraced edges, equal parallel distances,
   a later strictly closer segment, duplicates before and after the winner,
   collapsed chains, nil and singleton. Exercise invalid components in both
   axes and trailing NaN after an exact hit, ±infinity, and negative, NaN
   and infinite radii. For every extreme fixture below, check nearest
   validity and the specified fields or zero result, plus each hit outcome.
4. Compare real exported Odin results to an independent exact small-grid oracle. For endpoints and queries in {-2,-1,0,1,2}², enumerate k = 0..D with D = max(1, |b-a|²) integer. Minimize |(D-k)a+kb-Dq|²/D² by integer arithmetic. This grid contains the exact minimizer because the unclamped projection numerator is integral. Enumerate triples of vertices too. Resolve equal scores independently by minimum original index then minimum k. Cross multiply in i64. Compare validity, index and hit exactly for radii 0, 0.5, 1 and 2. Compare t, point components and distance_sq within 32 machine epsilons times max(1,abs(expected)) on this small grid only. Print the first failing fixture. No production helper in expected values. Mutating < to <=, removing the clamp or stopping on an early hit must fail.
5. Move the reviewed proof to paths/Picking.lean during implementation. In mise.toml add verify:picking depending on build:raven, invoking .raven/raven lean prove paths/Picking.lean then odin test tests/picking -vet -debug -o:none -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:.raven/picking-debug and the same test without -debug at -o:speed with -out:.raven/picking-speed. Require nonzero executed tests and both suites passing. Keep test:paths unchanged. Repeat the compiler dependency check below. Preserve complete foreground logs and final statuses under .raven.

### Extreme regression fixtures

M = largest finite binary64, s = 2^-1074, and nextDown(x) is the adjacent
binary64 value below x. Construct these from exact powers and bit patterns. A repeated point is written
[A,A]. Unless stated, the winning index is 0. The result point and any
specified rounded field are exact binary64 expectations. Use a rational
oracle for the explicitly named rational fields. For exact determinants
expressed in screen units, e and w in this table refer to the original
dyadic differences before conversion to integer units.

| Vertices and query | Nearest expectation | Stroke expectations |
| --- | --- | --- |
| [(1,0),(2^55,2^55)], Q=(2^54,2^54) | Valid interior. det(e,w)=2^54. Score rounds from 2^108/((2^55-1)^2+2^110) and is positive. | Radius 0 misses. Radius 0.5 hits. |
| [(0,0),(134217728,134217727)], Q=(134217727,134217726) | Valid interior. det(e,w)=-1. Score rounds from 1/(134217728²+134217727²) and is positive. | Radius 0 misses. Radius 2^-26 hits. |
| [(1,2^-30),(1,2^-30),(1,0)], Q=(0,0) | Valid, index 1, t=1, point (1,0), score 1, although both scores round to 1. | Radius 1 hits. Its immediate predecessor misses. |
| [(1,2^-30),(1,2^-30)], Q=(0,0) | Valid, t=0, point (1,2^-30), score rounds to 1 from above. | Radius 1 misses. |
| [(-2,1),(2,1),(2,3),(-3,3)], Q=(0,2) | Valid, index 0, t=0.5, point (0,1), score 1. Segments 0 and 2 tie with different interior denominators. | Radius 1 hits. Its immediate predecessor misses. |
| [(-2^54,0),(1,0)], Q=(0,0), also reversed | Valid interior, point (0,0), score 0. Forward t rounds to 1. Reverse t rounds from 1/(2^54+1) to 2^-54. | Radius 0 hits in both orders. |
| [(0,0),(2,0)], Q=(s,0) | Valid interior, t rounds to 0, point (s,0), score 0. | Radius 0 hits. |
| [(-M,0),(M,0)], Q=(0,1) | Valid interior, t=0.5, point (0,0), score 1. | Radius 1 hits. Radius 0 misses. Radius M hits. |
| [(-M,0),(M,0),(M,1)], Q=(M,1) | Valid, index 1, t=1, point (M,1), score 0. | Radius 0 hits. |
| [(-M,0),(-M,0),(M,0)], Q=(M,0) | Valid, index 1, t=1, point (M,0), score 0, despite the first score overflowing if rounded. | Radius 0 hits. |
| [(-M,0),(-M,0)], Q=(M,0) | Invalid, zero result. Winning score rounds to infinity. | Radius M misses. |
| [(0,0),(0,0)], Q=(0,2^512), then Q=(0,nextDown(2^512)) | First invalid, zero result. Second valid, t=0, point (0,0), score rounds from nextDown(2^512)² to nextDown(M). | At radius 2^512 the first misses by score validity and the second hits. |
| [(0,0),(s,0)], Q=(s,s) | Valid, t=1, point (s,0), positive exact score rounds to +0. | Radius 0 misses. Radius s hits. |
| [(0,0),(0,0)], Q=(2^-538,2^-538) | Valid, t=0, point (0,0), exact score 2^-1075 rounds to +0 at the subnormal midpoint. | Radius 2^-538 misses. Radius 2^-537 hits. |
| [(0,0),(0,0)], Q=(2^-537,0) | Valid, t=0, point (0,0), score s. | Radius 2^-537 hits. Its predecessor misses. |
| [(-0,+0),(+0,-0)], Q=(0,0) | Valid duplicate, t=0, point bits copied from the first vertex, score +0. | Either sign of zero radius hits. |

## Design verification evidence

All paths relative to checkout root. Logs end with the process exit status.

| Check | Exit | Complete log |
| --- | --- | --- |
| mise run build:raven and mise exec -- python -B .agents/skills/odin-package-design/scripts/deps.py paths --require metal --forbid window --forbid ui --forbid-tests-under . (closure metal and paths) | 0 | .raven/picking-design.cG63Lh8g |
| Raven Lean prove and axiom audit | 0 | .raven/picking-design.0NiYYY2r |
| Initial Quint typecheck, assignment needed parentheses | 1 | .raven/picking-design.9GXXXXXs |
| Corrected Quint check and simulation, seed 12345, 20 traces up to 8 steps, .raven/traces.4428949449 | 0 | .raven/picking-design.an6DFuvB |

Revision checks used the existing local Raven CLI. The Fraction probe used
exact rational interpolation and direct squared residuals to check the
extreme fixture expectations. Endpoint bit copying, fixed-limb arithmetic
and field packing still require the native tests.

| Revision check | Exit | Complete log |
| --- | --- | --- |
| Raven Lean prove and axiom audit | 0 | .raven/picking-revision-lean.KhwAc9jW |
| Raven Quint check and simulation, seed 12345, 20 traces up to 8 steps, .raven/traces.0518568160 | 0 | .raven/picking-revision-quint.4ZaTkq1d |
| Independent Python Fraction probe, 18 numerical fixture variants | 0 | .raven/picking-revision-fixtures.CsCKc9Cc |

An initial revision run used a reserved zsh variable for logging and failed
to record the command exit codes. The table records the complete reruns.

Native picking tests, allocation checks, oracle comparison and mise run verify:picking remain unchecked until implementation. No GPU suite was run.
