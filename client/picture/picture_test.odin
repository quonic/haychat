package picture

// The files in testdata come from real encoders, with every kind of detail added; testdata/make.py
// says how they were made. NAME.clean.EXT is what cleaning NAME.EXT must give, put together without
// this package. Odd and broken files are built in the tests. What becomes of a colour profile is in
// profile_test.odin, which shares the procedures that build files.

import "core:bytes"
import "core:fmt"
import "core:hash"
import "core:image"
import "core:image/jpeg"
import "core:image/png"
import "core:math/rand"
import "core:testing"

@(private = "file")
Fixture :: struct {
	name:        string,
	format:      Format,
	file:        []u8,
	clean:       []u8,
	removed:     Details,
	orientation: u8,
	// Where the picture ends in file: bytes after it are a trailer.
	end:         int,
}

@(private = "file")
TRAILER :: "SECRET after the end"

@(private = "file")
fixtures :: proc() -> [8]Fixture {
	MOTION_VIDEO_BYTES :: 3 * len("SECRET video of a motion photo")
	fixture :: proc(
		name: string,
		format: Format,
		file, clean: []u8,
		removed: Details,
		orientation: u8,
		trailer: int,
	) -> Fixture {
		return {name, format, file, clean, removed, orientation, len(file) - trailer}
	}
	return {
		fixture(
			"photo.jpg",
			.JPEG,
			#load("testdata/photo.jpg"),
			#load("testdata/photo.clean.jpg"),
			{.Exif, .XMP, .IPTC, .Comment, .Profile, .Trailer, .Other},
			6,
			MOTION_VIDEO_BYTES,
		),
		fixture(
			"progressive.jpg",
			.JPEG,
			#load("testdata/progressive.jpg"),
			#load("testdata/progressive.clean.jpg"),
			{.Exif, .XMP, .IPTC, .Comment, .Profile, .Other},
			3,
			0,
		),
		fixture(
			"photo.png",
			.PNG,
			#load("testdata/photo.png"),
			#load("testdata/photo.clean.png"),
			{.Exif, .XMP, .Text, .Time, .Profile, .Trailer, .Other},
			8,
			len(TRAILER),
		),
		fixture(
			"animated.png",
			.PNG,
			#load("testdata/animated.png"),
			#load("testdata/animated.clean.png"),
			{.Exif, .XMP, .Text, .Time, .Trailer, .Other},
			2,
			len(TRAILER),
		),
		fixture(
			"animated.gif",
			.GIF,
			#load("testdata/animated.gif"),
			#load("testdata/animated.clean.gif"),
			{.XMP, .IPTC, .Comment, .Profile, .Trailer, .Other},
			0,
			len(TRAILER),
		),
		fixture(
			"photo.webp",
			.WebP,
			#load("testdata/photo.webp"),
			#load("testdata/photo.clean.webp"),
			{.Exif, .XMP, .Profile, .Trailer, .Other},
			5,
			len(TRAILER),
		),
		fixture(
			"animated.webp",
			.WebP,
			#load("testdata/animated.webp"),
			#load("testdata/animated.clean.webp"),
			{.Exif, .XMP, .Trailer, .Other},
			7,
			len(TRAILER),
		),
		fixture(
			"plain.webp",
			.WebP,
			#load("testdata/plain.webp"),
			#load("testdata/plain.webp"),
			{},
			0,
			0,
		),
	}
}

// The cleaned file (temp), and what was removed. Every plan is checked on the way: its pieces
// follow each other and lie in the file, and cleaning the result again changes nothing.
@(private)
cleaned :: proc(
	file: []u8,
	maxBytes: u64 = 0,
	again := false,
) -> (
	out: []u8,
	removed: Details,
	error: CleanError,
) {
	file := file
	source := sourceFromBytes(&file)
	plan: CleanPlan
	plan, error = planClean(source, maxBytes)
	defer CleanPlan_deinit(&plan)
	if error != .None {
		assert(
			len(plan.pieces) == 0 && plan.size == 0,
			fmt.tprintf("expected no plan with %v, got %d pieces", error, len(plan.pieces)),
		)
		return nil, {}, error
	}
	position := u64(0)
	for piece, index in plan.pieces {
		limit := piece.inserted ? u64(len(plan.inserted)) : u64(len(file))
		assert(
			piece.start == position &&
			piece.length > 0 &&
			piece.offset <= limit &&
			piece.length <= limit - piece.offset,
			fmt.tprintf("piece %d of a file of %d bytes is wrong: %v", index, len(file), piece),
		)
		position += piece.length
	}
	assert(
		position == plan.size,
		fmt.tprintf("expected the pieces to give %d bytes, got %d", plan.size, position),
	)
	out = make([]u8, int(plan.size), context.temp_allocator)
	assert(CleanPlan_read(plan, source, out, 0), "expected the cleaned file to be readable")
	if !again {
		second, secondRemoved, secondError := cleaned(out, 0, true)
		assert(
			secondError == .None && secondRemoved == {} && bytes.equal(second, out),
			fmt.tprintf(
				"expected cleaning a clean file to change nothing, got %v, %v, %d bytes for %d",
				secondError,
				secondRemoved,
				len(second),
				len(out),
			),
		)
	}
	return out, plan.removed, .None
}

@(private)
expectError :: proc(file: []u8, expected: CleanError, what: string) {
	_, _, error := cleaned(file)
	assert(error == expected, fmt.tprintf("expected %v for %s, got %v", expected, what, error))
}

@(private)
expectClean :: proc(file, expected: []u8, removed: Details, what: string) {
	out, outRemoved, error := cleaned(file)
	assert(error == .None, fmt.tprintf("expected %s to be cleaned, got %v", what, error))
	assert(
		bytes.equal(out, expected),
		fmt.tprintf("unexpected bytes for %s: got\n%x\nexpected\n%x", what, out, expected),
	)
	assert(
		outRemoved == removed,
		fmt.tprintf("expected %v removed from %s, got %v", removed, what, outRemoved),
	)
}

