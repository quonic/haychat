package testfont

// The smallest TrueType fonts that FreeType and fontconfig take, for tests of what the client does
// with the fonts of a system (client/systemfont, client/ui): each has the characters asked for,
// all but the space as the same box, as wide as asked for. No test then depends on which fonts are
// installed.

import "core:os"
import "core:slice"

UNITS_PER_EM :: 1000

// characters in rising order; those in narrow are only a sixth as wide as the others. In
// UNITS_PER_EM: advance, by which one test's fonts are told apart, ascent, from the top of a line
// to its baseline, and foot, how far below that the boxes end, all of them or only those in deep.
build :: proc(
	characters: []rune,
	advance: int,
	bold := false,
	allocator := context.allocator,
	narrow: []rune = nil,
	ascent := 800,
	foot := 0,
	deep: []rune = nil,
) -> []u8 {
	context.allocator = context.temp_allocator
	assert(slice.is_sorted(characters), "a font's characters go up")
	glyphs := len(characters) + 1 // Glyph 0 stands for what the font does not have.

	glyf, loca, hmtx: [dynamic]u8
	put32(&loca, 0)
	for glyph in 0 ..< glyphs {
		isNarrow := glyph > 0 && slice.contains(narrow, characters[glyph - 1])
		width := isNarrow ? advance / 6 : advance
		put16(&hmtx, width)
		put16(&hmtx, 100)
		if glyph > 0 && characters[glyph - 1] == ' ' {
			put32(&loca, len(glyf)) // HarfBuzz draws it for characters that are not to be seen.
			continue
		}
		isDeep := deep == nil || glyph > 0 && slice.contains(deep, characters[glyph - 1])
		foot := isDeep ? foot : 0
		put16(&glyf, 1) // One contour in this box:
		for bound in ([4]int{100, -foot, width - 100, 700}) {
			put16(&glyf, bound)
		}
		put16(&glyf, 3) // The last of its points
		put16(&glyf, 0) // No instructions
		for _ in 0 ..< 4 {
			append(&glyf, 1) // On the curve, both coordinates in two bytes
		}
		for step in ([4]int{100, 0, width - 200, 0}) {
			put16(&glyf, step)
		}
		for step in ([4]int{-foot, 700 + foot, 0, -700 - foot}) {
			put16(&glyf, step)
		}
		append(&glyf, 0, 0) // To a multiple of four
		put32(&loca, len(glyf))
	}

	head: [dynamic]u8
	put32(&head, 0x10000, 0x10000, 0, 0x5f0f3cf5)
	put16(&head, 0, UNITS_PER_EM)
	put32(&head, 0, 0, 0, 0) // Made and changed
	put16(&head, 100, -foot, advance - 100, 700)
	put16(&head, bold ? 1 : 0, 8, 2, 1, 0) // Style, smallest size, direction, long loca, format

	hhea: [dynamic]u8
	put32(&hhea, 0x10000)
	put16(&hhea, ascent, -200, 0, advance, 100, 100, advance - 100, 1, 0, 0, 0, 0, 0, 0, 0, glyphs)

	maxp: [dynamic]u8
	put32(&maxp, 0x10000)
	put16(&maxp, glyphs, 4, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0)

	os2: [dynamic]u8 // Where fontconfig reads the weight
	put16(&os2, 0, advance, bold ? 700 : 400, 5, 0)
	for _ in 0 ..< 26 {
		put16(&os2, 0) // Superscripts and so on, the design's class, blocks, the maker
	}
	put16(&os2, bold ? 0x20 : 0x40, 0, 0xffff, ascent, -200, 0, ascent, 200)

	cmap: [dynamic]u8
	put16(&cmap, 0, 1, 3, 10) // One table, for all of Unicode
	put32(&cmap, 12)
	put16(&cmap, 12, 0)
	put32(&cmap, 16 + 12 * len(characters), 0, len(characters))
	for character, index in characters {
		put32(&cmap, int(character), int(character), index + 1)
	}

	Table :: struct {
		tag:  string,
		data: []u8,
	}
	tables := [?]Table {
		{"OS/2", os2[:]},
		{"cmap", cmap[:]},
		{"glyf", glyf[:]},
		{"head", head[:]},
		{"hhea", hhea[:]},
		{"hmtx", hmtx[:]},
		{"loca", loca[:]},
		{"maxp", maxp[:]},
	}
	font := make([dynamic]u8, allocator)
	put32(&font, 0x10000)
	put16(&font, len(tables), 128, 3, len(tables) * 16 - 128)
	offset := 12 + 16 * len(tables)
	for table in tables {
		append(&font, table.tag)
		put32(&font, 0, offset, len(table.data)) // Nobody looks at the checksum.
		offset += (len(table.data) + 3) / 4 * 4
	}
	for table in tables {
		append(&font, ..table.data)
		for len(font) % 4 != 0 {
			append(&font, 0)
		}
	}
	return font[:]
}

// Writes such a font to a file.
write :: proc(
	path: string,
	characters: []rune,
	advance: int,
	bold := false,
	ascent := 800,
	foot := 0,
) {
	font := build(characters, advance, bold, context.temp_allocator, ascent = ascent, foot = foot)
	assert(os.write_entire_file(path, font) == nil, "expected the test's font written")
}

@(private = "file")
put16 :: proc(to: ^[dynamic]u8, values: ..int) {
	for value in values {
		append(to, u8(value >> 8), u8(value))
	}
}

@(private = "file")
put32 :: proc(to: ^[dynamic]u8, values: ..int) {
	for value in values {
		append(to, u8(value >> 24), u8(value >> 16), u8(value >> 8), u8(value))
	}
}
