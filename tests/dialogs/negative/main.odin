package main

// Negative control for the production surface: a consumer that names a private test hook.
// It compiles only when the package is built with -define:DIALOGS_TEST_HOOKS=true, so
// tests/dialogs/check.py requires `odin check` to succeed with the define and to fail
// without it.

import dlg "../../../dialogs"

main :: proc() {
	dlg.test_arm(.None)
}
