Target macOS Metal only. Keep the scene logic pure. The native Metal renderer is owned separately in metal/.
Target ui. Build the original Odin GPUI-style scene and input layer for macOS clients. Include paint-ordered rectangles, nested clips, hit testing, pointer capture, cancellation and focus with stable IDs. Preserve inclusive finite bounds for Bukko overlays. Document ownership and test transitions. Design a Quint model and replay in Odin using pinned vendor/raven sources. No Rust source copying. Use only Odin builtins/core and system frameworks for this slice. Work in the current checkout only. Write only inside target and Raven home for generated artifacts. No git writes or publishing. Use Odin dev-2026-12. Escalate problems to coordinator.
Read design.md and implementation.md. Port contract tests and add boundary and differential tests in the target. Run them and fix failures. Record evidence in tests.md.

Read AGENTS.md. Odin dev-2026-12 is confirmed by coordinator. Implement even if shell checks are unavailable. Use vendor/raven/replay/main.odin and ui/design.md including coordinator scope.

Check gaps noted in ui/review.md especially reentrant saturation and allocation failure after a successful begin_frame. Preserve existing test results and label new unverified work separately.