@(private)
join :: proc(parts: ..[]u8) -> []u8 {
	return bytes.concatenate(parts, context.temp_allocator)
}

@(private)
text :: proc(value: string) -> []u8 {
	return transmute([]u8)value
}

@(test)
testFormatOfLooksAtTheContentOnly :: proc(t: ^testing.T) {
	for fixture in fixtures() {
		format := formatOf(fixture.file)
		assert(
			format == fixture.format,
			fmt.tprintf("expected %v for %s, got %v", fixture.format, fixture.name, format),
		)
	}
	for other in ([?]string{
			"",
			"\xFF\xD8",
			"\x89PNG\r\n\x1A",
			"GIF88a and more",
			"RIFF\x04\x00\x00\x00WEB",
			"RIFF\x04\x00\x00\x00WAVE",
			"%PDF-1.7 and more",
			"\x00\x00\x00\x18ftypheic\x00\x00",
		}) {
		format := formatOf(text(other))
		assert(format == .None, fmt.tprintf("expected no format for %q, got %v", other, format))
	}
	_ = t
}

// What the issue asks for: the details are gone, the picture's own bytes are as they were, and
// the orientation, the numbers of the colour profile, the animation and the transparency are still
// there. The expected files were made from what the encoders wrote, so equal bytes show all of it.
@(test)
testCleanedFilesHaveNoDetailsAndTheSamePicture :: proc(t: ^testing.T) {
	for fixture in fixtures() {
		assert(
			fixture.removed == {} || bytes.contains(fixture.file, text("SECRET")),
			fmt.tprintf("expected %s to hold details to remove", fixture.name),
		)
		expectClean(fixture.file, fixture.clean, fixture.removed, fixture.name)
		out, _, _ := cleaned(fixture.file)
		assert(
			!bytes.contains(out, text("SECRET")),
			fmt.tprintf("expected no detail left in %s", fixture.name),
		)
		if fixture.orientation != 0 {
			block := exifMinimal(fixture.orientation)
			assert(
				bytes.count(out, block[:]) == 1 && bytes.count(out, text("MM\x00*")) == 1,
				fmt.tprintf("expected %s to keep how it is turned, and only that", fixture.name),
			)
		}
		if fixture.removed == {} {
			assert(
				bytes.equal(out, fixture.file),
				fmt.tprintf("expected %s without details to stay as it is", fixture.name),
			)
		}
	}
	_ = t
}

// The same through a decoder: PNG and JPEG with Odin's own (it has none for GIF and WebP).
@(test)
testCleanedPicturesDecodeToTheSamePixels :: proc(t: ^testing.T) {
	decode :: proc(format: Format, file: []u8) -> (decoded: ^image.Image, ok: bool) {
		error: image.Error
		if format == .PNG {
			decoded, error = png.load_from_bytes(file)
		} else {
			decoded, error = jpeg.load_from_bytes(file)
		}
		return decoded, error == nil
	}
	for fixture in fixtures() {
		if fixture.format != .PNG && fixture.format != .JPEG {
			continue
		}
		out, _, _ := cleaned(fixture.file)
		before, beforeOK := decode(fixture.format, fixture.file[:fixture.end])
		defer image.destroy(before)
		after, afterOK := decode(fixture.format, out)
		defer image.destroy(after)
		assert(
			beforeOK && afterOK,
			fmt.tprintf("expected %s to decode before and after", fixture.name),
		)
		assert(
			before.width == 24 &&
			before.height == 16 &&
			after.width == before.width &&
			after.height == before.height &&
			after.channels == before.channels &&
			bytes.equal(before.pixels[:], after.pixels[:]),
			fmt.tprintf("expected the same pixels in %s before and after", fixture.name),
		)
	}
	_ = t
}

// A file cut anywhere before its end is refused: what is missing could have been anything.
@(test)
testCutFilesAreRefused :: proc(t: ^testing.T) {
	for fixture in fixtures() {
		for length in 0 ..< fixture.end {
			_, _, error := cleaned(fixture.file[:length])
			assert(
				error == .Damaged || (error == .NotPicture && length < SIGNATURE_BYTES),
				fmt.tprintf("%s cut to %d bytes gave %v", fixture.name, length, error),
			)
			free_all(context.temp_allocator)
		}
		_, removed, error := cleaned(fixture.file[:fixture.end])
		assert(
			error == .None && .Trailer not_in removed,
			fmt.tprintf("%s without its trailer gave %v, %v", fixture.name, error, removed),
		)
	}
	_ = t
}

// The one place that reads files: whatever is asked, it answers with bytes of the file or not.
@(test)
testReaderHasOnlyTheFilesBytes :: proc(t: ^testing.T) {
	file := make([]u8, READER_WINDOW_BYTES * 2 + 100, context.temp_allocator)
	for &value, index in file {
		value = u8(index % 251)
	}
	reader: Reader
	Reader_init(&reader, sourceFromBytes(&file))
	defer Reader_deinit(&reader)
	size := u64(len(file))
	for c in ([]struct {
			offset: u64,
			count:  int,
			ok:     bool,
		} {
			{0, 1, true},
			{0, READER_WINDOW_BYTES, true},
			{1, READER_WINDOW_BYTES, true},
			{READER_WINDOW_BYTES - 1, 2, true},
			{READER_WINDOW_BYTES, 8, true},
			{5, 3, true}, // back again
			{size - 100, 100, true},
			{size - 100, 101, false},
			{size, 0, true},
			{size, 1, false},
			{size + 1, 0, false},
			{max(u64), 1, false},
			{0, READER_WINDOW_BYTES + 1, false},
			{0, -1, false},
		}) {
		found, ok := Reader_bytes(&reader, c.offset, c.count)
		assert(
			ok == c.ok && (!ok || bytes.equal(found, file[int(c.offset):][:c.count])),
			fmt.tprintf("expected %v for %d bytes at %d, got %v", c.ok, c.count, c.offset, ok),
		)
	}
	assert(!reader.failed, "expected a file that ends to be no failure")
	_ = t
}

