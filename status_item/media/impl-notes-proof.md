# Proof and differential part: implementation notes

Status: written, **not compiled or run** (no `lean`, `odin` or `python` execution was available to this
worker). Everything below is unverified until the coordinator runs `status_item/check.py`.

## Files

* `Contract.lean`: appended section "Media" (existing theorems untouched). Descriptors `Desc`
  (w, h, raw binary64 bits, template, ptr, neg, len), `Txt` (len, nul, valid), `MRow`, `MSpec`;
  executable `absentD`, `memberOk/memberCost`, `completeB`, `pairCost/pairAccept`, `legacyCost`,
  `buttonCost`, `debitFold` (remaining-budget fold), `traverseOpt`, `revisionRemaining`, `textOk`,
  `txtOf`, `toR`, `rowMedia`, `structOk`, `mediaCosts`, `mediaSpecOk`.
* `Eval.lean`: decodes the `media` record, calls `mediaSpecOk`, `tryUpdate`, `attCode`, `updCode`.
* `oracle/main.odin`: `do_media` builds real specs (shared 9 MiB zero backing, independent slices,
  generated text) and calls `st.prepare_attach` (empty registry) and `st.prepare_update`
  (live slot, 3 queued events, overflow set, committed only when Ok).
* `check.py`: `REQUIRED_THEOREMS`, `media_cases` (appended last in `corpus_rows`), `check_oracle_coverage`.

## New theorems

absent_canonical, memberOk_iff, member_cost_packed, member_cost_bounded, complete_iff, pair_accept_eq,
pair_accept_iff, pair_one_sided_rejected(_sym), pair_present_facts, pair_cost_packed, pair_equal_points,
row_end_bounded, max_strip_pair_cost, max_menu_pair_cost, largest_member_is_8_mib,
button_conflict_rejected, debit_fold_eq, debit_fold_success_iff, debit_fold_remainder,
budget_late_row_rejected, traverse_invalid_rejected, traverse_map_some, revision_invalid_rejected,
revision_remainder_exact, revision_late_excess, exact_fill_accepted, exact_fill_plus_min_rejected,
twelve_rows_accepted, thirteen_rows_rejected, strip_four_rows_accepted, strip_five_rows_rejected,
text_accepts_iff, tooltip_inclusive_limit, tooltip_over_limit_rejected, label_bound_independent,
separator_with_images_rejected, media_failure_preserves_slot, media_failure_preserves_queue.

## Record and line format

`<id> media <grp> <title: len sel> <tip: len sel> <legacy D> <strip one D> <strip two D> <nsec>
(<nrows> (<kind> <id> <flags> <title: len sel> <one D> <two D>)*)*`

D = `w h scale_bits template ptr neg len`; text selector 0 ASCII, 1 valid two-byte suffix, 2 embedded
zero, 3 incomplete terminal sequence, 4 all two-byte scalars; row flags 1 enabled, 2 checked.

Output (both Lean and Odin): `<id> media grp=G ok=O att=A upd=U rev=R cnt=C ovf=V n=N ids=a,b,...`
Failure leaves `rev=1 cnt=3 ovf=1` and `n=0`; success gives `rev=2 cnt=0 ovf=0`.

The oracle rejects as an unsupported corpus line any descriptor with `neg=1` or nil data with a
positive length (not constructible from a real slice). Lean models them as invalid; the portable
guarded tests cover them. The shared corpus uses neither.

## Imports

No change: oracle keeps `core:fmt core:mem core:os core:strconv core:strings ../state`.

## Unverified

`.raven/raven lean prove status_item/Contract.lean`, `lean --run status_item/Eval.lean`, the oracle
build and run, and `python3 -B status_item/check.py` (corpus generation) were not run. Most likely
failure points to look at first: the `simp`-closed iff proofs (`complete_iff`, `absent_canonical`,
`memberOk_iff`, `text_accepts_iff`) and the `decide` evaluations of the budget theorems.
