package alpha

import "dep"

NOTE := #load("note.txt", string)

sum :: proc(a, b: int) -> int {return a + b + dep.ZERO}