@(test)
testCleanedFileReadsInAnyParts :: proc(t: ^testing.T) {
	state := rand.create(0x287)
	context.random_generator = rand.default_random_generator(&state)
	for fixture in fixtures() {
		file := fixture.file
		source := sourceFromBytes(&file)
		plan, error := planClean(source)
		defer CleanPlan_deinit(&plan)
		assert(error == .None, fmt.tprintf("expected a plan for %s", fixture.name))
		buffer := make([]u8, len(fixture.clean), context.temp_allocator)
		for _ in 0 ..< 500 {
			offset := rand.int_max(len(fixture.clean) + 1)
			length := rand.int_max(len(fixture.clean) - offset + 1)
			part := buffer[:length]
			assert(
				CleanPlan_read(plan, source, part, u64(offset)) &&
				bytes.equal(part, fixture.clean[offset:offset + length]),
				fmt.tprintf("%s: wrong %d bytes at %d", fixture.name, length, offset),
			)
		}
		one: [1]u8
		assert(
			!CleanPlan_read(plan, source, one[:], plan.size) &&
			!CleanPlan_read(plan, source, one[:], max(u64)) &&
			CleanPlan_read(plan, source, nil, plan.size),
			fmt.tprintf("expected nothing past the end of %s", fixture.name),
		)
	}
	_ = t
}

// The limit is on the cleaned file: details that go do not count.
@(test)
testTooLargeIsTheCleanedSize :: proc(t: ^testing.T) {
	for fixture in fixtures() {
		size := u64(len(fixture.clean))
		_, _, exact := cleaned(fixture.file, size)
		_, _, over := cleaned(fixture.file, size - 1)
		assert(
			exact == .None && over == .TooLarge,
			fmt.tprintf("%s of %d bytes: got %v and %v", fixture.name, size, exact, over),
		)
	}
	_ = t
}

// A file that cannot be read is not the same as a damaged one: trying again may help.
@(test)
testReadFailureIsReported :: proc(t: ^testing.T) {
	Failing :: struct {
		file:  []u8,
		reads: int, // that work
	}
	readAt :: proc(data: rawptr, buffer: []u8, offset: u64) -> bool {
		failing := cast(^Failing)data
		failing.reads -= 1
		if failing.reads < 0 {
			return false
		}
		copy(buffer, failing.file[int(offset):])
		return true
	}
	// Longer than the reader's window, so that it reads more than once.
	comment := make([]u8, 65535 - 2, context.temp_allocator)
	file := fixtures()[0].file
	long := join(file[:2], segment(0xFE, comment), segment(0xFE, comment), file[2:])
	for reads in 0 ..< 3 {
		failing := Failing{long, reads}
		plan, error := planClean({size = u64(len(long)), data = &failing, readAt = readAt})
		defer CleanPlan_deinit(&plan)
		assert(error == .ReadFailed, fmt.tprintf("after %d reads: got %v", reads, error))
	}
	_ = t
}

// ── JPEG ─────────────────────────────────────────────────────────

@(private)
segment :: proc(code: u8, data: []u8) -> []u8 {
	length := len(data) + 2
	return join({0xFF, code, u8(length >> 8), u8(length)}, data)
}

// The parts of a JPEG that has only what it needs. The scan holds an escaped 0xFF, a restart and
// a filler before the end.
@(private)
JPEG_START := []u8{0xFF, 0xD8}
@(private)
JPEG_FRAME := []u8{0xFF, 0xC0, 0, 11, 8, 0, 1, 0, 1, 1, 1, 0x11, 0}
@(private)
JPEG_SCAN := []u8 {
	0xFF, 0xDA, 0, 8, 1, 1, 0, 0, 63, 0,
	0x12, 0xFF, 0x00, 0x34, 0xFF, 0xD0, 0x56, 0xFF,
}
@(private)
JPEG_END := []u8{0xFF, 0xD9}

@(private)
jpegWith :: proc(middle: ..[]u8) -> []u8 {
	return join(JPEG_START, join(..middle), JPEG_FRAME, JPEG_SCAN, JPEG_END)
}

@(private = "file")
tiff :: proc(orientation: u8, type: u8 = EXIF_TYPE_SHORT, extra := "SECRET") -> []u8 {
	block := exifMinimal(orientation)
	block[13] = type
	return join(block[:], text(extra))
}

@(private = "file")
exifSegment :: proc(orientation: u8, type: u8 = EXIF_TYPE_SHORT, extra := "SECRET") -> []u8 {
	return segment(0xE1, join(text("Exif\x00\x00"), tiff(orientation, type, extra)))
}

