#!/usr/bin/env python3
"""Makes client/bidi/tables.odin from the Unicode Character Database (#333).

    bidi-tables.py [FOLDER]
        FOLDER holds the database's files, by default /usr/share/unicode/ucd, where Fedora's
        package unicode-ucd puts them. In the dev image, which has the package:
        ./dev.sh shell dev/tools/bidi-tables.py

The table names the version of the files. client/bidi's tests read the same folder, compare the
table with it and run Unicode's tests of the algorithm. Needs the standard library only.
"""
import re
import sys
from pathlib import Path

CLASSES = "extracted/DerivedBidiClass.txt"
BRACKETS = "BidiBrackets.txt"
# The class names in the lines for characters that are not assigned yet are long ones.
SHORT_NAMES = {
    "Left_To_Right": "L",
    "Right_To_Left": "R",
    "Arabic_Letter": "AL",
    "European_Terminator": "ET",
    "Boundary_Neutral": "BN",
}
CHARACTERS = 0x110000
COLUMNS = 100


def read(folder, name):
    """The text of a file and the version that its first line names."""
    text = (folder / name).read_text(encoding="utf-8")
    version = re.match(r"# \w+-(\d+\.\d+\.\d+)\.txt\n", text)
    if version is None:
        sys.exit(f"{folder / name} does not begin with its name and version")
    return text, version[1]


def class_ranges(text):
    """Every range of characters of one class, but for those of L."""
    classes = ["L"] * CHARACTERS
    # First what holds for characters without a line of their own; later lines are for less.
    for first, last, name in re.findall(r"^# @missing: (\w+)\.\.(\w+); (\w+)", text, re.M):
        for char in range(int(first, 16), int(last, 16) + 1):
            classes[char] = SHORT_NAMES[name]
    for first, last, name in re.findall(r"^(\w+)(?:\.\.(\w+))?\s*; (\w+)", text, re.M):
        for char in range(int(first, 16), int(last or first, 16) + 1):
            classes[char] = name
    start = 0
    for char in range(1, CHARACTERS + 1):
        if char == CHARACTERS or classes[char] != classes[start]:
            if classes[start] != "L":
                yield f"{{{start:#x}, {char - 1:#x}, .{classes[start]}}},"
            start = char


def same_characters(text):
    """The characters that count as another one (canonical decompositions into one)."""
    same = {}
    for line in text.splitlines():
        fields = line.split(";")
        if re.fullmatch(r"\w+", fields[5]):
            same[int(fields[0], 16)] = int(fields[5], 16)
    return same


def brackets(text, same):
    """Every bracket, the closing one of its pair, and whether it opens the pair."""
    for char, other, kind in re.findall(r"^(\w+); (\w+); ([oc])", text, re.M):
        char, other = int(char, 16), int(other, 16)
        closing = other if kind == "o" else char
        opens = "true" if kind == "o" else "false"
        yield char, f"{{{char:#x}, {same.get(closing, closing):#x}, {opens}}},"


def table(name, element, rows):
    """The lines of one array, as many of its rows in each as fit."""
    yield f"{name} := [?]{element} {{"
    line = ""
    for row in rows:
        if line and 4 + len(line) + 1 + len(row) > COLUMNS:
            yield "\t" + line
            line = ""
        line += " " + row if line else row
    yield "\t" + line
    yield "}"


def main():
    folder = Path(sys.argv[1] if len(sys.argv) > 1 else "/usr/share/unicode/ucd")
    classes, version = read(folder, CLASSES)
    pairs, pairs_version = read(folder, BRACKETS)
    if version != pairs_version:
        sys.exit(f"{CLASSES} is of Unicode {version}, {BRACKETS} of {pairs_version}")
    same = same_characters((folder / "UnicodeData.txt").read_text(encoding="utf-8"))
    rows = [row for _, row in sorted(brackets(pairs, same))]
    lines = [
        "package bidi",
        "",
        f"// Made by dev/tools/bidi-tables.py from {CLASSES} and",
        f"// {BRACKETS} of the Unicode Character Database; not to be changed by hand.",
        "",
        "// The version of these files. Every version of Unicode has new characters in them.",
        f'UNICODE_VERSION :: "{version}"',
        "",
        "// The characters of every class but L, which all others have.",
        "@(private, rodata)",
        *table("CLASS_RANGES", "ClassRange", class_ranges(classes)),
        "",
        "// By their characters",
        "@(private, rodata)",
        *table("BRACKETS", "Bracket", rows),
    ]
    output = Path(__file__).resolve().parents[2] / "client/bidi/tables.odin"
    output.write_text("\n".join(lines) + "\n", encoding="utf-8")
    print(f"{output}: Unicode {version}, {len(lines)} lines")


main()
