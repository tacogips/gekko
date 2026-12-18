# Locating Copy acquisition stalls

The loaded M4 shared Copy-1 frame took 93.185 ms. Acquisition occupied
52.518 ms and the CPU spent 39.398 ms in the completion wait. The 0.460 ms
GPU interval can overlap host work and waiting. The remaining host time
includes setup, encoding, commit and cleanup. Acquisition precedes the pass
choice. Neither the shared pass nor memcpy can be identified as the cause
from that observation. Measure which interval grew on each slow frame.

## Two builds, one workload

Keep the existing pass benchmark, its CLI defaults, accounting, streams,
report, controls and gates intact. Add an opt-in driver in the same Darwin
benchmark package using the existing producer, scene, separate and combined
draws, gputest command and frame clock. Use independent compile-time switches
for the driver and the acquisition probes, both default false. Build the
driver twice with Odin dev-2026-12, strict vetting, warnings as errors,
-o:speed and PIXEL_BUFFER_COUNTERS=false. Disable allocator tracking,
PIXEL_BUFFER_OPT_BENCH and all Metal API and shader validation for both timed
processes, clearing inherited overrides including MTL_DEBUG_LAYER,
MTL_SHADER_VALIDATION and METAL_DEVICE_WRAPPER_TYPE. Record effective flags,
tool versions, device, execution order and validation settings. Fail on
unexpected diagnostics, validation activation or nonzero exit.

The control uses the same outer timestamps with every inner probe compiled
out. Use Odin when guards around declarations, calls, scratch writes, tags
and clock reads in api.odin and pool.odin. Share the benchmark's monotonic
stamp procedure and existing opt_bench_mark/record boundaries where possible.
The old two durations cannot establish containment. Capture both endpoints
without changing legacy timing behavior. Inspect disabled build output for
probe references and exercise the ordinary baseline. No new imports into
the importer, no changes to decisions, faults, pooling or public shipping API.

For each build run Direct-1 then Copy-1 at 1920 × 1080 with one source,
one ticket and capacity one. Use .Allow_Copy and verify the returned path,
IOSurface for Direct and padded non-surface bytes for Copy. Before warming,
render both modes with readback, require successful completion, compare all
8,294,400 BGRA bytes and record matching digests and lengths per scene.
Check the same outputs across builds. Free readbacks before timing. Keep
the source stable through retirement, poll after the existing wait, close,
destroy the pool and check producer release and padding as in the baseline.

Run pairs -10 through -1 for warmup then 0 through 99 inclusive, slots 0
then 1. Shared iff pair + slot is odd. Preserve every execution in order.
Preallocate fixed storage before timing and emit after the batch. Exclude
formatting, file access, hashing, reporting allocations, pixel checks and
readback from timed frames. Add no waits, command buffers or synchronization.
Keep the same autorelease scope and host draw checks. Fail the run on any
unsuccessful operation. Never retry a frame or silently discard a slow pair.

## One observation per acquisition

Use a single-threaded, benchmark-only scratch record, cleared and bound to
the expected frame before starting it. Borrow the clock only for the run.
Record once per successful acquisition, including warmups, with explicit
presence and a frame token. Check exactly one success and consume by value
after the frame. Reject missing, repeated, stale or partial writes. Disarm
and clear on failure and exit. No retained native objects, heap ownership,
new state machine or changes to rollback and ticket lifetimes.

Use integer nanoseconds from the same tick_now epoch for all CPU endpoints.
Retain the seven outer stamps from benchmark/frame in order, before begin,
after begin, after the single acquisition and ticket storage, after encoding,
after commit, after wait and after cleanup. Total spans 0–6, acquisition
1–2 and CPU wait 4–5. Inside 1–2 capture four half-open spans in import_copy.

| Span | Start and stop | Required metadata |
| --- | --- | --- |
| Resource | Existing allocation mark after staging_prepare through hit lookup or eviction and allocation ending at the allocation record | Actual prep mode and fresh versus reuse |
| Lock | Immediately around the successful read-only CVPixelBufferLockBaseAddress | Successful return |
| Upload | Existing upload boundaries around the actual linear copy_rows or tiled region submission | Actual branch, width, height, source and destination layout, payload bytes |
| Unlock | Immediately around the matching CVPixelBufferUnlockBaseAddress | Successful return |

Keep checks, base address lookup, staging commit and ledger work outside
those spans where they already occur. Exclude the test-only unpooled fault
path from this workload and reject it if observed. Record a hit as reuse
even if lookup takes zero ticks. The fixed single-slot scene should hit
after the validation draws with unchanged layout and completed retirement.
Check this against the observed preparation and allocation branch.