@(test)
testJPEGSegments :: proc(t: ^testing.T) {
	jfif := text("JFIF\x00\x01\x02\x01\x00\x48\x00\x48\x00\x00")
	small := join(jfif[:12], {2, 1}, text("SECRET"))
	adobe := text("Adobe\x00\x64\x00\x00\x00\x00\x01")
	profile := segment(0xE2, join(text("ICC_PROFILE\x00\x01\x01"), CLEAN_PROFILE))
	quantization := segment(0xDB, text("table"))
	plain := jpegWith()
	Case :: struct {
		what:     string,
		file:     []u8,
		expected: []u8,
		removed:  Details,
	}
	keptAll := [][]u8 {
		segment(0xE0, jfif),
		segment(0xEE, adobe),
		profile,
		quantization,
		segment(0xC4, text("codes")),
		segment(0xDD, {0, 1}),
	}
	for c in ([]Case {
			{"what a picture needs", jpegWith(..keptAll), jpegWith(..keptAll), {}},
			{
				"a small picture in JFIF",
				jpegWith(segment(0xE0, small)),
				jpegWith(segment(0xE0, jfif)),
				{.Thumbnail},
			},
			{
				"a JFXX small picture",
				jpegWith(segment(0xE0, text("JFXX\x00\x10SECRET"))),
				plain,
				{.Thumbnail},
			},
			{"a JFIF block cut short", jpegWith(segment(0xE0, jfif[:13])), plain, {.Other}},
			{
				"another block in APP0",
				jpegWith(segment(0xE0, text("CIFF SECRET"))),
				plain,
				{.Other},
			},
			{
				"more than Adobe's block",
				jpegWith(segment(0xEE, join(adobe, text("SECRET")))),
				jpegWith(segment(0xEE, adobe)),
				{.Other},
			},
			{
				"another block in APP14",
				jpegWith(segment(0xEE, text("SECRET block"))),
				plain,
				{.Other},
			},
			{
				"APP2 without a profile",
				jpegWith(segment(0xE2, text("MPF\x00SECRET"))),
				plain,
				{.Other},
			},
			{"a comment", jpegWith(segment(0xFE, text("SECRET"))), plain, {.Comment}},
			{"an empty comment", jpegWith(segment(0xFE, nil)), plain, {.Comment}},
			{
				"extended XMP",
				jpegWith(segment(0xE1, text("http://ns.adobe.com/xmp/extension/\x00SECRET"))),
				plain,
				{.XMP},
			},
			{"unknown APP1", jpegWith(segment(0xE1, text("SECRET"))), plain, {.Other}},
			{
				"orientation 6",
				jpegWith(quantization, exifSegment(6), profile),
				jpegWith(quantization, exifSegment(6, extra = ""), profile),
				{.Exif},
			},
			{"orientation 1", jpegWith(exifSegment(1)), plain, {.Exif}},
			{"orientation 0", jpegWith(exifSegment(0)), plain, {.Exif}},
			{"orientation 9", jpegWith(exifSegment(9)), plain, {.Exif}},
			{"an orientation of another type", jpegWith(exifSegment(6, type = 4)), plain, {.Exif}},
			{
				"two EXIF blocks",
				jpegWith(exifSegment(1), exifSegment(6), exifSegment(3)),
				jpegWith(exifSegment(6, extra = "")),
				{.Exif},
			},
			{
				"an EXIF block without data",
				jpegWith(segment(0xE1, text("Exif\x00\x00"))),
				plain,
				{.Other},
			},
			{
				"EXIF that is not TIFF",
				jpegWith(segment(0xE1, text("Exif\x00\x00SECRET SECRET"))),
				plain,
				{.Exif},
			},
			{
				"fillers before a segment",
				jpegWith({0xFF, 0xFF, 0xFF}, quantization),
				jpegWith({0xFF, 0xFF, 0xFF}, quantization),
				{},
			},
			{
				"a comment between two scans",
				join(
					JPEG_START,
					JPEG_FRAME,
					JPEG_SCAN,
					segment(0xFE, text("SECRET")),
					JPEG_SCAN,
					JPEG_END,
				),
				join(JPEG_START, JPEG_FRAME, JPEG_SCAN, JPEG_SCAN, JPEG_END),
				{.Comment},
			},
			{
				"a second picture after the first",
				join(plain, jpegWith(exifSegment(6))),
				plain,
				{.Trailer},
			},
		}) {
		expectClean(c.file, c.expected, c.removed, c.what)
	}
	for code in u8(0xE3) ..= 0xEF {
		if code == 0xEE {
			continue
		}
		removed := Details{code == 0xED ? .IPTC : .Other}
		expectClean(jpegWith(segment(code, text("SECRET"))), plain, removed, "an APP block")
	}
	_ = t
}

@(test)
testJPEGsThatAreRefused :: proc(t: ^testing.T) {
	rest := join(JPEG_FRAME, JPEG_SCAN, JPEG_END)
	expectError(join(JPEG_START, JPEG_FRAME, JPEG_END), .Damaged, "no scan")
	expectError(join(JPEG_START, JPEG_SCAN, JPEG_END), .Damaged, "a scan without a frame")
	expectError(join(JPEG_START, {0xFF, 0xFE, 0, 1}, rest), .Damaged, "a length below 2")
	expectError(join(JPEG_START, {0xFF, 0xFE, 0xFF, 0xFF}, rest), .Damaged, "a length past the end")
	expectError(jpegWith(segment(0xFE, nil), text("SECRET")), .Damaged, "bytes between segments")
	expectError(jpegWith(segment(0xFE, nil), {0xFE, 0, 2}), .Damaged, "a segment without its 0xFF")
	expectError(jpegWith({0xFF, 0x00}), .Damaged, "an escape outside a scan")
	expectError(jpegWith({0xFF, 0xD3, 0, 2}), .Damaged, "a restart outside a scan")
	expectError(jpegWith({0xFF, 0xD8, 0, 2}), .Damaged, "a second start")
	expectError(jpegWith(JPEG_FRAME), .Unsupported, "two frames")
	for code in ([]u8{0x02, 0xBF, 0xC5, 0xC7, 0xC8, 0xCD, 0xCF, 0xDE, 0xDF, 0xF0, 0xF7, 0xFD}) {
		expectError(
			jpegWith(segment(code, text("SECRET"))),
			.Unsupported,
			fmt.tprintf("segment %x", code),
		)
	}
	_ = t
}

