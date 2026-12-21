package main

// Negative control for the production surface: a consumer that names a private test hook. It
// compiles only when the package is built with -define:FILE_SHEET_TEST_HOOKS=true, so
// tests/file_sheet/check.py requires `odin check` to succeed with the define and to fail
// without it.

import fs "../../../dialogs/file_sheet"

main :: proc() {
	fs.test_install(fs.test_production())
}
