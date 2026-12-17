# Cluster edges in a shaped line

Use `cluster_edges(&line, byte_offset)` to draw a block or underline over a
character. Both results are x coordinates in points relative to the same pen
as `caret_at`. Use the smaller coordinate for the left edge and the absolute
difference for the width. The pair is directed, so a right-to-left cluster
typically has a larger leading coordinate. Both coordinates may coincide for
a zero-width cluster. Choose the fallback width in the caller.

A byte in the interior of a composed cluster refers to that entire cluster.
Negative offsets, the end of the line, empty input, an unready line and an
unresolved run return false. A line must stay alive throughout the call.

The query binary-searches the existing stop table. When either stop has
two positions, it walks Core Text runs in visual order, accumulating their
typographic advances from the leftmost outer stop (including negative RTL
trailing whitespace). It identifies the owning run's boundary, takes the
nearest candidate and prefers primary on a tie. Zero-advance fallback runs
participate; glyph positions are not typographic run edges.
The ambiguous case costs at most one pass over runs. The query borrows
the line's existing storage and does not allocate a second index.

`Clusters.lean` models contiguous run endpoints, including zero advance, and
connects boundary agreement and bounded measurement error to the candidate
comparison. It also covers the reversed half-open interval. Core Text's visual
ordering, run ownership, outer-stop origin, shaping, floating-point error bound
and native measurements are assumptions outside the proof and are exercised by
native tests.

Stops inherit Core Text caret behavior for invisible or dropped control scalars;
their offsets at bidi boundaries may not describe a visible span. A stop interval
glued across opposite directions by a ZWJ can span multiple runs, so its returned
pair may not cover the whole interval.