// Every wrong number in an EXIF block means no orientation, never a read outside the block.
@(test)
testEXIFOrientationIsReadWithinItsBlock :: proc(t: ^testing.T) {
	orientationOf :: proc(block: []u8, length := -1) -> u8 {
		file := block
		reader: Reader
		Reader_init(&reader, sourceFromBytes(&file))
		defer Reader_deinit(&reader)
		return exifOrientation(&reader, 0, u64(length < 0 ? len(block) : length))
	}
	little := []u8 {
		'I', 'I', 42, 0, 12, 0, 0, 0, 0xAA, 0xAA, 0xAA, 0xAA, // a gap before the directory
		2, 0,
		0x0F, 0x01, 2, 0, 9, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF, // a text far outside
		0x12, 0x01, 3, 0, 1, 0, 0, 0, 8, 0, 0, 0,
	}
	assert(orientationOf(little) == 8, "expected the little-endian orientation 8")
	assert(orientationOf(tiff(5)) == 5, "expected the big-endian orientation 5")
	for length in 0 ..< len(little) {
		assert(
			orientationOf(little, length) == 0,
			fmt.tprintf("expected nothing from a block of %d bytes", length),
		)
	}
	change :: proc(block: []u8, at: int, value: ..u8) -> []u8 {
		changed := bytes.clone(block, context.temp_allocator)
		copy(changed[at:], value)
		return changed
	}
	for c in ([]struct {
			what:  string,
			block: []u8,
		} {
			{"another byte order", change(little, 0, 'I', 'M')},
			{"another number than 42", change(little, 2, 43)},
			{"a directory at the block's end", change(little, 4, 37)},
			{"a directory far away", change(little, 4, 0xFF, 0xFF, 0xFF, 0xFF)},
			{"no entries", change(little, 12, 0)},
			{"two orientations", change(little, 30, 2)},
			{"orientation 0x0108", change(little, 34, 8, 1)},
		}) {
		value := orientationOf(c.block)
		assert(value == 0, fmt.tprintf("expected no orientation with %s, got %d", c.what, value))
	}
	// More entries than there are bytes: the one found first counts, the rest is never read.
	assert(orientationOf(change(little, 12, 0xFF, 0xFF)) == 8, "expected the entry that is there")
	_ = t
}

// ── PNG ──────────────────────────────────────────────────────────

@(private)
chunk :: proc(kind: string, data: []u8) -> []u8 {
	length, checksum: [4]u8
	putBigU32(length[:], u32(len(data)))
	body := join(text(kind), data)
	putBigU32(checksum[:], hash.crc32(body))
	return join(length[:], body, checksum[:])
}

@(private)
pngWith :: proc(middle: ..[]u8) -> []u8 {
	header := chunk("IHDR", {0, 0, 0, 1, 0, 0, 0, 1, 8, 0, 0, 0, 0})
	end := chunk("IEND", nil)
	return join(PNG_SIGNATURE[:], header, join(..middle), chunk("IDAT", text("data")), end)
}

@(test)
testPNGChunks :: proc(t: ^testing.T) {
	plain := pngWith()
	for kind in ([]string {
			"PLTE", "tRNS", "cHRM", "gAMA", "sBIT", "sRGB", "cICP", "mDCV", "mDCv", "cLLI", "cLLi",
			"bKGD", "hIST", "pHYs", "acTL", "fcTL", "fdAT", "IDAT",
		}) {
		file := pngWith(chunk(kind, text("value")))
		expectClean(file, file, {}, kind)
	}
	for kind in ([]string{"oFFs", "sPLT", "gIFx", "iDOT", "caBX", "prVW", "zzZz"}) {
		expectClean(pngWith(chunk(kind, text("SECRET"))), plain, {.Other}, kind)
	}
	expectClean(pngWith(chunk("tIME", text("SECRET!"))), plain, {.Time}, "a time")
	expectClean(pngWith(chunk("tEXt", nil)), plain, {.Text}, "an empty text")
	expectClean(pngWith(chunk("iTXt", text("XML:com.adobe.xm"))), plain, {.Text}, "nearly XMP")
	expectClean(pngWith(chunk("iTXt", text("XML:com.adobe.xmp"))), plain, {.XMP}, "XMP")
	expectClean(
		pngWith(chunk("eXIf", tiff(1)), chunk("eXIf", tiff(4)), chunk("eXIf", tiff(6))),
		pngWith(chunk("eXIf", tiff(4, extra = ""))),
		{.Exif},
		"several EXIF chunks",
	)
	expectError(pngWith(chunk("CgBI", text("Apple"))), .Unsupported, "a chunk one must know")
	expectError(pngWith(chunk("IHDR", text("again"))), .Damaged, "two headers")
	expectError(pngWith(chunk("tE\x00t", nil)), .Damaged, "a type that is no name")
	expectError(pngWith({0xFF, 0xFF, 0xFF, 0xFF}, text("tEXt")), .Damaged, "a length past the end")
	expectError(pngWith({0x7F, 0xFF, 0xFF, 0xFF}, text("tEXt")), .Damaged, "the longest length")
	expectError(join(PNG_SIGNATURE[:], chunk("tEXt", nil), plain[8:]), .Damaged, "a late header")
	expectError(pngWith(chunk("IEND", nil)), .Damaged, "an end before the data")
	expectError(
		join(plain[:len(plain) - 12], chunk("IEND", text("SECRET"))),
		.Damaged,
		"an end with data in it",
	)
	_ = t
}

// ── GIF ──────────────────────────────────────────────────────────

@(private)
gifWith :: proc(middle: ..[]u8) -> []u8 {
	return join(
		text("GIF89a\x01\x00\x01\x00\x80\x00\x00\xFF\xFF\xFF\x00\x00\x00"),
		join(..middle),
		// A picture with its own table, two runs and their end.
		text(",\x00\x00\x00\x00\x01\x00\x01\x00\x80\x01\x02\x03\x04\x05\x06"),
		text("\x02\x02\x44\x01\x01\x3B\x00"),
		text(";"),
	)
}

