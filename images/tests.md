# Gekko image painter verification

Run `mise run test:images` from the Gekko root on macOS. The check builds Raven,
audits package dependencies and visibility, verifies Lean declarations, then
compares generated vectors with production decisions. Logs and the run summary
are in a fresh directory under `.raven`.

The 2026-12-15 acceptance run used Odin dev-2026-12 and Lean 4.36.0. Both
`-o:none` and `-o:speed` produced byte-identical results to Lean for 89,019
rows. The geometry sweep covered 16,408 visible intersections in 70,717 valid
rows, including 4,459 at scale 1.5 and 4,354 at scale 0.625. These scale counts
include either axis and can overlap.

The external consumer checked 1,214 expectations in 19 cases per mode with
Metal validation enabled. A second random seed added 195 expectations per
mode. All 15 isolated mutations compiled and failed their named checks after
the clean baseline passed. The gate rejects build failures, timeouts and
unrelated failures as evidence of detection.

The host has one Metal device. Package tests used forced identity combinations
for cross-device rejection. The terminal error test simulated a host failure
signal after retirement. See [review](review.md) for device coverage and
individual findings.
