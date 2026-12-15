# Quint model and replay: media extension (unverified)

Nothing here was run: `quint`, `odin` and `python` were not available to the author.

* `lifecycle.qnt`: spec kinds 7 (valid strip, rows 1 enabled and 2 disabled), 8 (same routes, invalid second row pair, rejected), 9 (valid changed pair, ids 1 and 2 enabled), 10 (thirteen maximal menu pairs, over budget, rejected). `specOk` is false for 3, 8 and 10. Random attach, update and prepfail draw kinds 0..10. New directed `media` with `mediaDone` (pc 53).
* Media script: attach 7, capture, send row 0 (queued id 1), send row 1 (disabled, 14), update 8 and 10 (2), prepfail 9 (8), poll (id 1), poll (Empty); captured-token send, 31 current sends and one overflow send (33 sends, 32 accepted then 15); the same three failures with a full queue and sticky overflow; update 9 commits; captured send stale (11); poll Empty; take false; send row 1 (id 2) and poll; update kind 4; detach. 9 + 33 + 3 + 8 = 53.
* `replay/main.odin`: kinds 7 to 9 are real backed pairs from small asymmetric per-step buffers in `Spec_Store`; kind 8 breaks the second scale of the second row pair; kind 10 uses 13 rows whose pairs alias one 1 MiB heap buffer (1,310,720 bytes each, 17,039,360 total, over 16 MiB by production `validate_spec`). Poll and dbegin compare the event handle and revision with the live generation (result 98 on mismatch). A `KINDS` line prints per-op spec kind counts.
* `check.py` (narrow edits): `DIRECTED` media entry, `expected_sequences()["media"]`, and a random-trace requirement that attach, update and prepfail each used kinds 7..10 (parsed from `KINDS`).
* No import changes are needed (the replay imports are unchanged).