@(test)
testGIFBlocks :: proc(t: ^testing.T) {
	plain := gifWith()
	control := text("\x21\xF9\x04\x01\x0A\x00\x00\x00")
	repeat := text("\x21\xFF\x0BNETSCAPE2.0\x03\x01\x00\x00\x00")
	other := text("\x21\xFF\x0BANIMEXTS1.0\x03\x01\x00\x00\x00")
	profile := join(text("\x21\xFF\x0BICCRGBG1012"), gifRuns(CLEAN_PROFILE))
	kept := gifWith(repeat, other, profile, control)
	expectClean(kept, kept, {}, "what an animation needs")
	expectClean(
		gifWith(text("\x21\xFE\x06SECRET\x06SECRET\x00"), control),
		gifWith(control),
		{.Comment},
		"a comment",
	)
	expectClean(gifWith(text("\x21\x01\x03abc\x06SECRET\x00")), plain, {.Other}, "a plain text")
	expectClean(gifWith(text("\x21\x77\x06SECRET\x00")), plain, {.Other}, "an unknown label")
	expectClean(gifWith(text("\x21\xFF\x00")), plain, {.Other}, "an application without a name")
	expectClean(gifWith(text("\x21\xFF\x06SECRET\x00")), plain, {.Other}, "a short name")
	expectClean(
		gifWith(text("\x21\xFF\x0BSECRET app.\x06SECRET\x00")),
		plain,
		{.Other},
		"an unknown application",
	)
	expectClean(
		gifWith(text("\x21\xFF\x0CNETSCAPE2.0!\x06SECRET\x00")),
		plain,
		{.Other},
		"a name that is longer than the known one",
	)
	expectError(gifWith(text("\x00")), .Damaged, "a byte between blocks")
	expectError(gifWith(text("\x21\xF9\x03\x01\x0A\x00\x00")), .Damaged, "a control block of 3")
	expectError(join(plain[:19], text(";")), .Damaged, "no picture")
	_ = t
}

// Details are taken out piece by piece, so a file made of nothing else is refused rather than
// listed.
@(test)
testTooManyPiecesAreRefused :: proc(t: ^testing.T) {
	part := text("\x21\xFE\x01x\x00\x21\xF9\x04\x01\x0A\x00\x00\x00")
	expectClean(
		gifWith(bytes.repeat(part, MAX_PIECES - 2, context.temp_allocator)),
		gifWith(bytes.repeat(part[5:], MAX_PIECES - 2, context.temp_allocator)),
		{.Comment},
		"nearly too many pieces",
	)
	expectError(
		gifWith(bytes.repeat(part, MAX_PIECES, context.temp_allocator)),
		.Unsupported,
		"too many pieces",
	)
	_ = t
}

// ── WebP ─────────────────────────────────────────────────────────

@(private)
webpChunk :: proc(kind: string, data: []u8, pad := true) -> []u8 {
	length: [4]u8
	putLittleU32(length[:], u32(len(data)))
	padding: []u8 = pad && len(data) % 2 == 1 ? {0} : nil
	return join(text(kind), length[:], data, padding)
}

@(private)
webpWith :: proc(chunks: ..[]u8) -> []u8 {
	body := join(text("WEBP"), join(..chunks))
	length: [4]u8
	putLittleU32(length[:], u32(len(body)))
	return join(text("RIFF"), length[:], body)
}

@(private)
webpExtended :: proc(flags: u8) -> []u8 {
	return webpChunk("VP8X", {flags, 0, 0, 0, 0, 0, 0, 0, 0, 0})
}

@(test)
testWebPChunks :: proc(t: ^testing.T) {
	still := webpChunk("VP8 ", text("picture"))
	secret := text("SECRET!")
	frame := webpChunk("ANMF", join(text("sixteen bytes..."), webpChunk("ALPH", {1}), still))
	plain := webpWith(still)
	expectClean(plain, plain, {}, "a simple file")
	simple := webpWith(still, webpChunk("EXIF", tiff(6)))
	expectClean(simple, plain, {.Exif}, "EXIF in a simple file")
	expectClean(webpWith(still, webpChunk("SECR", secret)), plain, {.Other}, "an unknown chunk")
	expectClean(
		webpWith(still, webpChunk("XMP ", secret, pad = false)),
		plain,
		{.XMP},
		"a last chunk without its padding",
	)
	everything := webpWith(
		webpExtended(0x32),
		webpChunk("ICCP", CLEAN_PROFILE),
		webpChunk("ANIM", text("six by")),
		frame,
		frame,
	)
	expectClean(everything, everything, {}, "an animation")
	photo := webpWith(webpExtended(0x10), webpChunk("ALPH", {1, 2, 3}), still)
	expectClean(photo, photo, {}, "a transparent picture")
	// The flags follow what is there.
	expectClean(
		webpWith(webpExtended(0x2C), still, webpChunk("EXIF", tiff(1)), webpChunk("XMP ", secret)),
		webpWith(webpExtended(0x20), still),
		{.Exif, .XMP},
		"EXIF without a turn",
	)
	turned := webpWith(webpExtended(0x28), still, webpChunk("EXIF", tiff(3, extra = "")))
	expectClean(
		webpWith(webpExtended(0x20), still, webpChunk("EXIF", tiff(3)), webpChunk("EXIF", tiff(6))),
		turned,
		{.Exif},
		"two EXIF chunks and no flag",
	)
	expectClean(
		webpWith(
			webpExtended(0x28),
			still,
			webpChunk("EXIF", join(text("Exif\x00\x00"), tiff(3, extra = ""))),
		),
		turned,
		{.Exif},
		"EXIF with JPEG's name in front",
	)

	expectError(webpWith(still, still), .Damaged, "two pictures")
	expectError(webpWith(webpExtended(0), still, still), .Damaged, "two pictures after a header")
	expectError(webpWith(webpChunk("ICCP", CLEAN_PROFILE), still), .Damaged, "colours first")
	expectError(webpWith(still, webpChunk("ICCP", CLEAN_PROFILE)), .Damaged, "late colours")
	expectError(webpWith(frame), .Damaged, "a frame in a simple file")
	expectError(webpWith(webpChunk("SECR", secret), still), .Damaged, "an unknown first chunk")
	expectError(webpWith(webpChunk("EXIF", tiff(6)), still), .Damaged, "EXIF first")
	expectError(webpWith(webpExtended(0)), .Damaged, "no picture")
	expectError(webpWith(webpExtended(0), webpExtended(0), still), .Damaged, "two headers")
	expectError(webpWith(webpChunk("VP8X", text("short")), still), .Damaged, "a short header")
	expectError(webpWith(webpExtended(0), still, frame), .Damaged, "a picture and a frame")
	expectError(webpWith(still, text("XMP ")), .Damaged, "a chunk cut short")
	// The rest of its length would come from the bytes after the end.
	expectError(
		join(webpWith(still, text("XMP ")), text("\x02\x00\x00\x00SECRET")),
		.Damaged,
		"a chunk that begins before the end",
	)
	expectError(webpWith(still, text("XMP \xFF\xFF\xFF\xFF")), .Damaged, "a length past the end")
	expectError(
		webpWith(webpChunk("VP8 ", text("picture"), pad = false)),
		.Damaged,
		"a picture without its padding",
	)
	inside :: proc(data: ..[]u8) -> []u8 {
		return webpWith(webpExtended(2), webpChunk("ANMF", join(..data)))
	}
	sixteen := text("sixteen bytes...")
	unknown := inside(sixteen, webpChunk("SECR", secret), still)
	expectError(unknown, .Unsupported, "a detail in a frame")
	expectError(inside(sixteen), .Damaged, "a frame without a picture")
	expectError(inside(sixteen[:15]), .Damaged, "a frame cut short")
	expectError(inside(sixteen, still, text("VP8")), .Damaged, "bytes after a frame's picture")
	expectError(
		webpWith(
			webpExtended(2),
			webpChunk("ANMF", join(sixteen, still, text("ALPH"))),
			webpChunk("\x02\x00\x00\x00", text("a chunk with a length for a name")),
		),
		.Damaged,
		"a chunk that begins at a frame's end",
	)
	long := inside(sixteen, text("VP8 \xFF\xFF\xFF\xFF"))
	expectError(long, .Damaged, "a frame's length past its end")
	_ = t
}

