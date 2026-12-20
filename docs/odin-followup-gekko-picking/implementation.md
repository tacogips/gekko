# Picking implementation

Added a native self-crossing regression using four vertices whose nonadjacent segments intersect in their interiors. It checks the earlier segment, midpoint parameter and point, zero squared distance, and zero-radius hit. Existing coverage and production code remain intact.

The focused fixture passed in debug and speed modes; logs are `.raven/picking-self-crossing/focused-debug.log` and `.raven/picking-self-crossing/focused-speed.log`. The full verifier was interrupted in the exhaustive debug test after 20 tests; one test remained, and the speed suite did not run. Its complete log is `.raven/picking-self-crossing/verify.log`. The wrapper exited 1 because zsh reserves `status`; the verifier exit status was not captured. The debug wrapper itself exited 1 after the successful test because zsh reserves the variable `status`.
