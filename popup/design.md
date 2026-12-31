# Popup list paging notes

`popup.Move` includes `Page_Up` and `Page_Down` in addition to `Up`, `Down`, `Home`, and `End`.

## Semantics

- The page step is the number of full rows that fit in the padded interior height (`floor((box.h - 2 * pad) / row_height)` with the package's `EPS` tolerance), clamped to `[1, max(count, 1)]`. Non-positive or non-finite geometry falls back to a step of `1`.
- `Page_Down` and `Page_Up` clamp at the last and first enabled rows respectively; unlike `Up` and `Down`, page moves never wrap even when `List_Spec.wrap` is true.
- When the target index is disabled, `Page_Down` scans forward to the next enabled row (bounded by the last enabled row) and `Page_Up` scans backward to the previous enabled row (bounded by the first enabled row).
- With no cursor (`cursor < 0`), `Page_Down` selects the first enabled row and `Page_Up` selects the last enabled row. An out-of-range cursor (`>= count`) moves to the last enabled row.
- When the cursor steps by a page, `scroll` advances by `±page * row_height` before applying the visibility clamp so the visible viewport shifts by a page while still keeping the resulting cursor row fully inside `[scroll, scroll + interior]` and `scroll` within `[0, list_limit]`.