// ── How a picture is turned ──────────────────────────────────────

// The rule in exif.odin, for what the sender's client reads from a file, what the receiver's
// decoder reads from the cleaned one, and what planClean keeps: always the same turn.
@(test)
testEveryClientReadsTheSameTurn :: proc(t: ^testing.T) {
	Case :: struct {
		what:        string,
		file:        []u8,
		orientation: Orientation,
	}
	jpegFrame := segment(0xC0, {8, 0, 2, 0, 3, 1, 1, 0x11, 0})
	jpeg :: proc(parts: ..[]u8) -> []u8 {
		return join(JPEG_START, join(..parts), JPEG_SCAN, JPEG_END)
	}
	png :: proc(before, after: []u8) -> []u8 {
		header := chunk("IHDR", {0, 0, 0, 3, 0, 0, 0, 2, 8, 0, 0, 0, 0})
		pixels := chunk("IDAT", text("data"))
		return join(PNG_SIGNATURE[:], header, before, pixels, after, chunk("IEND", nil))
	}
	exif :: proc(orientation: u8, type: u8 = EXIF_TYPE_SHORT) -> []u8 {
		return chunk("eXIf", tiff(orientation, type))
	}
	webpExif :: proc(orientation: u8, type: u8 = EXIF_TYPE_SHORT) -> []u8 {
		return webpChunk("EXIF", tiff(orientation, type))
	}
	// 3 x 2 pixels, in the canvas and in the picture.
	extended := webpChunk("VP8X", {0, 0, 0, 0, 2, 0, 0, 1, 0, 0})
	still := webpChunk("VP8 ", text("abc\x9d\x01\x2a\x03\x00\x02\x00picture"))
	for c in ([]Case {
			{"a JPEG", jpeg(jpegFrame), 1},
			{"a JPEG with 6", jpeg(exifSegment(6), jpegFrame), 6},
			{"a LONG entry in a JPEG", jpeg(exifSegment(6, type = 4), jpegFrame), 1},
			{"9 in a JPEG", jpeg(exifSegment(9), jpegFrame), 1},
			{"1, then 5 in a JPEG", jpeg(exifSegment(1), exifSegment(5), jpegFrame), 5},
			{"5, then 3 in a JPEG", jpeg(exifSegment(5), exifSegment(3), jpegFrame), 5},
			{"EXIF behind a JPEG's frame", jpeg(jpegFrame, exifSegment(8)), 8},
			{"EXIF between two scans", jpeg(jpegFrame, JPEG_SCAN, exifSegment(8)), 1},
			{"EXIF behind a JPEG", join(jpeg(jpegFrame), exifSegment(8)), 1},
			{"a PNG", png(nil, nil), 1},
			{"a PNG with 6", png(exif(6), nil), 6},
			{"a LONG entry in a PNG", png(exif(6, type = 4), nil), 1},
			{"eXIf behind the pixels", png(nil, exif(7)), 1},
			{"1 before and 7 behind them", png(exif(1), exif(7)), 1},
			{"1, then 5 in a PNG", png(join(exif(1), exif(5), exif(3)), nil), 5},
			{"3 before and 7 behind them", png(exif(3), exif(7)), 3},
			{"eXIf behind the PNG", join(png(nil, nil), exif(7)), 1},
			{"a WebP", webpWith(extended, still), 1},
			{"EXIF at a WebP's end", webpWith(extended, still, webpExif(5)), 5},
			{"EXIF before the picture", webpWith(extended, webpExif(5), still), 5},
			{"1, then 5 in a WebP", webpWith(extended, still, webpExif(1), webpExif(5)), 5},
			{"a LONG entry in a WebP", webpWith(extended, still, webpExif(5, type = 4)), 1},
			{"EXIF in a simple WebP", webpWith(still, webpExif(5)), 1},
			{"EXIF behind a WebP", join(webpWith(extended, still), webpExif(5)), 1},
		}) {
		out, _, error := cleaned(c.file)
		assert(error == .None, fmt.tprintf("expected %s to be cleaned, got %v", c.what, error))
		for file in ([][]u8{c.file, out}) {
			header, ok := readHeader(file)
			assert(
				ok && header.orientation == c.orientation,
				fmt.tprintf("expected the turn %d for %s, got %v", c.orientation, c.what, header),
			)
			width, height := Header_shownSize(header)
			wide := !Orientation_swapsSides(c.orientation)
			assert(
				width == (wide ? 3 : 2) && height == (wide ? 2 : 3),
				fmt.tprintf("unexpected size of %s: %d x %d", c.what, width, height),
			)
		}
	}
	// Behind the pixels a block stays only when it is the file's first: a program that goes by the
	// first block, wherever it is, must not turn the cleaned picture another way.
	late :: proc(file: []u8) -> int {
		out, _, error := cleaned(file)
		assert(error == .None, fmt.tprintf("expected a cleaned file, got %v", error))
		// exifMinimal's block, up to the value.
		minimal := exifMinimal(0)
		at := bytes.index(out, minimal[:19])
		return at < 0 ? 0 : int(out[at + 19])
	}
	for c in ([?]struct {
			what:  string,
			file:  []u8,
			stays: int,
		} {
			{"7 behind a PNG's pixels", png(nil, exif(7)), 7},
			{"1 before and 7 behind them", png(exif(1), exif(7)), 0},
			{"a LONG before and 7 behind them", png(exif(6, type = 4), exif(7)), 0},
			{"1, then 7 behind them", png(nil, join(exif(1), exif(7))), 0},
			{"3 before and 7 behind them", png(exif(3), exif(7)), 3},
			{"8 between two scans", jpeg(jpegFrame, JPEG_SCAN, exifSegment(8)), 8},
			{
				"1 before and 8 between them",
				jpeg(exifSegment(1), jpegFrame, JPEG_SCAN, exifSegment(8)),
				0,
			},
			{
				"5 before and 8 between them",
				jpeg(exifSegment(5), jpegFrame, JPEG_SCAN, exifSegment(8)),
				5,
			},
		}) {
		found := late(c.file)
		assert(found == c.stays, fmt.tprintf("%s: expected %d, got %d", c.what, c.stays, found))
	}
	// What follows damage does not count, and does not make the picture unreadable.
	damaged := png(join({0xFF, 0xFF, 0xFF, 0xFF}, text("tEXt"), exif(7)), nil)
	header, ok := readHeader(damaged)
	assert(ok && header.orientation == 1, fmt.tprintf("expected no turn, got %v", header))
	for fixture in fixtures() {
		header, ok = readHeader(fixture.file)
		assert(
			ok && header.orientation == Orientation(max(1, fixture.orientation)),
			fmt.tprintf("expected the turn %d in %s", fixture.orientation, fixture.name),
		)
	}
	_ = t
}