Derive bytes at the transfer site from the executed copy length or row
length times rows, or the submitted BGRA region extent. Cross-check with
4 × width × height = 8,294,400. Exclude padding, backing capacity and
unobservable driver traffic. Label a linear bulk copy only when both pitches
equal 7680, otherwise label linear rows. The producer's 7700-byte Copy pitch
rules out bulk here. Check aligned linear destination pitch against the
plan. A tiled replaceRegion has a source stride and no observable physical
destination stride. Record it separately. Check consistency with device
capabilities and stable plan across the scene.

Direct and probe-off rows retain acquisition and wait and have absent Copy
fields including residual. Direct transfers zero upload bytes by policy.
Use an explicit absent marker for unobserved measurements, never a numeric
sentinel. A present zero duration is valid for an inner span.

## Evidence and rejection rules

Run check.py with the workflow's fresh evidence directory under the local
Raven home. Resolve the home with .raven/raven home, reject symlink escapes
and preexisting output targets. Allow the workflow's already created empty
directory. Use the repository scratch convention for builds. Keep binaries,
complete stdout, stderr, command logs with exits, raw streams, controls and
reports under that evidence directory. Use fresh run and build identities
passed to the real binaries and echoed with compiled configuration. Bind
the manifest to source, binary and stream digests. Check for changed inputs
and re-read the saved streams and report before declaring success.

Use a distinct versioned stream with fixed fields, one header, validation
records, ordered warmup and measured rows, scene counts and a final success
trailer followed by EOF. Bind each row to run, build, scene, phase, pair,
slot, mode and monotonically increasing frame ID. Include raw outer stamps,
GPU validity and endpoints, acquisition token and optional probe data.
Validate against the expected schedule before sorting. Reject unknown fields
or tags, malformed numbers, overflow, duplicates, truncation, extra data,
wrong device or settings, mismatched identities and stale streams.

Require nonnegative signed-64-bit CPU stamps, strictly increasing outer
stamps and previous end ≤ next start throughout each process. Validate
acquisition start ≤ resource start ≤ resource end ≤ lock start ≤ lock end
≤ upload start ≤ upload end ≤ unlock start ≤ unlock end ≤ acquisition end.
Check endpoints before subtracting. Recompute durations in wide integers.
Residual equals acquisition minus the four durations and must also equal
the sum of all five gaps, including entry and exit. Reject disagreement
with any emitted values. Residual includes unmeasured work and probe costs.

Read gt.gpu_interval after wait. Preserve finite seconds at round-trip
precision with explicit validity. Require positive increasing valid endpoints,
ordered nonoverlapping valid intervals across serialized commands and the
API's zero pair for unavailable data. Keep invalid intervals absent in
reports. Require paired valid GPU observations in each submission order per
scene and build and publish coverage. Never align GPU absolute timestamps
to the CPU epoch, subtract GPU time from host durations or filter CPU tails
by GPU availability.

## Selecting and interpreting frames

Group measured rows by build, source and mode. Independently sort complete
rows by (total ns, frame ID) and (acquisition ns, frame ID), ascending.
For each show nearest-rank p50, p95 and maximum (one-based 50, 95 and 100
here), with IDs, original stage data, total, acquisition, residual, wait,
GPU availability and interval, and the opposite mode from the same pair.
Use the last ID for a tied maximum. Recompute selections from raw data and
compare the entire saved report. Never sum percentiles or attach a stage
from another rank. Present paired shared minus separate differences by
order and compare probe-on and probe-off distributions separately. Runs
are independent across builds. Include counts, spread and outliers.
Scheduling, page faults, contention, timer resolution, probe perturbation
and run order limit attribution. A tail selected on one mode biases its
comparison. Make no speedup claim or machine-dependent pass threshold.

Timing.lean models validated endpoints as naturals. Copy.containment,
partition, accounting and audit derive bounds, the gap identity and unique
residual from endpoint order. frame_budget covers the two disjoint CPU
intervals. Instantiate ranked with whole records and either metric above.
same_rows and sorted prove permutation and tie ordering. nearest_rank proves
the ceiling bounds for any nonempty cohort and integer percentile 1–100.
percentile proves membership and both sides of the selected rank. worst
dominates every input row. Native placement, clock accuracy, parsing,
cohort completeness, unique IDs and report fidelity require separate checks.

Run clean real streams through the auditor, then isolated negative fixtures,
then restore and re-audit the original evidence byte for byte. Require the
intended rejection for each mutation, including schedule and nonce errors,
stale probe tokens, wrong presence, pitch/path/byte mismatches, reversed,
overlapping or escaped spans even with plausible sums, residual errors,
invalid GPU data, failed equality, forged ranks, swapped stage rows and
omitted maxima. Include positive ties, zero spans and unavailable GPU cases.
Only after all checks print COPY_STALLS_OK alone on its line. Preserve the
workflow proof stamp, staging Quint check, baseline run and independent
review gates.
