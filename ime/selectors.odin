package gekko_ime

// AppKit command selector names and Command-key shortcuts as portable editing
// commands. No platform import: hosts with their own storage use the same table.

Edit_Op :: enum u8 {
	None,
	Left, Right, Word_Left, Word_Right, Up, Down,
	Line_Start, Line_End, Paragraph_Start, Paragraph_End, Document_Start, Document_End,
	Delete_Backward, Delete_Forward, Delete_Word_Backward, Delete_Word_Forward,
	Delete_To_Line_Start, Delete_To_Line_End, Delete_To_Paragraph_Start, Delete_To_Paragraph_End,
	Newline, Tab, Backtab, Cancel,
	Select_All, Copy, Cut, Paste, Undo, Redo,
}

Edit_Command :: struct {
	op:     Edit_Op,
	extend: bool,
}

@(private = "file")
Selector_Row :: struct {
	name:       string, // without the trailing colon
	op:         Edit_Op,
	extendable: bool, // also accepts <name>AndModifySelection:
}

@(private = "file", rodata)
SELECTORS := [?]Selector_Row {
	{"moveLeft", .Left, true},
	{"moveBackward", .Left, true},
	{"moveRight", .Right, true},
	{"moveForward", .Right, true},
	{"moveWordLeft", .Word_Left, true},
	{"moveWordBackward", .Word_Left, true},
	{"moveWordRight", .Word_Right, true},
	{"moveWordForward", .Word_Right, true},
	{"moveUp", .Up, true},
	{"moveDown", .Down, true},
	{"moveToBeginningOfLine", .Line_Start, true},
	{"moveToLeftEndOfLine", .Line_Start, true},
	{"moveToEndOfLine", .Line_End, true},
	{"moveToRightEndOfLine", .Line_End, true},
	{"moveToBeginningOfParagraph", .Paragraph_Start, true},
	{"moveToEndOfParagraph", .Paragraph_End, true},
	{"moveToBeginningOfDocument", .Document_Start, true},
	{"moveToEndOfDocument", .Document_End, true},
	{"deleteBackward", .Delete_Backward, false},
	{"deleteBackwardByDecomposingPreviousCharacter", .Delete_Backward, false},
	{"deleteForward", .Delete_Forward, false},
	{"deleteWordBackward", .Delete_Word_Backward, false},
	{"deleteWordForward", .Delete_Word_Forward, false},
	{"deleteToBeginningOfLine", .Delete_To_Line_Start, false},
	{"deleteToEndOfLine", .Delete_To_Line_End, false},
	{"deleteToBeginningOfParagraph", .Delete_To_Paragraph_Start, false},
	{"deleteToEndOfParagraph", .Delete_To_Paragraph_End, false},
	{"insertNewline", .Newline, false},
	{"insertLineBreak", .Newline, false},
	{"insertNewlineIgnoringFieldEditor", .Newline, false},
	{"insertTab", .Tab, false},
	{"insertTabIgnoringFieldEditor", .Tab, false},
	{"insertBacktab", .Backtab, false},
	{"cancelOperation", .Cancel, false},
	{"selectAll", .Select_All, false},
	{"copy", .Copy, false},
	{"cut", .Cut, false},
	{"paste", .Paste, false},
	{"undo", .Undo, false},
	{"redo", .Redo, false},
}

// Exact, case-sensitive selector name, including the trailing colon.
edit_command :: proc(selector: string) -> (Edit_Command, bool) {
	n := len(selector)
	if n < 2 || selector[n - 1] != ':' {
		return {}, false
	}
	name := selector[:n - 1]
	switch name {
	case "moveParagraphBackwardAndModifySelection":
		return {.Paragraph_Start, true}, true
	case "moveParagraphForwardAndModifySelection":
		return {.Paragraph_End, true}, true
	}
	EXTEND :: "AndModifySelection"
	extend := false
	if len(name) > len(EXTEND) && name[len(name) - len(EXTEND):] == EXTEND {
		name = name[:len(name) - len(EXTEND)]
		extend = true
	}
	for row in SELECTORS {
		if row.name == name {
			if extend && !row.extendable {
				return {}, false
			}
			return {row.op, extend}, true
		}
	}
	return {}, false
}

// chars is the character of command_key. Command must be held; Option or Control gives false.
edit_shortcut :: proc(chars: string, shift, option, control: bool) -> (Edit_Command, bool) {
	if option || control || len(chars) != 1 {
		return {}, false
	}
	c := chars[0]
	if c >= 'A' && c <= 'Z' {
		c += 'a' - 'A'
	}
	if c == 'z' {
		return {.Redo if shift else .Undo, false}, true
	}
	if shift {
		return {}, false
	}
	switch c {
	case 'c':
		return {.Copy, false}, true
	case 'x':
		return {.Cut, false}, true
	case 'v':
		return {.Paste, false}, true
	case 'a':
		return {.Select_All, false}, true
	}
	return {}, false
}