// ── Mutations ────────────────────────────────────────────────────

// Files changed at random must never lead outside the file (a failed bounds check would end the
// client) or give a plan that is wrong; cleaned checks every plan. Nor may a file change its size
// or its turn by being cleaned. The seeds are fixed, so a failure comes back.
@(private = "file")
mutate :: proc(format: Format, seed: u64) {
	ROUNDS :: 6000
	state := rand.create(seed)
	context.random_generator = rand.default_random_generator(&state)
	accepted, rounds := 0, 0
	for fixture in fixtures() {
		if fixture.format != format {
			continue
		}
		for round in 0 ..< ROUNDS {
			file := make([dynamic]u8, 0, len(fixture.file) * 2, context.temp_allocator)
			append(&file, ..fixture.file)
			for _ in 0 ..= rand.int_max(4) {
				if len(file) == 0 {
					break
				}
				// Mostly near the start, where the lengths are.
				at := rand.int_max(len(file))
				if rand.int_max(3) == 0 {
					at = rand.int_max(min(len(file), 64))
				}
				count := 1 + rand.int_max(min(40, len(file) - at))
				switch rand.int_max(7) {
				case 0:
					file[at] = u8(rand.uint32())
				case 1:
					file[at] ~= 1 << uint(rand.int_max(8))
				case 2:
					// The values lengths go wrong with.
					edges := [?]u8{0x00, 0x01, 0x7F, 0x80, 0xFE, 0xFF}
					value := edges[rand.int_max(len(edges))]
					for index in at ..< min(at + 4, len(file)) {
						file[index] = value
					}
				case 3:
					resize(&file, at)
				case 4:
					remove_range(&file, at, at + count)
				case 5:
					inject_at(&file, at, ..bytes.clone(file[at:at + count], context.temp_allocator))
				case 6:
					// Two parts change places.
					to := rand.int_max(len(file) - count + 1)
					part := bytes.clone(file[at:at + count], context.temp_allocator)
					copy(file[at:at + count], file[to:to + count])
					copy(file[to:to + count], part)
				}
			}
			out, _, error := cleaned(file[:])
			rounds += 1
			if error == .None {
				accepted += 1
				before, beforeOK := readHeader(file[:])
				after, afterOK := readHeader(out)
				assert(
					after.format == before.format &&
					afterOK == beforeOK &&
					(!afterOK || (after.width == before.width && after.height == before.height)) &&
					(!afterOK || after.orientation == before.orientation),
					fmt.tprintf(
						"%s, round %d: %v became %v",
						fixture.name,
						round,
						before,
						after,
					),
				)
			}
			free_all(context.temp_allocator)
		}
	}
	// Neither all refused nor all accepted: the changes reach the code behind the first checks.
	assert(
		accepted > rounds / 50 && accepted < rounds,
		fmt.tprintf("expected some of %d files to be accepted, got %d", rounds, accepted),
	)
}

@(test)
testMutatedJPEGs :: proc(t: ^testing.T) {
	mutate(.JPEG, 1)
	_ = t
}

@(test)
testMutatedPNGs :: proc(t: ^testing.T) {
	mutate(.PNG, 2)
	_ = t
}

@(test)
testMutatedGIFs :: proc(t: ^testing.T) {
	mutate(.GIF, 3)
	_ = t
}

@(test)
testMutatedWebPs :: proc(t: ^testing.T) {
	mutate(.WebP, 4)
	_ = t
}
