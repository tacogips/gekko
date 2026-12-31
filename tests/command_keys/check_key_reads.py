#!/usr/bin/env python3
"""Require a reason for reading NSEvent's plain characters."""

import os
from pathlib import Path
import re
import sys

SELECTOR = "charactersIgnoringModifiers"
TOKEN = re.compile(
    r"""//[^\n]*|/\*|"(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*'|`[^`]*`|\w+|[^\s]"""
)
BLOCK = re.compile(r"/\*|\*/")
REASON = re.compile(r"//[ \t]*plain key:[ \t]*\S")


def unmarked_reads(source):
    comments, preceding, reads = set(), set(), []
    line = 1
    previous, offset = ("", 0), 0
    while match := TOKEN.search(source, offset):
        token = match[0]
        line += source.count("\n", offset, match.start())
        offset = match.end()
        if token == "/*":
            depth = 1
            while depth and (boundary := BLOCK.search(source, offset)):
                line += source.count("\n", offset, boundary.end())
                offset = boundary.end()
                depth += 1 if boundary[0] == "/*" else -1
            if depth:
                break
        elif token.startswith("//"):
            if REASON.match(token):
                comments.add(line)
                start = source.rfind("\n", 0, match.start()) + 1
                if not source[start:match.start()].strip():
                    preceding.add(line + 1)
        else:
            if token in (f'"{SELECTOR}"', f"`{SELECTOR}`"):
                reads.append(line)
            elif token == "(" and previous[0] == SELECTOR:
                reads.append(previous[1])
            previous = token, line
        line += token.count("\n")
    return sorted(set(reads) - comments - preceding)


def audit(root):
    count, problems = 0, []
    for folder, folders, files in os.walk(root):
        folders[:] = sorted(f for f in folders if not f.startswith(".") and f != "vendor")
        for name in sorted(files):
            if name.startswith(".") or not name.endswith(".odin") or name.endswith("_test.odin"):
                continue
            count += 1
            path = Path(folder, name)
            problems.extend(f"{path.relative_to(root)}:{line}" for line in unmarked_reads(path.read_text()))
    return count, problems


def main(root):
    count, problems = audit(root)
    if not count:
        print("no Odin sources found", file=sys.stderr)
        return 2
    if problems:
        for site in problems:
            print(f"{site}: charactersIgnoringModifiers requires // plain key: <reason>")
        return 1
    print(f"Command key source rule: checked {count} Odin files")
    return 0


if __name__ == "__main__":
    sys.exit(main(Path(sys.argv[1] if len(sys.argv) > 1 else ".")))
