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
two positions, it inspects Core Text runs to identify the owning run's
boundary, taking the nearest candidate and preferring primary on a tie.
The ambiguous case costs at most one pass over runs. The query borrows
the line's existing storage and does not allocate a second index.

`Clusters.lean` covers the fixed-point comparison with a bounded measurement
error and the reversed half-open interval. Core Text shaping, floating-point
rounding and the native measurements remain outside that proof. Tests use
real single- and multi-letter RTL runs, spaces at both boundaries and a
decomposed accented character.
