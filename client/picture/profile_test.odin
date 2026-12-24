package picture

// Colour profiles (#302). Those in testdata are of the kinds that pictures come with, made by the
// programs that make them: a screen's and a camera's of a calibration tool, Display P3 and sRGB
// (testdata/make-profiles.sh). NAME.clean.icc is what has to be left of NAME.icc, put together by
// testdata/make.py. That colours stay the same is what dev/tools/picture-profile-check.py finds out
// with another program. Odd and broken profiles are built here.

import "core:bytes"
import "core:compress/deflate"
import "core:fmt"
import "core:hash"
import "core:math/bits"
import "core:math/rand"
import "core:slice"
import "core:testing"

// The profile that needs no cleaning, for the tests of the four formats.
@(private)
CLEAN_PROFILE: []u8 = #load("testdata/srgb.clean.icc")

@(private = "file")
ProfileFixture :: struct {
	name:  string,
	file:  []u8,
	clean: []u8,
	names: bool, // it names a device, with the word SECRET
}

@(private = "file")
PROFILES := [?]ProfileFixture {
	{"screen", #load("testdata/screen.icc"), #load("testdata/screen.clean.icc"), true},
	// The same with the calibration's curves and the readings.
	{"monitor", #load("testdata/monitor.icc"), #load("testdata/monitor.clean.icc"), true},
	{"camera", #load("testdata/camera.icc"), #load("testdata/camera.clean.icc"), true},
	{"display-p3", #load("testdata/display-p3.icc"), #load("testdata/display-p3.clean.icc"), false},
	{"srgb", #load("testdata/srgb.icc"), CLEAN_PROFILE, false},
}

// ── In the four formats ──────────────────────────────────────────

// A JPEG segment for one part of a profile.
@(private = "file")
jpegProfile :: proc(number, count: u8, part: []u8) -> []u8 {
	return segment(0xE2, join(text(JPEG_PROFILE_NAME), {number, count}, part))
}

@(private)
gifRuns :: proc(data: []u8, runLength := 255) -> []u8 {
	out := make([dynamic]u8, context.temp_allocator)
	for rest := data; len(rest) > 0; {
		count := min(runLength, len(rest))
		append(&out, u8(count))
		append(&out, ..rest[:count])
		rest = rest[count:]
	}
	append(&out, 0)
	return out[:]
}

@(private = "file")
zlibStored :: proc(data: []u8) -> []u8 {
	out := make([dynamic]u8, context.temp_allocator)
	appendZlibStored(&out, data)
	return out[:]
}

@(private = "file")
pngProfile :: proc(name: string, compressed: []u8) -> []u8 {
	return chunk("iCCP", join(text(name), {0, 0}, compressed))
}

// A picture with this profile and nothing else to remove.
@(private = "file")
pictureWithProfile :: proc(format: Format, profile: []u8) -> []u8 {
	switch format {
	case .None:
	case .JPEG:
		// Several parts, with another segment between them.
		PART :: 3000
		out := make([dynamic]u8, context.temp_allocator)
		count := max(1, (len(profile) + PART - 1) / PART)
		for index in 0 ..< count {
			part := profile[index * PART:min((index + 1) * PART, len(profile))]
			append(&out, ..jpegProfile(u8(index + 1), u8(count), part))
			append(&out, ..segment(0xDD, {0, 1}))
		}
		return jpegWith(out[:])
	case .PNG:
		return pngWith(pngProfile(PROFILE_NAME, zlibStored(profile)))
	case .GIF:
		return gifWith(text("\x21\xFF\x0BICCRGBG1012"), gifRuns(profile))
	case .WebP:
		still := webpChunk("VP8 ", text("picture"))
		return webpWith(webpExtended(0x20), webpChunk("ICCP", profile), still)
	}
	panic("no format")
}

@(private = "file")
FORMATS := [?]Format{.JPEG, .PNG, .GIF, .WebP}

@(private = "file")
hasSecret :: proc(data: []u8) -> bool {
	wide := []u8{0, 'S', 0, 'E', 0, 'C', 0, 'R', 0, 'E', 0, 'T'}
	return bytes.contains(data, text("SECRET")) || bytes.contains(data, wide)
}

@(test)
testProfilesInEveryFormat :: proc(t: ^testing.T) {
	for profile in PROFILES {
		assert(
			hasSecret(profile.file) == profile.names && !hasSecret(profile.clean),
			fmt.tprintf("expected %s to name a device only before", profile.name),
		)
		for format in FORMATS {
			what := fmt.tprintf("%s in a %v", profile.name, format)
			clean := pictureWithProfile(format, profile.clean)
			expectClean(pictureWithProfile(format, profile.file), clean, {.Profile}, what)
			expectClean(clean, clean, {}, what)
		}
		free_all(context.temp_allocator)
	}
	_ = t
}

// What did not change is read from the file, not kept in memory: the camera's profile has 21 KB of
// numbers after 3 KB of texts.
@(test)
testPlanKeepsOnlyWhatChanged :: proc(t: ^testing.T) {
	camera := PROFILES[2]
	for format in ([?]Format{.JPEG, .GIF, .WebP}) {
		file := pictureWithProfile(format, camera.file)
		plan, error := planClean(sourceFromBytes(&file))
		defer CleanPlan_deinit(&plan)
		assert(
			error == .None && len(plan.inserted) < 3200 && len(plan.pieces) < 40,
			fmt.tprintf(
				"%v: got %v with %d new bytes in %d pieces",
				format,
				error,
				len(plan.inserted),
				len(plan.pieces),
			),
		)
	}
	_ = t
}

// The parts may come in any order and with others between them, and they stay where they are.
@(test)
testProfilesSplitInJPEGs :: proc(t: ^testing.T) {
	screen := PROFILES[0]
	split :: proc(profile: []u8, order: []u8, count: u8) -> []u8 {
		parts := [][]u8{profile[:10], profile[10:200], profile[200:200], profile[200:]}
		out := make([dynamic]u8, context.temp_allocator)
		for number in order {
			append(&out, ..jpegProfile(number, count, parts[number - 1]))
			append(&out, ..segment(0xDB, {number}))
		}
		return jpegWith(out[:])
	}
	for order in ([][]u8{{1, 2, 3, 4}, {4, 3, 2, 1}, {3, 1, 4, 2}}) {
		file, clean := split(screen.file, order, 4), split(screen.clean, order, 4)
		expectClean(file, clean, {.Profile}, fmt.tprintf("the parts %v", order))
	}
	expectError(split(screen.file, {1, 2, 4}, 4), .Damaged, "a missing part")
	expectError(split(screen.file, {1, 2, 3, 4}, 5), .Damaged, "a missing last part")
	expectError(split(screen.file, {1, 2, 3, 3, 4}, 4), .Damaged, "a part that is there twice")
	expectError(split(screen.file, {1, 2, 2, 4}, 4), .Damaged, "a part twice and one missing")
	expectError(split(screen.file, {1, 2, 3, 4}, 3), .Damaged, "a part more than there are")
	expectError(split(screen.file, {1, 2, 3, 4}, 0), .Damaged, "no parts")
	whole := jpegProfile(1, 1, screen.file)
	expectError(jpegWith(whole, whole), .Damaged, "two profiles")
	expectError(jpegWith(jpegProfile(0, 1, screen.file)), .Damaged, "part 0")
	expectError(
		jpegWith(jpegProfile(1, 2, screen.file[:99]), jpegProfile(2, 3, screen.file[99:])),
		.Damaged,
		"parts that disagree about their number",
	)
	for numbers in ([][]u8{nil, {1}}) {
		short := segment(0xE2, join(text(JPEG_PROFILE_NAME), numbers))
		expectError(jpegWith(short), .Damaged, "a part without its numbers")
		expectError(jpegWith(whole, short), .Damaged, "a second one without its numbers")
	}
	// Programs read the profile before the first scan. What comes later goes, whatever it is.
	early := jpegProfile(1, 1, screen.clean)
	short := segment(0xE2, text(JPEG_PROFILE_NAME))
	for late in ([][]u8{whole, early, jpegProfile(2, 3, text("SECRET")), short}) {
		for first in ([][]u8{nil, early}) {
			expectClean(
				join(JPEG_START, first, JPEG_FRAME, JPEG_SCAN, late, JPEG_SCAN, JPEG_END),
				join(JPEG_START, first, JPEG_FRAME, JPEG_SCAN, JPEG_SCAN, JPEG_END),
				{.Profile},
				"a profile after a scan",
			)
		}
	}
	expectError(
		join(
			JPEG_START, jpegProfile(1, 2, screen.file[:99]), JPEG_FRAME, JPEG_SCAN,
			jpegProfile(2, 2, screen.file[99:]), JPEG_SCAN, JPEG_END,
		),
		.Damaged,
		"a profile of which a part comes after a scan",
	)
	// As many as there can be: 2 bytes for each, the rest in the last one.
	out := make([dynamic]u8, context.temp_allocator)
	expected := make([dynamic]u8, context.temp_allocator)
	for index in 0 ..< 255 {
		start, end := index * 2, index == 254 ? len(screen.file) : index * 2 + 2
		append(&out, ..jpegProfile(u8(index + 1), 255, screen.file[start:end]))
		append(&expected, ..jpegProfile(u8(index + 1), 255, screen.clean[start:end]))
	}
	expectClean(jpegWith(out[:]), jpegWith(expected[:]), {.Profile}, "255 parts")
	_ = t
}

@(test)
testProfilesInPNGs :: proc(t: ^testing.T) {
	screen := PROFILES[0]
	compressed := zlibStored(screen.clean)
	clean := pngWith(pngProfile(PROFILE_NAME, compressed))
	// The name is for people, so it goes; the profile needs no cleaning in these.
	long := string(bytes.repeat(text("S"), 79, context.temp_allocator))
	for name in ([]string{"SECRET", "i", "icc ", long}) {
		expectClean(pngWith(pngProfile(name, compressed)), clean, {.Profile}, name)
	}
	expectClean(
		pngWith(pngProfile(PROFILE_NAME, join(compressed, text("SECRET")))),
		clean,
		{.Profile},
		"bytes after the compressed ones",
	)
	for c in ([]struct {
			what:  string,
			chunk: []u8,
			error: CleanError,
		} {
			{"no name", pngProfile("", compressed), .Damaged},
			{
				"a name of 80 letters",
				pngProfile(fmt.tprint(long, "S", sep = ""), compressed),
				.Damaged,
			},
			{"nothing", chunk("iCCP", nil), .Damaged},
			{"only a name", chunk("iCCP", text("icc")), .Damaged},
			{"a name and its end", chunk("iCCP", text("icc\x00")), .Damaged},
			{"no compressed bytes", pngProfile("icc", nil), .Damaged},
			{
				"another compression",
				chunk("iCCP", join(text("icc\x00\x01"), compressed)),
				.Damaged,
			},
			{"compressed bytes cut short", pngProfile("icc", compressed[:400]), .Damaged},
			{"no profile", pngProfile("icc", zlibStored(nil)), .Damaged},
		}) {
		expectError(pngWith(c.chunk), c.error, c.what)
	}
	// Programs leave out a chunk with a wrong checksum. With a right one colours would change.
	wrong := pngProfile("SECRET", compressed)
	wrong[len(wrong) - 1] ~= 1
	expectError(pngWith(wrong), .Damaged, "a wrong checksum")
	expectError(
		pngWith(pngProfile("icc", compressed), pngProfile("icc", compressed)),
		.Unsupported,
		"two profiles",
	)
	_ = t
}

@(test)
testProfilesInGIFsAndWebPs :: proc(t: ^testing.T) {
	screen := PROFILES[0]
	name := text("\x21\xFF\x0BICCRGBG1012")
	for runLength in ([]int{1, 7, 254, 255}) {
		expectClean(
			gifWith(name, gifRuns(screen.file, runLength)),
			gifWith(name, gifRuns(screen.clean, runLength)),
			{.Profile},
			fmt.tprintf("runs of %d bytes", runLength),
		)
	}
	twice := join(name, gifRuns(screen.file), name, gifRuns(screen.file))
	expectError(gifWith(twice), .Unsupported, "two profiles in a GIF")
	expectError(gifWith(name, {0}), .Damaged, "an empty profile in a GIF")

	still := webpChunk("VP8 ", text("picture"))
	chunks := webpChunk("ICCP", screen.file)
	expectError(
		webpWith(webpExtended(0x20), chunks, chunks, still),
		.Unsupported,
		"two profiles in a WebP",
	)
	expectError(
		webpWith(webpExtended(0x20), webpChunk("ICCP", nil), still),
		.Damaged,
		"an empty profile in a WebP",
	)
	// A byte more than an even number, and its padding.
	expectClean(
		webpWith(webpExtended(0x20), webpChunk("ICCP", join(screen.file, {'S'})), still),
		webpWith(webpExtended(0x20), webpChunk("ICCP", join(screen.clean, {0})), still),
		{.Profile},
		"a profile of odd length",
	)
	_ = t
}

// Another program may write to the file while its details are looked for. The profile is larger
// than the reader's window, so its parts are read twice, and the second time they can be others:
// that must end in an error or a plan, never outside of the profile. (What an upload does with a
// file that changed is the transfer worker's matter.)
@(test)
testFilesThatChangeMeanwhile :: proc(t: ^testing.T) {
	ChangingFile :: struct {
		before, after: []u8,
		reads:         int, // left with before
	}
	readAt :: proc(data: rawptr, buffer: []u8, offset: u64) -> bool {
		file := (^ChangingFile)(data)
		copy(buffer, (file.reads > 0 ? file.before : file.after)[offset:])
		file.reads -= 1
		return true
	}
	other :: proc(value: u8, change: int) -> u8 {
		return [3]u8{value - 1, value + 1, 0}[change % 3]
	}
	curve := join(text("curv"), {0, 0, 0, 0, 0, 1, 0x86, 0xA0}, numbers(200_000))
	profile := makeProfile({{"desc", text("desc\x00\x00\x00\x00SECRET")}, {"rTRC", curve}})
	PART :: 10
	for format in ([?]Format{.JPEG, .GIF}) {
		file := pictureWithProfile(format, profile)
		if format == .GIF {
			// Short runs, so that others in their place hold more than the profile has.
			file = gifWith(text("\x21\xFF\x0BICCRGBG1012"), gifRuns(profile, PART))
		}
		// Of a GIF each run's length, of a JPEG each segment's number or the last byte of its
		// length: one less, one more, and none.
		for change in 0 ..< 6 {
			after := bytes.clone(file, context.temp_allocator)
			if format == .GIF {
				for at := 33; after[at] == PART; at += PART + 1 {
					after[at] = other(after[at], change)
				}
			} else {
				for at := 2; after[at + 1] != 0xC0; at += 2 + int(bigU16(file[at + 2:])) {
					if after[at + 1] == JPEG_CODE_APP2 {
						spot := at + (change < 3 ? 3 : 4 + len(JPEG_PROFILE_NAME))
						after[spot] = other(after[spot], change)
					}
				}
			}
			ends: bit_set[CleanError]
			for reads in 1 ..= 12 {
				changing := ChangingFile{file, after, reads}
				source := Source{size = u64(len(file)), data = &changing, readAt = readAt}
				plan, error := planClean(source)
				defer CleanPlan_deinit(&plan)
				ends += {error}
			}
			// The last ones are done before the file changes.
			assert(
				ends == {.None, .Damaged},
				fmt.tprintf("%v, change %d: got %v", format, change, ends),
			)
		}
	}
	_ = t
}

// ── The profile itself ───────────────────────────────────────────

// In the data of these tests this byte stands for what no colour is computed from: a clean profile
// has a zero in its place.
@(private = "file")
JUNK :: 0xEE

@(private = "file")
junk :: proc(count: int) -> []u8 {
	return bytes.repeat({JUNK}, count, context.temp_allocator)
}

// Numbers that differ from each other and from JUNK.
@(private = "file")
numbers :: proc(count: int) -> []u8 {
	out := make([]u8, count, context.temp_allocator)
	for &value, index in out {
		value = u8(1 + index % 200)
	}
	return out
}

@(private = "file")
zeros :: proc(count: int) -> []u8 {
	return make([]u8, count, context.temp_allocator)
}

@(private = "file")
withoutJunk :: proc(data: []u8) -> []u8 {
	out, _ := bytes.replace_all(data, {JUNK}, {0}, context.temp_allocator)
	return out
}

@(private = "file")
TestTag :: struct {
	name: string,
	data: []u8,
}

// What a header must have: the kind of device, the colour spaces, the signature, the way of
// converting and D50.
@(private = "file")
HEADER_KIND :: 12
@(private = "file")
HEADER_WAY :: 64
@(private = "file")
HEADER_LIGHT :: 68
@(private = "file")
D50 := [12]u8{0, 0, 0xF6, 0xD6, 0, 1, 0, 0, 0, 0, 0xD3, 0x2D}

// A profile that is junk wherever it may be. The tags' data follow the list, two bytes of junk
// between them.
@(private = "file")
makeProfile :: proc(tags: []TestTag, version: u8 = 2) -> []u8 {
	list := make([dynamic]u8, context.temp_allocator)
	data := make([dynamic]u8, context.temp_allocator)
	start := 132 + 12 * len(tags)
	count: [4]u8
	putBigU32(count[:], u32(len(tags)))
	append(&list, ..count[:])
	for tag in tags {
		append(&data, JUNK, JUNK)
		entry: [12]u8
		copy(entry[:], tag.name)
		putBigU32(entry[4:], u32(start + len(data)))
		putBigU32(entry[8:], u32(len(tag.data)))
		append(&list, ..entry[:])
		append(&data, ..tag.data)
	}
	header := junk(128)
	putBigU32(header, u32(start + len(data)))
	header[8] = version
	copy(header[HEADER_KIND:], "mntrRGB XYZ ")
	copy(header[36:], "acsp")
	copy(header[HEADER_WAY:], []u8{0, 0, 0, 2})
	copy(header[HEADER_LIGHT:], D50[:])
	return join(header, list[:], data[:])
}

@(private = "file")
cleanedProfile :: proc(profile: []u8) -> (out: []u8, error: CleanError) {
	out = make([]u8, len(profile), context.temp_allocator)
	error = cleanProfile(profile, out)
	if error == .None {
		again := make([]u8, len(profile), context.temp_allocator)
		assert(
			cleanProfile(out, again) == .None && bytes.equal(out, again),
			"expected cleaning a clean profile to change nothing",
		)
	}
	return out, error
}

// Where the data of a profile's tag are.
@(private = "file")
tagData :: proc(profile: []u8, index: int) -> []u8 {
	entry := profile[132 + 12 * index:]
	return profile[int(bigU32(entry[4:])):][:int(bigU32(entry[8:]))]
}

@(private = "file")
changedAt :: proc(profile: []u8, at: int, value: ..u8) -> []u8 {
	changed := bytes.clone(profile, context.temp_allocator)
	copy(changed[at:], value)
	return changed
}

@(private = "file")
expectProfileError :: proc(profile: []u8, expected: CleanError, what: string) {
	_, error := cleanedProfile(profile)
	assert(error == expected, fmt.tprintf("expected %v for %s, got %v", expected, what, error))
}

// Of a header there stay the version, the kind of device, the colour spaces and the way of
// converting. The rest is the same in every profile, whatever was there.
@(test)
testProfileHeader :: proc(t: ^testing.T) {
	profile := makeProfile({})
	out, error := cleanedProfile(profile)
	assert(error == .None, fmt.tprintf("expected a profile without tags, got %v", error))
	expected := zeros(len(profile))
	for part in ([][2]int{{0, 4}, {8, 10}, {12, 24}, {36, 40}, {64, 80}}) {
		copy(expected[part[0]:part[1]], profile[part[0]:])
	}
	copy(expected[24:], []u8{0x07, 0xD0, 0, 6, 0, 1, 0, 0, 0, 0, 0, 0})
	assert(
		bytes.equal(out, expected) && len(out) == 132,
		fmt.tprintf("unexpected header: got\n%x\nexpected\n%x", out, expected),
	)

	// The words that may stand there, and none that somebody made up.
	for c in ([]struct {
			at:    int,
			words: []string,
		} {
			{HEADER_KIND, {"mntr", "scnr", "prtr", "spac"}},
			{HEADER_KIND + 4, {"RGB ", "GRAY", "CMYK", "Lab "}},
			{HEADER_KIND + 8, {"XYZ ", "Lab "}},
		}) {
		for word in c.words {
			changed := changedAt(profile, c.at, ..text(word))
			out, error = cleanedProfile(changed)
			assert(
				error == .None && string(out[c.at:][:4]) == word,
				fmt.tprintf("expected %q to stay, got %v and %q", word, error, out[c.at:][:4]),
			)
		}
		for word in ([]string{"SECR", "link", "abst", "nmcl", "rgb ", "\x00\x00\x00\x00"}) {
			expectProfileError(changedAt(profile, c.at, ..text(word)), .Unsupported, word)
		}
	}
	for way in 0 ..< u8(4) {
		out, error = cleanedProfile(changedAt(profile, HEADER_WAY, 0, 0, 0, way))
		assert(
			error == .None && bigU32(out[HEADER_WAY:]) == u32(way),
			fmt.tprintf("expected way %d to stay, got %v", way, error),
		)
	}
	expectProfileError(changedAt(profile, HEADER_WAY, 0, 0, 0, 4), .Damaged, "a fifth way")
	expectProfileError(changedAt(profile, HEADER_WAY, 0, 0, 1, 0), .Damaged, "way 256")
	expectProfileError(changedAt(profile, HEADER_WAY, 0xEE), .Damaged, "a very large way")

	// D50 as other programs round it becomes the one that all have.
	for index in 0 ..< 3 {
		at := HEADER_LIGHT + 4 * index
		value := bigU32(D50[4 * index:])
		for c in ([]struct {
				value: u32,
				error: CleanError,
			} {
				{value - 0x100, .None},
				{value - 1, .None},
				{value + 0x100, .None},
				{value - 0x101, .Unsupported},
				{value + 0x101, .Unsupported},
				{0, .Unsupported},
				{0xFFFFFFFF, .Unsupported},
			}) {
			changed := bytes.clone(profile, context.temp_allocator)
			putBigU32(changed[at:], c.value)
			out, error = cleanedProfile(changed)
			assert(
				error == c.error &&
				(error != .None || bytes.equal(out[HEADER_LIGHT:][:12], D50[:])),
				fmt.tprintf("light %x at %d: got %v, %x", c.value, at, error, out[68:80]),
			)
		}
	}
	_ = t
}

// Every kind of data that colours are computed from: each number stays, and nothing else does. Cut
// anywhere before its last number, a tag is damaged.
@(test)
testProfileNumbers :: proc(t: ^testing.T) {
	J4 := junk(4)
	curve2 := join(text("curv"), J4, {0, 0, 0, 2}, numbers(4))
	curve3 := join(text("curv"), J4, {0, 0, 0, 3}, numbers(6))
	gamma := join(text("para"), J4, {0, 0}, junk(2), numbers(4))
	noCurve := join(text("curv"), J4, {0, 0, 0, 0})
	padded := join(curve3, junk(2))
	Case :: struct {
		name, what: string,
		data:       []u8,
		needed:     int, // the bytes up to the last number
	}
	cases := make([dynamic]Case, context.temp_allocator)
	add :: proc(cases: ^[dynamic]Case, name, what: string, parts: ..[]u8) {
		data := join(..parts)
		append(cases, Case{name, what, join(data, junk(3)), len(data)})
	}
	add(&cases, "rXYZ", "a colour", text("XYZ "), J4, numbers(12))
	add(&cases, "chad", "a matrix", text("sf32"), J4, numbers(36))
	add(&cases, "cicp", "the numbers of a video's colours", text("cicp"), J4, numbers(4))
	add(&cases, "rTRC", "a curve", curve3)
	add(&cases, "kTRC", "a curve without points", noCurve)
	for count, formula in ([?]int{1, 3, 4, 5, 7}) {
		what := fmt.tprintf("formula %d", formula)
		add(&cases, "gTRC", what, text("para"), J4, {0, u8(formula)}, junk(2), numbers(4 * count))
	}
	add(
		&cases,
		"A2B0",
		"a table with 8 bits",
		text("mft1"), J4, {3, 2, 4}, junk(1), numbers(36),
		numbers(3 * 256), numbers(4 * 4 * 4 * 2), numbers(2 * 256),
	)
	add(
		&cases,
		"B2A0",
		"a table with 16 bits",
		text("mft2"), J4, {1, 3, 2}, junk(1), numbers(36), {0, 2, 0, 3},
		numbers(2 * 1 * 2), numbers(2 * 2 * 3), numbers(2 * 3 * 3),
	)
	// From two colours to three. In order: the last curves, the matrix, the middle curves, the
	// table and the first curves, with their places before them. All but the last of the first
	// curves are padded to four bytes.
	add(
		&cases,
		"A2B1",
		"stages from a device",
		text("mAB "), J4, {2, 3}, junk(2),
		{0, 0, 0, 33}, {0, 0, 0, 94}, {0, 0, 0, 143}, {0, 0, 0, 193}, {0, 0, 0, 233},
		junk(1), gamma, padded, padded, junk(5),
		numbers(48), junk(1),
		curve2, curve2, gamma, junk(2),
		{2, 3}, junk(14), {1}, junk(3), numbers(2 * 3 * 3), junk(2),
		padded, curve3,
	)
	// From three colours to two, with 16 bits, the stages in another order.
	add(
		&cases,
		"B2A1",
		"stages to a device",
		text("mBA "), J4, {3, 2}, junk(2),
		{0, 0, 0, 120}, {0, 0, 0, 72}, {0, 0, 0, 0}, {0, 0, 0, 168}, {0, 0, 0, 40},
		junk(8), curve2, curve2,
		numbers(48),
		curve2, curve2, noCurve, junk(4),
		{2, 1, 2}, junk(13), {2}, junk(3), numbers(2 * 2 * 1 * 2 * 2),
	)
	// The same curve may serve all three colours.
	add(
		&cases,
		"A2B2",
		"stages with nothing but curves",
		text("mAB "), J4, {3, 3}, junk(2),
		{0, 0, 0, 32}, {0, 0, 0, 0}, {0, 0, 0, 32}, {0, 0, 0, 0}, {0, 0, 0, 32},
		noCurve, noCurve, noCurve,
	)
	for c in cases {
		out, error := cleanedProfile(makeProfile({{c.name, c.data}}))
		assert(error == .None, fmt.tprintf("expected %s to be followed, got %v", c.what, error))
		expected := withoutJunk(c.data)
		found := tagData(out, 0)
		assert(
			bytes.equal(found, expected),
			fmt.tprintf("%s: got\n%x\nexpected\n%x", c.what, found, expected),
		)
		for length in 1 ..= len(c.data) {
			_, cutError := cleanedProfile(makeProfile({{c.name, c.data[:length]}}))
			assert(
				cutError == (length < c.needed ? .Damaged : .None),
				fmt.tprintf("%s cut to %d bytes gave %v", c.what, length, cutError),
			)
		}
	}
	_ = t
}

// How bright parts are shown (SMPTE ST 2094-50, annex C.2), whose layout says bit by bit what
// follows. Nothing stays that it does not name.
@(test)
testProfileGainCurves :: proc(t: ^testing.T) {
	gainCurves :: proc(content: []u8, stated: int, after: []u8) -> []u8 {
		length: [4]u8
		putBigU32(length[:], u32(stated))
		return join(text("hagc"), junk(4), length[:], content, after)
	}
	n :: numbers
	for c in ([]struct {
			what:    string,
			content: []u8,
		} {
			{"nothing", {0, 0}},
			{"a later program", {0xE0, 0}},
			{"how bright white is", join({0, 0x80}, n(2))},
			{"the usual curves", join({0, 0xC0}, n(4), {0x80})},
			{"no curves", join({0, 0x40}, n(2), {0x00})},
			{"no curves, but colours for them", join({0, 0x40}, n(2), {0x0C}, n(16))},
			{"no curves and well-known colours for them", join({0, 0x40}, n(2), {0x08})},
			// Of the first: two colours mixed, three points with their slopes. Of the second:
			// a usual mix, one point without a slope.
			{
				"two curves with their own",
				join(
					{0, 0x40}, n(2), {0x20}, n(2), {0xC0 | 0b100001}, n(4), {2 << 3}, n(6), n(12),
					n(2), {0x80}, {0b100}, n(2), n(2),
				),
			},
			// The others have only their own heights, and slopes as the first has.
			{
				"three curves with a mix and points for all",
				join(
					{0, 0xC0}, n(4), {0x30 | 0b1011 | 0b0100}, n(16),
					n(2), {0x40}, {1 << 3}, n(4), n(8), n(2), n(8), n(2), n(8),
				),
			},
			{
				"four curves with a mix for all",
				join(
					{0, 0x40}, n(2), {0x42}, n(2), {0xFF}, n(12), {0b100}, n(4),
					n(2), {0b100}, n(4), n(2), {0b1100}, n(8), n(2), {0b100}, n(4),
				),
			},
			{
				"two curves with points for all, 32 of them",
				join({0, 0x40}, n(2), {0x21}, n(2), {0}, {0xFC}, n(128), n(2), {0}, n(64)),
			},
		}) {
		length := len(c.content)
		// Bytes in the stated length that nothing names, and after it.
		data := gainCurves(join(c.content, junk(5)), length + 5, junk(3))
		out, error := cleanedProfile(makeProfile({{"HAGC", data}}))
		assert(
			error == .None && bytes.equal(tagData(out, 0), withoutJunk(data)),
			fmt.tprintf(
				"%s: got %v\n%x\nexpected\n%x",
				c.what,
				error,
				tagData(out, 0),
				withoutJunk(data),
			),
		)
		for cut in 0 ..= length {
			whole := cut == length
			expectProfileError(
				makeProfile({{"HAGC", gainCurves(c.content[:cut], cut, nil)}}),
				whole ? .None : .Damaged,
				fmt.tprintf("%s, %d bytes", c.what, cut),
			)
			// The rest is there, but not a part of it.
			expectProfileError(
				makeProfile({{"HAGC", gainCurves(c.content, cut, nil)}}),
				whole ? .None : .Damaged,
				fmt.tprintf("%s, stated as %d bytes", c.what, cut),
			)
		}
		short := gainCurves(c.content, length + 1, nil)
		expectProfileError(makeProfile({{"HAGC", short}}), .Damaged, "a byte less than stated")
	}
	largest := gainCurves({0, 0}, 0xFFFFFFFF, nil)
	expectProfileError(makeProfile({{"HAGC", largest}}), .Damaged, "4e9 bytes stated")

	// Bits that must be zeros, and more curves than there can be, in data that would be right if
	// that were passed over, or if the bit stood for a number.
	one := join(n(2), {0, 0b100}, n(4))
	for content in ([][]u8 {
			{0x01, 0}, {0x02, 0}, {0x04, 0}, {0x08, 0}, {0x10, 0},
			{0, 0x01}, {0, 0x02}, {0, 0x04}, {0, 0x08}, {0, 0x10}, {0, 0x20},
			join({0, 0x40}, n(2), {0x81}),
			join({0, 0x40}, n(2), {0xC0}),
			join({0, 0x40}, n(2), {0x50}, one, one, one, one, one),
			join({0, 0x40}, n(2), {0x10}, n(2), {0x01, 0b100}, n(4)),
			join({0, 0x40}, n(2), {0x10}, n(2), {0x01}, n(2), {0b100}, n(4)),
			join({0, 0x40}, n(2), {0x10}, n(2), {0xA0, 0b100}, n(4)),
			join({0, 0x40}, n(2), {0x10}, n(2), {0xA0}, n(2), {0b100}, n(4)),
			join({0, 0x40}, n(2), {0x10}, n(2), {0, 0b101}, n(4)),
			join({0, 0x40}, n(2), {0x10}, n(2), {0, 0b110}, n(4)),
		}) {
		data := gainCurves(content, len(content), nil)
		expectProfileError(makeProfile({{"HAGC", data}}), .Damaged, fmt.tprintf("%x", content))
	}
	_ = t
}

// Data of every type, as small as they can be.
@(private = "file")
smallData :: proc(type: string) -> []u8 {
	content: []u8
	switch type {
	case "XYZ ":
		content = numbers(12)
	case "sf32":
		content = numbers(36)
	case "cicp":
		content = numbers(4)
	case "hagc":
		content = {0, 0, 0, 2, 0, 0}
	case "curv":
		content = {0, 0, 0, 0}
	case "para":
		content = join({0, 0, 0, 0}, numbers(4))
	case "mft1":
		content = join({1, 1, 1, 0}, numbers(36 + 256 + 1 + 256))
	case "mft2":
		content = join({1, 1, 1, 0}, numbers(36), {0, 1, 0, 1}, numbers(6))
	case "mAB ", "mBA ":
		content = join({1, 1, 0, 0}, zeros(20))
	case:
		content = text("SECRET")
	}
	return join(text(type), zeros(4), content)
}

@(private = "file")
NumberNames :: struct {
	names, types: []string,
}

// Which data a name may have. Under any other name of these they could hide a text.
@(private = "file")
NUMBER_NAMES := [?]NumberNames {
	{{"rXYZ", "gXYZ", "bXYZ", "wtpt"}, {"XYZ "}},
	{{"chad", "arts"}, {"sf32"}},
	{{"cicp"}, {"cicp"}},
	{{"rTRC", "gTRC", "bTRC", "kTRC"}, {"curv", "para"}},
	{{"A2B0", "A2B1", "A2B2"}, {"mft1", "mft2", "mAB "}},
	{{"B2A0", "B2A1", "B2A2"}, {"mft1", "mft2", "mBA "}},
	{{"HAGC"}, {"hagc"}},
}

@(test)
testProfileTypesOfNames :: proc(t: ^testing.T) {
	TYPES := []string {
		"XYZ ", "sf32", "cicp", "hagc", "curv", "para", "mft1", "mft2", "mAB ", "mBA ", "view",
		"meas", "text", "SECR",
	}
	for group in NUMBER_NAMES {
		for name in group.names {
			for type in TYPES {
				data := smallData(type)
				out, error := cleanedProfile(makeProfile({{name, data}}))
				_, isAllowed := slice.linear_search(group.types, type)
				assert(
					error == (isAllowed ? .None : .Unsupported) &&
					(!isAllowed || bytes.equal(tagData(out, 0), data)),
					fmt.tprintf("%q with %q: got %v", name, type, error),
				)
			}
		}
	}
	_ = t
}

// Every name that colours are computed from keeps its numbers; every other tag loses its name and
// all of its data.
@(test)
testProfileTagNames :: proc(t: ^testing.T) {
	color := join(text("XYZ "), junk(4), numbers(12))
	others := []string {
		"dmnd", "dmdd", "vued", "meta", "targ", "vcgt", "chrm", "psid", "SECR", "rxyz",
		"\x00\x00\x00\x00", "lumi", "view", "meas", "bkpt", "gamt", "pre0", "pre1", "pre2",
		"A2B3", "B2A3",
	}
	tags := make([dynamic]TestTag, context.temp_allocator)
	for group in NUMBER_NAMES {
		for name in group.names {
			append(&tags, TestTag{name, smallData(group.types[0])})
		}
	}
	kept := len(tags)
	for name in others {
		append(&tags, TestTag{name, color})
	}
	out, error := cleanedProfile(makeProfile(tags[:]))
	assert(error == .None, fmt.tprintf("expected all tags to be followed, got %v", error))
	empty := join(text("text"), zeros(16))
	for tag, index in tags {
		isKept := index < kept
		name := isKept ? tag.name : fmt.tprintf("no%02d", index)
		found := string(out[132 + 12 * index:][:4])
		assert(found == name, fmt.tprintf("expected the name %q, got %q", name, found))
		assert(
			bytes.equal(tagData(out, index), isKept ? tag.data : empty),
			fmt.tprintf("unexpected data for %q: %x", tag.name, tagData(out, index)),
		)
	}
	assert(!bytes.contains(out[132 + 12 * len(tags):], {JUNK}), "expected no junk between tags")
	_ = t
}

@(test)
testProfileTexts :: proc(t: ^testing.T) {
	Case :: struct {
		name:     string,
		version:  u8,
		length:   int,
		expected: string, // zeros follow
	}
	// One of them, for English in the United States.
	TRANSLATION :: "mluc\x00\x00\x00\x00\x00\x00\x00\x01\x00\x00\x00\x0CenUS"
	for c in ([]Case {
			{"desc", 2, 94, "desc\x00\x00\x00\x00\x00\x00\x00\x04icc"},
			{"desc", 2, 93, "desc\x00\x00\x00\x00\x00\x00\x00\x03ic"},
			{"desc", 2, 91, "desc\x00\x00\x00\x00\x00\x00\x00\x01"},
			{"desc", 4, 34, TRANSLATION + "\x00\x00\x00\x06\x00\x00\x00\x1C\x00i\x00c\x00c"},
			{"desc", 4, 33, TRANSLATION + "\x00\x00\x00\x04\x00\x00\x00\x1C\x00i\x00c"},
			{"cprt", 2, 30, "text\x00\x00\x00\x00icc"},
			{"cprt", 2, 11, "text\x00\x00\x00\x00ic"},
			{"cprt", 2, 9, "text"},
			{"cprt", 4, 94, TRANSLATION + "\x00\x00\x00\x06\x00\x00\x00\x1C\x00i\x00c\x00c"},
			{"cprt", 4, 30, TRANSLATION + "\x00\x00\x00\x02\x00\x00\x00\x1C\x00i"},
			{"cprt", 4, 28, TRANSLATION + "\x00\x00\x00\x00\x00\x00\x00\x1C"},
			// It had no room for a translation, so it had none.
			{"cprt", 4, 27, "mluc\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x0C"},
			{"dmnd", 2, 30, "text"},
			{"dmnd", 4, 30, "text"},
		}) {
		what := fmt.tprintf("%s of %d bytes, version %d", c.name, c.length, c.version)
		out, error := cleanedProfile(makeProfile({{c.name, junk(c.length)}}, c.version))
		assert(error == .None, fmt.tprintf("%s: got %v", what, error))
		expected := zeros(c.length)
		copy(expected, c.expected)
		found := tagData(out, 0)
		assert(
			bytes.equal(found, expected),
			fmt.tprintf("%s: got\n%x\nexpected\n%x", what, found, expected),
		)
	}
	// With less room than a text needs there is less of it, and nothing of what was there.
	// Without any, the tag has no place either.
	for name in ([]string{"desc", "cprt", "dmnd"}) {
		for version in ([]u8{2, 4}) {
			for length in 0 ..< 100 {
				out, error := cleanedProfile(makeProfile({{name, junk(length)}}, version))
				assert(
					error == .None && !bytes.contains(out[144:], {JUNK}),
					fmt.tprintf("%s of %d bytes, version %d: %v", name, length, version, error),
				)
			}
		}
	}
	_ = t
}

// Tags may share data and lie in one another. Where one of them has numbers, those stay.
@(test)
testProfileTagsThatShareData :: proc(t: ^testing.T) {
	Place :: struct {
		start, length: int,
	}
	Part :: struct {
		start: int,
		data:  []u8,
	}
	color := join(text("XYZ "), junk(4), numbers(12))
	clean := withoutJunk(color)
	profile := makeProfile({{"rXYZ", color}, {"desc", junk(102)}, {"dmnd", junk(40)}})
	assert(
		bigU32(profile[136:]) == 170 && bigU32(profile[148:]) == 192 && len(profile) == 336,
		"expected the places this test is written for",
	)
	for c in ([]struct {
			what:   string,
			places: [2]Place, // of the description and the device's name
			parts:  []Part, // of what is left after the list, the rest is zeros
		} {
			{"all in one place", {{170, 20}, {170, 20}}, {{170, clean}}},
			{
				"a name around a colour, up to the description's type",
				{{192, 102}, {168, 28}},
				{{168, text("te")}, {170, clean}, {203, text("\x04icc")}},
			},
			{
				"a description around a colour",
				{{168, 102}, {296, 40}},
				{{168, text("de")}, {170, clean}, {296, text("text")}},
			},
			{
				"a description in a name",
				{{280, 30}, {200, 120}},
				{{170, clean}, {200, text("text")}},
			},
		}) {
		changed := bytes.clone(profile, context.temp_allocator)
		for place, index in c.places {
			entry := changed[132 + 12 * (index + 1):]
			putBigU32(entry[4:], u32(place.start))
			putBigU32(entry[8:], u32(place.length))
		}
		out, error := cleanedProfile(changed)
		assert(error == .None, fmt.tprintf("%s: got %v", c.what, error))
		expected := zeros(len(profile))
		for part in c.parts {
			copy(expected[part.start:], part.data)
		}
		assert(
			bytes.equal(out[168:], expected[168:]),
			fmt.tprintf("%s: got\n%x\nexpected\n%x", c.what, out[168:], expected[168:]),
		)
	}
	// A description whose text lies in the four bytes after the colour's type.
	profile = makeProfile({{"desc", junk(102)}, {"rXYZ", color}, {"dmnd", junk(90)}})
	place := int(bigU32(profile[132 + 12 + 4:]))
	putBigU32(profile[132 + 4:], u32(place - 6))
	out, error := cleanedProfile(profile)
	assert(
		error == .None && bytes.equal(out[place:][:len(clean)], clean),
		fmt.tprintf("expected only the colour in its place, got %v, %x", error, out[place:][:20]),
	)
	_ = t
}

@(test)
testProfilesThatAreRefused :: proc(t: ^testing.T) {
	color := join(text("XYZ "), junk(4), numbers(12))
	change :: changedAt
	profile := makeProfile({{"rXYZ", color}, {"gXYZ", color}})
	length := len(profile)
	assert(length == 200, "expected the length this test is written for")
	for cut in 0 ..< 156 {
		expectProfileError(profile[:cut], .Damaged, fmt.tprintf("%d of its bytes", cut))
	}
	// Bytes after the length that it states go, and the file keeps its length.
	out, error := cleanedProfile(join(profile, junk(9)))
	whole, _ := cleanedProfile(profile)
	assert(
		error == .None && bytes.equal(out, join(whole, zeros(9))),
		"expected zeros after the profile",
	)
	expectProfileError(change(profile, 0, 0, 0, 0, 131), .Damaged, "a length below the header's")
	expectProfileError(change(profile, 36, 'a', 'c', 's', 'P'), .Damaged, "no signature")
	expectProfileError(change(profile, 8, 5), .Unsupported, "version 5")
	expectProfileError(change(profile, 128, 0, 0, 0, 3), .Damaged, "a tag more than there are")
	expectProfileError(change(profile, 128, 0xFF, 0xFF, 0xFF, 0xFF), .Unsupported, "4e9 tags")
	expectProfileError(change(profile, 136, 0, 0, 0, 155), .Damaged, "data in the list")
	expectProfileError(change(profile, 144, 'r'), .Damaged, "two tags of one name")
	expectProfileError(change(profile, 158, 'x'), .Unsupported, "colours of an unknown type")
	expectProfileError(change(profile, 158, 't', 'e', 'x', 't'), .Unsupported, "a text as a colour")
	for name in ([]string{"D2B0", "D2B1", "D2B2", "D2B3", "B2D0", "B2D1", "B2D2", "B2D3"}) {
		expectProfileError(makeProfile({{name, color}}), .Unsupported, name)
	}
	many: [PROFILE_TAGS_MAX + 1]TestTag
	for &tag, index in many {
		tag = {fmt.tprintf("t%03d", index), color}
	}
	expectProfileError(makeProfile(many[:]), .Unsupported, "too many tags")
	expectProfileError(makeProfile(many[1:]), .None, "as many tags as there may be")

	// Numbers that say how many others there are.
	for c in ([]struct {
			what: string,
			data: []u8,
		} {
			{"4e9 points", join(text("curv"), junk(4), {0xFF, 0xFF, 0xFF, 0xFF}, numbers(9))},
			{"2e9 points", join(text("curv"), junk(4), {0x7F, 0xFF, 0xFF, 0xFF}, numbers(9))},
			{"formula 5", join(text("para"), junk(4), {0, 5}, numbers(90))},
			{
				"a table of 255 ^ 15 colours",
				join(text("mft1"), junk(4), {15, 15, 255}, numbers(9000)),
			},
			// Their number has more bits than an int, and the last 64 are zeros.
			{
				"a table of 128 ^ 15 colours",
				join(text("mft1"), junk(4), {15, 15, 128}, numbers(9000)),
			},
			{"a table of 16 colours", join(text("mft1"), junk(4), {16, 1, 1}, numbers(9000))},
			{"a table to 16 colours", join(text("mft1"), junk(4), {1, 16, 1}, numbers(9000))},
			{"a table of no colour", join(text("mft1"), junk(4), {0, 1, 1}, numbers(9000))},
			{"a table to no colour", join(text("mft1"), junk(4), {1, 0, 1}, numbers(9000))},
			{
				"a stage in the list of stages",
				join(text("mAB "), junk(4), {1, 1}, junk(2), {0, 0, 0, 31}, zeros(90)),
			},
			{
				"a stage past the end",
				join(text("mAB "), junk(4), {1, 1}, junk(2), {0xFF, 0xFF, 0xFF, 0xFF}, numbers(90)),
			},
			{
				"stages of 16 colours",
				join(text("mAB "), junk(4), {16, 1}, zeros(90)),
			},
			{
				"a table with 24 bits",
				join(
					text("mAB "), junk(4), {1, 1}, junk(2), zeros(12), {0, 0, 0, 32},
					zeros(4), {1}, junk(15), {3}, numbers(90),
				),
			},
		}) {
		type := string(c.data[:4])
		name := type == "curv" || type == "para" ? "rTRC" : "A2B0"
		expectProfileError(makeProfile({{name, c.data}}), .Damaged, c.what)
	}
	_ = t
}

// LittleCMS shortens a profile that states more bytes than it has, and passes over tags that are
// not in it. So does this: a refusal would have people send the place and the camera too. Other
// programs leave such a profile out, so it must still be one, and it must not say what was stated.
@(test)
testProfilesWithMissingData :: proc(t: ^testing.T) {
	color := join(text("XYZ "), junk(4), numbers(12))
	profile := makeProfile({{"rXYZ", color}, {"dmnd", color}, {"gXYZ", color}})
	length := len(profile)
	assert(length == 234, "expected the length this test is written for")
	clean, _ := cleanedProfile(profile)

	for stated in ([]u32{u32(length) + 1, 0x534543, 0xFFFFFFFF}) {
		changed := bytes.clone(profile, context.temp_allocator)
		putBigU32(changed, stated)
		out, error := cleanedProfile(changed)
		assert(
			error == .None && bytes.equal(out, changedAt(clean, 3, u8(length + 4))),
			fmt.tprintf("%d bytes stated: got %v, %x", stated, error, out),
		)
	}

	MISSING := [8]u8{0, 0, 0, u8(length), 0, 0, 0, 4}
	NONE := [8]u8{}
	for index in 0 ..< 3 {
		at := 132 + 12 * index + 4
		start, count := bigU32(profile[at:]), u32(len(color))
		for c in ([]struct {
				start, count: u32,
				expected:     [8]u8,
			} {
				{u32(length) - count + 1, count, MISSING},
				{u32(length), 1, MISSING},
				{start, u32(length) - start + 1, MISSING},
				{0x534543, 0x52455400, MISSING},
				{0xFFFFFFFF, 0xFFFFFFFF, MISSING},
				{start, 0xFFFFFFFF, MISSING},
				{0, 0xFFFFFFFF, MISSING},
				{start, 0, NONE},
				{0x534543, 0, NONE},
				{0xFFFFFFFF, 0, NONE},
				{0, 0, NONE},
			}) {
			changed := bytes.clone(profile, context.temp_allocator)
			putBigU32(changed[at:], c.start)
			putBigU32(changed[at + 4:], c.count)
			out, error := cleanedProfile(changed)
			expected := bytes.clone(clean, context.temp_allocator)
			place := c.expected
			copy(expected[at:], place[:])
			slice.zero(expected[int(start):][:len(color)])
			assert(
				error == .None && bytes.equal(out, expected),
				fmt.tprintf(
					"tag %d, %d bytes at %d: got %v\n%x\nexpected\n%x",
					index,
					c.count,
					c.start,
					error,
					out,
					expected,
				),
			)
		}
	}
	// Cut anywhere after its list a profile has lost its last tags. The one that is cut through is
	// lost as well.
	for cut in 168 ..< length {
		out, error := cleanedProfile(profile[:cut])
		assert(error == .None, fmt.tprintf("cut to %d bytes: got %v", cut, error))
		for index in 0 ..< 3 {
			start := int(bigU32(profile[132 + 12 * index + 4:]))
			isThere := start + len(color) <= cut
			expected := isThere ? u32(start) : u32(cut)
			assert(
				bigU32(out[132 + 12 * index + 4:]) == expected && bigU32(out) == u32(cut + 4),
				fmt.tprintf("cut to %d bytes: unexpected place of tag %d", cut, index),
			)
		}
	}
	_ = t
}

// ── Compressed data ──────────────────────────────────────────────

// Bits as they follow each other in compressed data: the lowest first, codes the other way round.
@(private = "file")
BitWriter :: struct {
	out:  [dynamic]u8,
	used: uint, // bits of the last byte
}

@(private = "file")
BitWriter_bits :: proc(writer: ^BitWriter, value, count: uint) {
	for index in 0 ..< count {
		if writer.used % 8 == 0 {
			append(&writer.out, 0)
		}
		writer.out[len(writer.out) - 1] |= u8(value >> index & 1) << (writer.used % 8)
		writer.used += 1
	}
}

@(private = "file")
BitWriter_code :: proc(writer: ^BitWriter, code, count: uint) {
	for index in 0 ..< count {
		BitWriter_bits(writer, code >> (count - 1 - index), 1)
	}
}

@(private = "file")
inflated :: proc(
	data: []u8,
	maxBytes := PROFILE_BYTES_MAX,
) -> (
	out: []u8,
	end: u64,
	error: CleanError,
) {
	file := data
	reader: Reader
	Reader_init(&reader, sourceFromBytes(&file))
	defer Reader_deinit(&reader)
	buffer := make([dynamic]u8, context.temp_allocator)
	end, error = inflateZlib(&reader, 0, u64(len(data)), &buffer, maxBytes)
	return buffer[:], end, error
}

// zlib's own compressor wrote these, with codes made for them, fixed codes and no codes. The first
// is the profile of photo.png.
@(test)
testInflatesWhatZlibCompressed :: proc(t: ^testing.T) {
	screen := PROFILES[0].file
	png: []u8 = #load("testdata/photo.png")
	start := bytes.index(png, text("SECRET screen\x00\x00")) + 15
	length := int(bigU32(png[start - 15 - 8:])) - 15
	compressed := png[start:][:length]
	out, end, error := inflated(compressed)
	assert(
		error == .None && end == u64(length) && bytes.equal(out, screen),
		fmt.tprintf("got %v, %d of %d bytes", error, end, length),
	)
	for cut in 0 ..< length {
		_, _, cutError := inflated(compressed[:cut])
		assert(cutError == .Damaged, fmt.tprintf("cut to %d bytes: got %v", cut, cutError))
	}
	_, _, exact := inflated(compressed, len(screen))
	_, _, over := inflated(compressed, len(screen) - 1)
	assert(
		exact == .None && over == .Unsupported,
		fmt.tprintf("expected a limit on the bytes, got %v and %v", exact, over),
	)
	// The bytes after the end are not touched.
	_, end, error = inflated(join(compressed, text("more")))
	assert(error == .None && end == u64(length), fmt.tprintf("got %v, end %d", error, end))
	_ = t
}

@(test)
testInflatesFixedAndStoredBlocks :: proc(t: ^testing.T) {
	// "ab" and 7 bytes from 2 back, in a fixed block; then a block of bytes as they are.
	writer := BitWriter{out = make([dynamic]u8, context.temp_allocator)}
	append(&writer.out, 0x78, 0x9C)
	BitWriter_bits(&writer, 0, 1)
	BitWriter_bits(&writer, 1, 2)
	BitWriter_code(&writer, 0x30 + 'a', 8)
	BitWriter_code(&writer, 0x30 + 'b', 8)
	BitWriter_code(&writer, 5, 7) // 261, a length of 7
	BitWriter_code(&writer, 1, 5) // 2 back
	BitWriter_code(&writer, 0, 7)
	BitWriter_bits(&writer, 1, 1)
	BitWriter_bits(&writer, 0, 2)
	append(&writer.out, 3, 0, 0xFC, 0xFF, 'x', 'y', 'z')
	expected := text("ababababaxyz")
	checksum: [4]u8
	putBigU32(checksum[:], hash.adler32(expected))
	append(&writer.out, ..checksum[:])
	out, end, error := inflated(writer.out[:])
	assert(
		error == .None && end == u64(len(writer.out)) && bytes.equal(out, expected),
		fmt.tprintf("got %v, %q", error, out),
	)
	// The same from Odin's own.
	other: [dynamic]u8
	defer delete(other)
	otherError := deflate.decompress_zlib(&other, writer.out[:])
	assert(
		otherError == nil && bytes.equal(other[:], expected),
		fmt.tprintf("expected the test's data to be right, got %v", otherError),
	)
	for c in ([]struct {
			what:  string,
			at:    int,
			value: []u8,
		} {
			// The two bytes of a header, as a number, are a multiple of 31.
			{"another method than deflate", 0, {0x79, 0x18}},
			{"a dictionary", 0, {0x78, 0xBB}},
			{"copies from 64 KB back", 0, {0x88, 0x1C}},
			{"a header that is no multiple of 31", 0, {0x78, 0x9D}},
			{"a length and its opposite that differ", len(writer.out) - 9, {0xFD}},
			{"a wrong checksum", len(writer.out) - 1, {~checksum[3]}},
		}) {
		changed := bytes.clone(writer.out[:], context.temp_allocator)
		copy(changed[c.at:], c.value)
		_, _, error = inflated(changed)
		assert(error == .Damaged, fmt.tprintf("expected %s to be refused, got %v", c.what, error))
	}

	// What appendZlibStored writes, also with more than fits one block.
	for length in ([]int{0, 1, 0xFFFF, 0x10000, 0x20001}) {
		data := numbers(length)
		stored := zlibStored(data)
		out, end, error = inflated(stored)
		assert(
			error == .None && end == u64(len(stored)) && bytes.equal(out, data),
			fmt.tprintf("%d stored bytes: got %v, %d", length, error, len(out)),
		)
		_, _, exact := inflated(stored, length)
		_, _, over := inflated(stored, length - 1)
		assert(
			exact == .None && over == .Unsupported,
			fmt.tprintf("a limit at %d stored bytes: got %v and %v", length, exact, over),
		)
		clear(&other)
		otherError = deflate.decompress_zlib(&other, stored)
		assert(
			otherError == nil && bytes.equal(other[:], data),
			fmt.tprintf("%d stored bytes, by Odin's own: got %v", length, otherError),
		)
	}
	_ = t
}

// What zlib refuses is refused, and nothing outside of the data is touched. Most of these are
// blocks with codes of their own, here for "a" and the end, one bit each.
@(test)
testInflatesNoBrokenBlocks :: proc(t: ^testing.T) {
	// The lengths of the codes are written with the symbols 0 to 3, 8 and 16 to 18, three bits
	// each. The last three repeat: the one before, or zeros.
	Symbol :: struct {
		value, more: uint,
	}
	A_AND_END := []Symbol{{18, 97 - 11}, {1, 0}, {18, 138 - 11}, {18, 20 - 11}, {1, 0}, {0, 0}}
	block :: proc(
		literals, distances: uint,
		symbols: []Symbol,
		lengthOfSymbols: uint = 3,
	) -> []u8 {
		writer := BitWriter{out = make([dynamic]u8, context.temp_allocator)}
		append(&writer.out, 0x78, 0x9C)
		BitWriter_bits(&writer, 1, 1)
		BitWriter_bits(&writer, 2, 2)
		BitWriter_bits(&writer, literals - 257, 5)
		BitWriter_bits(&writer, distances - 1, 5)
		BitWriter_bits(&writer, 19 - 4, 4)
		used := [8]uint{0, 1, 2, 3, 8, 16, 17, 18}
		for symbol in ([19]uint{16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15}) {
			_, isUsed := slice.linear_search(used[:], symbol)
			BitWriter_bits(&writer, isUsed ? lengthOfSymbols : 0, 3)
		}
		for symbol in symbols {
			code, _ := slice.linear_search(used[:], symbol.value)
			BitWriter_code(&writer, uint(code), 3)
			moreBits := [3]uint{2, 3, 7}
			if symbol.value >= 16 {
				BitWriter_bits(&writer, symbol.more, moreBits[symbol.value - 16])
			}
		}
		// "aa" and the end.
		BitWriter_bits(&writer, 0b100, 3)
		checksum: [4]u8
		putBigU32(checksum[:], hash.adler32(text("aa")))
		return join(writer.out[:], checksum[:])
	}
	good := block(257, 1, A_AND_END)
	out, _, error := inflated(good)
	other: [dynamic]u8
	defer delete(other)
	otherError := deflate.decompress_zlib(&other, good)
	assert(
		error == .None && string(out) == "aa" && otherError == nil && string(other[:]) == "aa",
		fmt.tprintf("expected the test's block to be right, got %v and %v", error, otherError),
	)

	zeros138 := Symbol{18, 138 - 11}
	for c in ([]struct {
			what: string,
			data: []u8,
		} {
			{
				"287 literals",
				block(
					287,
					1,
					{{18, 97 - 11}, {1, 0}, zeros138, {18, 9}, {1, 0}, {18, 30 - 11}, {0, 0}},
				),
			},
			{
				"31 distances",
				block(257, 31, {{18, 97 - 11}, {1, 0}, zeros138, {18, 9}, {1, 0}, {18, 31 - 11}}),
			},
			{
				"a repeat of nothing, as if zeros were before it",
				block(257, 1, {{16, 0}, {18, 94 - 11}, {1, 0}, zeros138, {18, 9}, {1, 0}, {0, 0}}),
			},
			{
				"a repeat of nothing, as if it were not there",
				block(257, 1, {{16, 0}, {18, 97 - 11}, {1, 0}, zeros138, {18, 9}, {1, 0}, {0, 0}}),
			},
			{
				"a repeat past the end",
				block(257, 1, {{18, 97 - 11}, {1, 0}, zeros138, {18, 9}, {1, 0}, {17, 0}}),
			},
			{
				"no code for the end",
				block(257, 1, {{18, 97 - 11}, {1, 0}, {1, 0}, zeros138, {18, 9}, {0, 0}}),
			},
			{
				"more codes than there can be",
				block(258, 1, {{18, 97 - 11}, {1, 0}, zeros138, {18, 9}, {1, 0}, {1, 0}, {0, 0}}),
			},
			{
				"fewer codes than there must be",
				block(257, 1, {{18, 97 - 11}, {1, 0}, zeros138, {18, 9}, {2, 0}, {0, 0}}),
			},
			{"fewer codes for the lengths", block(257, 1, A_AND_END, 4)},
		}) {
		_, _, error = inflated(c.data)
		assert(error == .Damaged, fmt.tprintf("expected %s to be refused, got %v", c.what, error))
	}

	// With the fixed codes: "a", and a copy with this length and distance.
	for c in ([]struct {
			what:                       string,
			length, lengthBits, distance: uint,
			error:                      CleanError,
		} {
			{"one byte back", 1, 7, 0, .None},
			{"two bytes back", 1, 7, 1, .Damaged},
			{"distance 30", 1, 7, 30, .Damaged},
			{"distance 31", 1, 7, 31, .Damaged},
		}) {
		writer := BitWriter{out = make([dynamic]u8, context.temp_allocator)}
		append(&writer.out, 0x78, 0x9C)
		BitWriter_bits(&writer, 1, 1)
		BitWriter_bits(&writer, 1, 2)
		BitWriter_code(&writer, 0x30 + 'a', 8)
		BitWriter_code(&writer, c.length, c.lengthBits)
		BitWriter_code(&writer, c.distance, 5)
		BitWriter_code(&writer, 0, 7)
		checksum: [4]u8
		putBigU32(checksum[:], hash.adler32(text("aaaa")))
		_, _, error = inflated(join(writer.out[:], checksum[:]))
		assert(error == c.error, fmt.tprintf("%s: got %v", c.what, error))
	}
	_ = t
}

// Blocks that would be right if what is wrong with them were passed over, or taken for something
// else: the checksum is one for what would come out then.
@(test)
testInflatesNothingThatIsNotDefined :: proc(t: ^testing.T) {
	begin :: proc(windowBits: uint = 15) -> BitWriter {
		writer := BitWriter{out = make([dynamic]u8, context.temp_allocator)}
		head := []u8{u8(windowBits - 8) << 4 | 8, 0}
		head[1] = u8(31 - bigU16(head) % 31)
		append(&writer.out, ..head)
		return writer
	}
	fixedBlock :: proc(writer: ^BitWriter, isLast: uint) {
		BitWriter_bits(writer, isLast, 1)
		BitWriter_bits(writer, 1, 2)
	}
	finish :: proc(writer: ^BitWriter, expected: []u8) -> []u8 {
		checksum: [4]u8
		putBigU32(checksum[:], hash.adler32(expected))
		return join(writer.out[:], checksum[:])
	}
	repeated :: proc(count: int) -> []u8 {
		return bytes.repeat({'a'}, count, context.temp_allocator)
	}

	// A block of the fourth kind, before one that is right and as the last one.
	for isLast in 0 ..< uint(2) {
		writer := begin()
		if isLast == 1 {
			fixedBlock(&writer, 0)
			BitWriter_code(&writer, 0x30 + 'a', 8)
			BitWriter_code(&writer, 0, 7)
		}
		BitWriter_bits(&writer, isLast, 1)
		BitWriter_bits(&writer, 3, 2)
		if isLast == 0 {
			fixedBlock(&writer, 1)
			BitWriter_code(&writer, 0x30 + 'a', 8)
			BitWriter_code(&writer, 0, 7)
		}
		_, _, error := inflated(finish(&writer, repeated(1)))
		assert(error == .Damaged, fmt.tprintf("block kind 3, last %d: got %v", isLast, error))
	}

	// The two lengths that the fixed codes have and nobody gave a meaning: for every length they
	// might be taken for, with a distance after them, and as the end of the block.
	for code in 0xC6 ..= uint(0xC7) {
		for hasDistance in ([]bool{true, false}) {
			for length in 0 ..= 300 {
				writer := begin()
				fixedBlock(&writer, 1)
				BitWriter_code(&writer, 0x30 + 'a', 8)
				BitWriter_code(&writer, code, 8)
				if hasDistance {
					BitWriter_code(&writer, 0, 5)
					BitWriter_code(&writer, 0, 7)
				}
				_, _, error := inflated(finish(&writer, repeated(1 + length)))
				assert(
					error == .Damaged,
					fmt.tprintf("length code %x as %d: got %v", code, length, error),
				)
			}
		}
	}

	// A copy from as far back as the data say it may be, and from one byte farther. zlib, as
	// others build it, finds that byte or not, depending on how it is called.
	for windowBits in 8 ..= uint(15) {
		window := 1 << windowBits
		for distance in window ..= window + 1 {
			if distance > 32768 {
				continue
			}
			writer := begin(windowBits)
			fixedBlock(&writer, 1)
			for index in 0 ..= window {
				BitWriter_code(&writer, 0x30 + uint(index % 100), 8)
			}
			// The distance's code: its power of two, the half of it, and the rest in more bits.
			far := uint(distance - 1)
			power := uint(bits.log2(far))
			BitWriter_code(&writer, 1, 7) // a length of 3
			BitWriter_code(&writer, 2 * power + (far >> (power - 1) & 1), 5)
			BitWriter_bits(&writer, far & (1 << (power - 1) - 1), power - 1)
			BitWriter_code(&writer, 0, 7)
			expected := make([dynamic]u8, context.temp_allocator)
			for index in 0 ..= window {
				append(&expected, u8(index % 100))
			}
			for _ in 0 ..< 3 {
				append(&expected, expected[len(expected) - distance])
			}
			out, _, error := inflated(finish(&writer, expected[:]))
			assert(
				distance > window ? error == .Damaged :
				error == .None && bytes.equal(out, expected[:]),
				fmt.tprintf("%d back of %d: got %v", distance, window, error),
			)
		}
	}
	_ = t
}

// 50 KB that would become more than the limit.
@(test)
testInflatesNoMoreThanTheLimit :: proc(t: ^testing.T) {
	LENGTH :: 258
	COPIES :: PROFILE_BYTES_MAX / LENGTH + 1 // after a first byte
	writer := BitWriter{out = make([dynamic]u8, context.temp_allocator)}
	append(&writer.out, 0x78, 0x9C)
	BitWriter_bits(&writer, 1, 1)
	BitWriter_bits(&writer, 1, 2)
	BitWriter_code(&writer, 0x30, 8)
	for _ in 0 ..< COPIES {
		BitWriter_code(&writer, 0xC5, 8) // 285, a length of 258
		BitWriter_code(&writer, 0, 5) // 1 back
	}
	BitWriter_code(&writer, 0, 7)
	out, _, error := inflated(writer.out[:])
	assert(
		error == .Unsupported && len(out) <= PROFILE_BYTES_MAX,
		fmt.tprintf("got %v and %d bytes from %d", error, len(out), len(writer.out)),
	)
	expectError(pngWith(pngProfile("icc", writer.out[:])), .Unsupported, "too large a profile")
	// Bytes as they are, more than the limit already in the file.
	large := make([]u8, PROFILE_BYTES_MAX, context.temp_allocator)
	expectError(pngWith(pngProfile("icc", zlibStored(large))), .Unsupported, "a large chunk")
	expectError(
		webpWith(
			webpExtended(0x20),
			webpChunk("ICCP", join(large, {1, 2})),
			webpChunk("VP8 ", text("picture")),
		),
		.Unsupported,
		"a large profile in a WebP",
	)
	_ = t
}

// ── Mutations ────────────────────────────────────────────────────

// Profiles changed at random, in every format: no read outside the file, a plan that is right, and
// nothing left to clean the second time (cleaned checks both). dev/tools/picture-fuzz does the same
// with many more.
@(test)
testMutatedProfiles :: proc(t: ^testing.T) {
	ROUNDS :: 3000
	state := rand.create(0x302)
	context.random_generator = rand.default_random_generator(&state)
	for fixture in PROFILES {
		accepted := 0
		for round in 0 ..< ROUNDS {
			profile := bytes.clone(fixture.file, context.temp_allocator)
			for _ in 0 ..= rand.int_max(3) {
				// Mostly in the header and the list, where the places and lengths are.
				at := rand.int_max(rand.int_max(4) == 0 ? len(profile) : min(len(profile), 340))
				switch rand.int_max(4) {
				case 0:
					profile[at] = u8(rand.uint32())
				case 1:
					profile[at] ~= 1 << uint(rand.int_max(8))
				case 2:
					edges := [?]u8{0x00, 0x01, 0x7F, 0x80, 0xFE, 0xFF}
					profile[at] = edges[rand.int_max(len(edges))]
				case 3:
					// A part goes somewhere else.
					count := 1 + rand.int_max(min(16, len(profile) - at))
					to := rand.int_max(len(profile) - count + 1)
					copy(profile[to:][:count], profile[at:][:count])
				}
			}
			if rand.int_max(20) == 0 {
				profile = profile[:rand.int_max(len(profile))]
			}
			_, _, error := cleaned(pictureWithProfile(FORMATS[round % len(FORMATS)], profile))
			accepted += int(error == .None)
			free_all(context.temp_allocator)
		}
		assert(
			accepted > ROUNDS / 50 && accepted < ROUNDS,
			fmt.tprintf("%s: expected some to be accepted, got %d", fixture.name, accepted),
		)
	}
	_ = t
}
