#+test
package picture_decoder

// The decoders, the shrinking and the limits on HayChat's own pictures and on files made to
// do harm, without the process around them (client/picturehost tests that).

import "../client/picture"
import "core:compress/deflate"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"

TEST_WIDTH :: 32
TEST_HEIGHT :: 24

@(private = "file")
TestPicture :: struct {
	name:      string,
	file:      []u8,
	expected:  []u8,
	format:    picture.Format,
	tolerance: int, // JPEG decoders round differently
	animated:  bool,
}

@(private = "file", rodata)
TEST_PICTURES := [?]TestPicture {
	{"png-rgb", #load("testdata/png-rgb.png"), #load("testdata/png-rgb.rgba"), .PNG, 0, false},
	{"png-rgba", #load("testdata/png-rgba.png"), #load("testdata/png-rgba.rgba"), .PNG, 0, false},
	{"png-gray", #load("testdata/png-gray.png"), #load("testdata/png-gray.rgba"), .PNG, 0, false},
	{
		"png-gray-alpha",
		#load("testdata/png-gray-alpha.png"),
		#load("testdata/png-gray-alpha.rgba"),
		.PNG,
		0,
		false,
	},
	{
		"png-palette",
		#load("testdata/png-palette.png"),
		#load("testdata/png-palette.rgba"),
		.PNG,
		0,
		false,
	},
	{
		"png-palette-alpha",
		#load("testdata/png-palette-alpha.png"),
		#load("testdata/png-palette-alpha.rgba"),
		.PNG,
		0,
		false,
	},
	{"png-bit", #load("testdata/png-bit.png"), #load("testdata/png-bit.rgba"), .PNG, 0, false},
	{
		"png-16bit",
		#load("testdata/png-16bit.png"),
		#load("testdata/png-16bit.rgba"),
		.PNG,
		0,
		false,
	},
	{
		"png-key-colour",
		#load("testdata/png-key-colour.png"),
		#load("testdata/png-key-colour.rgba"),
		.PNG,
		0,
		false,
	},
	{
		"png-interlaced",
		#load("testdata/png-interlaced.png"),
		#load("testdata/png-interlaced.rgba"),
		.PNG,
		0,
		false,
	},
	{"jpeg-420", #load("testdata/jpeg-420.jpg"), #load("testdata/jpeg-420.rgba"), .JPEG, 4, false},
	{"jpeg-444", #load("testdata/jpeg-444.jpg"), #load("testdata/jpeg-444.rgba"), .JPEG, 4, false},
	{
		"jpeg-progressive",
		#load("testdata/jpeg-progressive.jpg"),
		#load("testdata/jpeg-progressive.rgba"),
		.JPEG,
		4,
		false,
	},
	{
		"jpeg-gray",
		#load("testdata/jpeg-gray.jpg"),
		#load("testdata/jpeg-gray.rgba"),
		.JPEG,
		4,
		false,
	},
	{
		"jpeg-cmyk",
		#load("testdata/jpeg-cmyk.jpg"),
		#load("testdata/jpeg-cmyk.rgba"),
		.JPEG,
		4,
		false,
	},
	{
		"jpeg-restart",
		#load("testdata/jpeg-restart.jpg"),
		#load("testdata/jpeg-restart.rgba"),
		.JPEG,
		4,
		false,
	},
	{"gif-still", #load("testdata/gif-still.gif"), #load("testdata/gif-still.rgba"), .GIF, 0, false},
	{
		"gif-interlaced",
		#load("testdata/gif-interlaced.gif"),
		#load("testdata/gif-interlaced.rgba"),
		.GIF,
		0,
		false,
	},
	{"gif-keep", #load("testdata/gif-keep.gif"), #load("testdata/gif-keep.rgba"), .GIF, 0, true},
	{
		"gif-background",
		#load("testdata/gif-background.gif"),
		#load("testdata/gif-background.rgba"),
		.GIF,
		0,
		true,
	},
	{
		"gif-previous",
		#load("testdata/gif-previous.gif"),
		#load("testdata/gif-previous.rgba"),
		.GIF,
		0,
		true,
	},
	{"gif-mixed", #load("testdata/gif-mixed.gif"), #load("testdata/gif-mixed.rgba"), .GIF, 0, true},
	{
		"webp-lossy",
		#load("testdata/webp-lossy.webp"),
		#load("testdata/webp-lossy.rgba"),
		.WebP,
		0,
		false,
	},
	{
		"webp-lossless",
		#load("testdata/webp-lossless.webp"),
		#load("testdata/webp-lossless.rgba"),
		.WebP,
		0,
		false,
	},
	{
		"webp-lossy-alpha",
		#load("testdata/webp-lossy-alpha.webp"),
		#load("testdata/webp-lossy-alpha.rgba"),
		.WebP,
		0,
		false,
	},
	{
		"webp-lossless-alpha",
		#load("testdata/webp-lossless-alpha.webp"),
		#load("testdata/webp-lossless-alpha.rgba"),
		.WebP,
		0,
		false,
	},
	{
		"webp-animated",
		#load("testdata/webp-animated.webp"),
		#load("testdata/webp-animated.rgba"),
		.WebP,
		0,
		false,
	},
	{
		"webp-animated-part",
		#load("testdata/webp-animated-part.webp"),
		#load("testdata/webp-animated-part.rgba"),
		.WebP,
		0,
		false,
	},
}

// The decoder leaves what it allocated to the end of its process, and core:image leaks a
// little for refused files, so each test decodes into an arena of its own.
@(private = "file")
TestArena :: struct {
	arena: virtual.Arena,
	webp:  WebP,
}

@(private = "file")
TestArena_begin :: proc(t: ^testing.T, arena: ^TestArena) {
	assert(virtual.arena_init_growing(&arena.arena) == nil, "expected an arena")
	{
		context.allocator = virtual.arena_allocator(&arena.arena)
		loadWebP(&arena.webp)
	}
	if !WebP_isLoaded(&arena.webp) && testsAreRequired() {
		testing.expect(t, false, "libwebp is missing (HAYCHAT_REQUIRE_PICTURE_TESTS=1)")
	}
}

@(private = "file")
TestArena_end :: proc(arena: ^TestArena) {
	virtual.arena_destroy(&arena.arena)
}

// HAYCHAT_REQUIRE_PICTURE_TESTS=1 (check.sh) makes a missing libwebp a failure.
@(private = "file")
testsAreRequired :: proc() -> bool {
	return os.get_env("HAYCHAT_REQUIRE_PICTURE_TESTS", context.temp_allocator) == "1"
}

@(private = "file")
expectPixels :: proc(
	t: ^testing.T,
	name: string,
	got: [][4]u8,
	expected: []u8,
	tolerance: int,
	loc := #caller_location,
) {
	if len(got) * 4 != len(expected) {
		testing.expectf(t, false, "%s: %d bytes, not %d", name, len(got) * 4, len(expected), loc = loc)
		return
	}
	for pixel, index in got {
		wanted := expected[index * 4:][:4]
		// The colour behind full transparency means nothing.
		if pixel.a == 0 && wanted[3] == 0 {
			continue
		}
		for channel in 0 ..< 4 {
			if abs(int(pixel[channel]) - int(wanted[channel])) > tolerance {
				testing.expectf(
					t,
					false,
					"%s: pixel %d is %v, not %v",
					name,
					index,
					pixel,
					wanted,
					loc = loc,
				)
				return
			}
		}
	}
}

@(test)
testDecodesOwnPictures :: proc(t: ^testing.T) {
	arena: TestArena
	TestArena_begin(t, &arena)
	defer TestArena_end(&arena)
	context.allocator = virtual.arena_allocator(&arena.arena)
	for test in TEST_PICTURES {
		if test.format == .WebP && !WebP_isLoaded(&arena.webp) {
			continue
		}
		decoded := decodeFile(&arena.webp, test.file, 100, 100)
		testing.expectf(t, decoded.result == .Shown, "%s: %v", test.name, decoded.result)
		testing.expectf(t, decoded.format == test.format, "%s: %v", test.name, decoded.format)
		testing.expectf(t, decoded.animated == test.animated, "%s: animated?", test.name)
		testing.expectf(
			t,
			decoded.realWidth == TEST_WIDTH && decoded.realHeight == TEST_HEIGHT,
			"%s: %d x %d",
			test.name,
			decoded.realWidth,
			decoded.realHeight,
		)
		// An animation's first picture is the first of its expected ones.
		expected := test.expected[:TEST_WIDTH * TEST_HEIGHT * 4]
		expectPixels(t, test.name, decoded.pixels, expected, test.tolerance)
	}
}

@(test)
testTurnsEveryOrientationUpright :: proc(t: ^testing.T) {
	files := [?][]u8 {
		#load("testdata/jpeg-orientation-1.jpg"),
		#load("testdata/jpeg-orientation-2.jpg"),
		#load("testdata/jpeg-orientation-3.jpg"),
		#load("testdata/jpeg-orientation-4.jpg"),
		#load("testdata/jpeg-orientation-5.jpg"),
		#load("testdata/jpeg-orientation-6.jpg"),
		#load("testdata/jpeg-orientation-7.jpg"),
		#load("testdata/jpeg-orientation-8.jpg"),
	}
	arena: TestArena
	TestArena_begin(t, &arena)
	defer TestArena_end(&arena)
	context.allocator = virtual.arena_allocator(&arena.arena)
	for file, index in files {
		name := fmt.tprintf("orientation %d", index + 1)
		header, ok := picture.readHeader(file)
		testing.expectf(t, ok && int(header.orientation) == index + 1, "%s: %v", name, header)
		decoded := decodeFile(&arena.webp, file, 100, 100)
		testing.expectf(
			t,
			decoded.realWidth == TEST_WIDTH && decoded.realHeight == TEST_HEIGHT,
			"%s: %d x %d",
			name,
			decoded.realWidth,
			decoded.realHeight,
		)
		// Pillow's pixels before the JPEG was made, so its own losses are in the tolerance.
		expectPixels(t, name, decoded.pixels, #load("testdata/jpeg-orientation.rgba"), 40)
		// The box is about the upright picture.
		small := decodeFile(&arena.webp, file, 16, 100)
		testing.expectf(t, small.width == 16 && small.height == 12, "%s: small one", name)
	}
}

// PNG and WebP are turned like JPEG, by the rule in client/picture/exif.odin.
@(test)
testTurnsPNGAndWebP :: proc(t: ^testing.T) {
	arena: TestArena
	TestArena_begin(t, &arena)
	defer TestArena_end(&arena)
	context.allocator = virtual.arena_allocator(&arena.arena)
	exif := exifWith(6)
	png: []u8 = #load("testdata/png-rgb.png")
	before, after: [dynamic]u8
	IHDR_END :: 33
	IEND_BYTES :: 12
	append(&before, ..png[:IHDR_END])
	appendPNGChunk(&before, "eXIf", exif[:])
	append(&before, ..png[IHDR_END:])
	append(&after, ..png[:len(png) - IEND_BYTES])
	appendPNGChunk(&after, "eXIf", exif[:])
	append(&after, ..png[len(png) - IEND_BYTES:])
	late := decodeFile(&arena.webp, after[:], 100, 100)
	expectPixels(t, "eXIf after the pixels", late.pixels, #load("testdata/png-rgb.rgba"), 0)
	webP := webPWithEXIF(#load("testdata/webp-lossless.webp"), TEST_WIDTH, TEST_HEIGHT, 6)
	for test in ([?]struct {
			name:     string,
			file:     []u8,
			expected: []u8,
		} {
			{"PNG", before[:], #load("testdata/png-rgb.rgba")},
			{"WebP", webP, #load("testdata/webp-lossless.rgba")},
		}) {
		if test.name == "WebP" && !WebP_isLoaded(&arena.webp) {
			continue
		}
		decoded := decodeFile(&arena.webp, test.file, 100, 100)
		testing.expectf(
			t,
			decoded.realWidth == TEST_HEIGHT && decoded.realHeight == TEST_WIDTH,
			"%s: %d x %d",
			test.name,
			decoded.realWidth,
			decoded.realHeight,
		)
		// A quarter turn to the right.
		expected := make([]u8, len(test.expected))
		for y in 0 ..< TEST_HEIGHT {
			for x in 0 ..< TEST_WIDTH {
				from := (y * TEST_WIDTH + x) * 4
				to := (x * TEST_HEIGHT + TEST_HEIGHT - 1 - y) * 4
				copy(expected[to:][:4], test.expected[from:][:4])
			}
		}
		expectPixels(t, test.name, decoded.pixels, expected, 0)
	}
}

// Every picture of an animation, with every way to clear the one before, three times over.
@(test)
testPlaysGIFs :: proc(t: ^testing.T) {
	arena: TestArena
	TestArena_begin(t, &arena)
	defer TestArena_end(&arena)
	context.allocator = virtual.arena_allocator(&arena.arena)
	for test in TEST_PICTURES {
		if test.format != .GIF {
			continue
		}
		gif: GIF
		testing.expect(t, GIF_open(&gif, test.file, TEST_WIDTH, TEST_HEIGHT), "expected to open")
		bytes := TEST_WIDTH * TEST_HEIGHT * 4
		for round in 0 ..< 3 {
			count := 0
			for GIF_findPicture(&gif) && GIF_drawPicture(&gif) {
				name := fmt.tprintf("%s, round %d, picture %d", test.name, round, count)
				if (count + 1) * bytes <= len(test.expected) {
					expectPixels(t, name, gif.canvas, test.expected[count * bytes:][:bytes], 0)
				}
				count += 1
			}
			testing.expectf(
				t,
				count == len(test.expected) / bytes,
				"%s: %d pictures, not %d",
				test.name,
				count,
				len(test.expected) / bytes,
			)
			GIF_rewind(&gif)
		}
	}
	// 40, 70, 10 and 200 ms: 10 counts as 100.
	gif: GIF
	file: []u8 = #load("testdata/gif-keep.gif")
	_ = GIF_open(&gif, file, TEST_WIDTH, TEST_HEIGHT)
	for wanted in ([?]int{40, 70, 100, 200}) {
		drawn := GIF_findPicture(&gif) && GIF_drawPicture(&gif)
		testing.expectf(t, drawn && gif.delayMS == wanted, "%d ms, not %d", gif.delayMS, wanted)
	}
}

// What the client gets of a GIF: every picture with its time, round after round, and never one that
// is shorter than its beat, whatever the file asks for.
@(test)
testPlaysGIFsForTheClient :: proc(t: ^testing.T) {
	arena: TestArena
	TestArena_begin(t, &arena)
	defer TestArena_end(&arena)
	context.allocator = virtual.arena_allocator(&arena.arena)
	original: []u8 = #load("testdata/gif-keep.gif")
	expected: []u8 = #load("testdata/gif-keep.rgba")
	bytes := TEST_WIDTH * TEST_HEIGHT * 4
	SHORT :: 0xffff // for each picture's time in this test: leave it as it is
	for test in ([?]struct {
			hundredths: int, // every picture's time in the file
			pictures:   []int, // the ones that are sent, of the file's four
			delays:     []int,
		} {
			{SHORT, {0, 1, 2, 3}, {40, 70, 100, 200}},
			// Two at a time: only the later one is seen.
			{2, {1, 3}, {40, 40}},
			{3, {1, 3}, {60, 60}},
			// Nothing, and less than browsers take, are a tenth of a second.
			{0, {0, 1, 2, 3}, {100, 100, 100, 100}},
			{1, {0, 1, 2, 3}, {100, 100, 100, 100}},
			// More than the answer can say.
			{0xfffe, {0, 1, 2, 3}, {65535, 65535, 65535, 65535}},
		}) {
		file := slice.clone(original)
		for offset in 0 ..< len(file) - 8 {
			isControl := file[offset] == 0x21 && file[offset + 1] == 0xf9
			if isControl && file[offset + 2] == 4 && test.hundredths != SHORT {
				file[offset + 4] = u8(test.hundredths)
				file[offset + 5] = u8(test.hundredths >> 8)
			}
		}
		player: GIFPlayer
		answer := GIFPlayer_open(&player, file, 100, 100)
		testing.expectf(
			t,
			answer.result == .Shown && answer.animated && answer.width == TEST_WIDTH,
			"%v",
			answer,
		)
		for index in 0 ..< len(test.pictures) * 3 {
			which := index % len(test.pictures)
			name := fmt.tprintf("%d hundredths, picture %d", test.hundredths, index)
			delayMS, ok := GIFPlayer_next(&player)
			testing.expectf(t, ok && delayMS == test.delays[which], "%s: %d ms", name, delayMS)
			valid := picture.Frame_isValid({u16le(delayMS)})
			testing.expectf(t, valid, "%s: the client would refuse %d ms", name, delayMS)
			seen := expected[test.pictures[which] * bytes:][:bytes]
			expectPixels(t, name, player.pixels, seen, 0)
		}
		GIFPlayer_close(&player)
	}

	// Smaller, as Mode.Show makes the first one.
	player: GIFPlayer
	answer := GIFPlayer_open(&player, original, 13, 13)
	_, ok := GIFPlayer_next(&player)
	still := decodeFile(&arena.webp, original, 13, 13)
	testing.expect(t, ok && answer.width == still.width && answer.height == still.height)
	expectPixels(t, "smaller", player.pixels, slice.to_bytes(still.pixels), 0)

	// What cannot be played.
	large := slice.clone(original)
	large[6], large[7], large[8], large[9] = 0xd1, 0x07, 0xd0, 0x07 // 2001 x 2000
	cutOff := original[:len(original) / 40]
	png: []u8 = #load("testdata/png-rgb.png")
	for test in ([?]struct {
			file:   []u8,
			result: picture.AnswerResult,
		}{{large, .TooLarge}, {cutOff, .Failed}, {png, .Failed}, {original[:5], .Failed}}) {
		refused: GIFPlayer
		result := GIFPlayer_open(&refused, test.file, 100, 100).result
		testing.expectf(t, result == test.result, "%d bytes: %v", len(test.file), result)
	}
}

@(test)
testShrinksByAveraging :: proc(t: ^testing.T) {
	arena: TestArena
	TestArena_begin(t, &arena)
	defer TestArena_end(&arena)
	context.allocator = virtual.arena_allocator(&arena.arena)
	file: []u8 = #load("testdata/png-rgba.png")
	decoded := decodeFile(&arena.webp, file, 13, 13)
	testing.expect(t, decoded.width == 13 && decoded.height == 9, "expected 13 x 9 pixels")
	expectPixels(t, "shrink", decoded.pixels, #load("testdata/shrink.rgba"), 1)

	// The largest sums: a white row and a white column of the greatest length.
	for size in ([?][2]int{{picture.SIDE_MAX, 1}, {1, picture.SIDE_MAX}}) {
		white := make([]u8, size.x * size.y * 4)
		slice.fill(white, 255)
		pixels := Pixels {
			bytes    = white,
			width    = size.x,
			height   = size.y,
			channels = 4,
			depth    = 8,
		}
		target: [1][4]u8
		shrinker: Shrinker
		opened := Shrinker_open(&shrinker, size.x, size.y, 1, 1)
		testing.expect(t, opened, "expected memory")
		Shrinker_shrink(&shrinker, pixels, target[:])
		testing.expectf(t, target[0] == {255, 255, 255, 255}, "%v: %v", size, target[0])
	}
}

@(test)
testRefusesOtherFiles :: proc(t: ^testing.T) {
	arena: TestArena
	TestArena_begin(t, &arena)
	defer TestArena_end(&arena)
	context.allocator = virtual.arena_allocator(&arena.arena)
	expectResult :: proc(
		t: ^testing.T,
		arena: ^TestArena,
		name: string,
		file: []u8,
		result: picture.AnswerResult,
		loc := #caller_location,
	) {
		decoded := decodeFile(&arena.webp, file, 100, 100)
		testing.expectf(
			t,
			decoded.result == result && (decoded.pixels != nil) == (result == .Shown),
			"%s: %v, not %v",
			name,
			decoded.result,
			result,
			loc = loc,
		)
	}
	text :: proc(content: string) -> []u8 {
		return transmute([]u8)content
	}
	expectResult(t, &arena, "nothing", nil, .NotAPicture)
	expectResult(t, &arena, "SVG", text("<svg xmlns='http://www.w3.org/2000/svg'/>"), .NotAPicture)
	expectResult(t, &arena, "TIFF", text("II\x2a\x00\x08\x00\x00\x00"), .NotAPicture)
	expectResult(t, &arena, "BMP", text("BM\x36\x00\x00\x00\x00\x00\x00\x00"), .NotAPicture)
	expectResult(t, &arena, "XCF", text("gimp xcf file\x00"), .NotAPicture)

	// Cut off in the header, and in the pixels.
	for test in TEST_PICTURES {
		if test.format == .WebP && !WebP_isLoaded(&arena.webp) {
			continue
		}
		header, _ := picture.readHeader(test.file)
		showsPart :=
			test.format == .JPEG || test.format == .GIF || header.webPFirstFrame.length > 0
		for length in 0 ..< len(test.file) {
			decoded := decodeFile(&arena.webp, test.file[:length], 100, 100)
			if decoded.result == .Shown && !showsPart {
				// Only the last bytes, which say that nothing follows, may be missing.
				missing := len(test.file) - length
				testing.expectf(t, missing <= 16, "%s shown without %d", test.name, missing)
			}
		}
	}

	// A size that is a lie: refused before anything is decoded.
	png := slice.clone(#load("testdata/png-rgb.png", []u8))
	copy(png[16:], []u8{0, 0, 0x4e, 0x20, 0, 0, 0x4e, 0x20})
	expectResult(t, &arena, "PNG of 20000 x 20000", png, .TooLarge)
	copy(png[16:], []u8{0, 0, 0x0f, 0xa0, 0, 0, 0x0f, 0xa1})
	expectResult(t, &arena, "PNG of 4000 x 4001", png, .TooLarge)
	copy(png[16:], []u8{0, 0, 0x0f, 0xa0, 0, 0, 0x0f, 0xa0})
	expectResult(t, &arena, "PNG that lacks most of 4000 x 4000", png, .Failed)
	copy(png[16:], []u8{0, 0, 0, 0, 0, 0, 0, 24})
	expectResult(t, &arena, "PNG without a width", png, .NotAPicture)
	deep := slice.clone(#load("testdata/png-16bit.png", []u8))
	copy(deep[16:], []u8{0, 0, 0x0f, 0xa0, 0, 0, 0x0f, 0xa0})
	expectResult(t, &arena, "PNG of 4000 x 4000 with 16 bits", deep, .TooLarge)
	gif := slice.clone(#load("testdata/gif-still.gif", []u8))
	copy(gif[6:], []u8{255, 255, 255, 255})
	expectResult(t, &arena, "GIF of 65535 x 65535", gif, .TooLarge)

	// 1 MB of zeros behind a picture of 32 x 24, which has 2.3 KB.
	bomb: [dynamic]u8
	zeros := make([]u8, 1 << 20)
	_ = deflate.compress_zlib(&bomb, zeros)
	bombFile := pngWithData(#load("testdata/png-rgb.png"), bomb[:])
	expectResult(t, &arena, "PNG with too much data", bombFile, .Failed)

	// The kinds of JPEG nobody uses, by their frame's marker, and a frame inside a hierarchy.
	jpegFile: []u8 = #load("testdata/jpeg-444.jpg")
	frame := 0
	for jpegFile[frame] != 0xff || jpegFile[frame + 1] != 0xc0 {
		frame += 1
	}
	for marker in u8(0xc0) ..= 0xcf {
		other := slice.clone(jpegFile)
		other[frame + 1] = marker
		header, ok := picture.readHeader(other)
		usual := marker <= 0xc2
		testing.expectf(t, ok == usual, "JPEG frame %x: %v", marker, header)
	}
	hierarchy: [dynamic]u8
	append(&hierarchy, ..jpegFile[:2])
	append(&hierarchy, 0xff, 0xde, 0, 11, 8, 0, 24, 0, 32, 1, 1, 0x11, 0)
	append(&hierarchy, ..jpegFile[2:])
	expectResult(t, &arena, "hierarchical JPEG", hierarchy[:], .NotAPicture)
}

// The PNG with other pixel data; the checksums are left wrong unless they are read.
@(private = "file")
pngWithData :: proc(file, data: []u8) -> []u8 {
	result: [dynamic]u8
	append(&result, ..file[:33]) // the signature and IHDR
	appendPNGChunk(&result, "IDAT", data)
	appendPNGChunk(&result, "IEND", nil)
	return result[:]
}

@(test)
testDecodesHostileGIFs :: proc(t: ^testing.T) {
	arena: TestArena
	TestArena_begin(t, &arena)
	defer TestArena_end(&arena)
	context.allocator = virtual.arena_allocator(&arena.arena)

	// A picture of 60000 x 60000 on a canvas of 16 x 16, and one that lies outside it.
	for place in ([?][2]u16{{0, 0}, {60000, 60000}}) {
		file: [dynamic]u8
		appendGIFStart(&file, 16, 16)
		appendGIFPicture(&file, place.x, place.y, 60000, 60000)
		append(&file, 0x3b)
		decoded := decodeFile(&arena.webp, file[:], 100, 100)
		testing.expectf(t, decoded.result == .Shown, "picture outside: %v", decoded.result)
	}

	// All of 65535 x 65535 pixels are there, on canvases that show next to nothing of them. That
	// is 1.6 MB of codes and must not cost four billion steps.
	for canvas in ([?][2]u16{{1, 1}, {16, 16}, {1, 16000}, {16000, 1}}) {
		for interlaced in ([?]bool{false, true}) {
			file: [dynamic]u8
			appendGIFStart(&file, canvas.x, canvas.y)
			appendGIFWhitePicture(&file, 0, 0, 65535, 65535, interlaced)
			append(&file, 0x3b)
			started := time.tick_now()
			decoded := decodeFile(&arena.webp, file[:], 16, 16)
			took := time.tick_since(started)
			testing.expectf(t, took < 2 * time.Second, "%v, %v: %v", canvas, interlaced, took)
			white := decoded.result == .Shown
			for pixel in decoded.pixels {
				white &&= pixel == {255, 255, 255, 255}
			}
			testing.expectf(t, white, "%v, %v: %v", canvas, interlaced, decoded.result)
		}
	}

	// A smaller canvas shows the same picture without its right and lower part.
	for test in TEST_PICTURES {
		if test.name != "gif-still" && test.name != "gif-interlaced" {
			continue
		}
		WIDTH, HEIGHT :: 21, 13
		file := slice.clone(test.file)
		copy(file[6:], []u8{WIDTH, 0, HEIGHT, 0})
		expected: [dynamic]u8
		for y in 0 ..< HEIGHT {
			append(&expected, ..test.expected[y * TEST_WIDTH * 4:][:WIDTH * 4])
		}
		decoded := decodeFile(&arena.webp, file, 100, 100)
		expectPixels(t, test.name, decoded.pixels, expected[:], 0)
	}

	// No picture at all, and no size of codes that exists.
	file: [dynamic]u8
	appendGIFStart(&file, 16, 16)
	append(&file, 0x3b)
	testing.expect(t, decodeFile(&arena.webp, file[:], 9, 9).result == .Failed, "no picture")
	pop(&file)
	appendGIFPicture(&file, 0, 0, 16, 16)
	file[len(file) - 5] = 12
	testing.expect(t, decodeFile(&arena.webp, file[:], 9, 9).result == .Shown, "code size 12")

	// A hundred thousand pictures cost one when only the first is shown.
	many: [dynamic]u8
	appendGIFStart(&many, 2000, 2000)
	for _ in 0 ..< 100_000 {
		appendGIFPicture(&many, 0, 0, 1, 1)
	}
	decoded := decodeFile(&arena.webp, many[:], 100, 100)
	testing.expect(t, decoded.result == .Shown && decoded.animated, "expected the first picture")
}

// When there is no memory left the picture fails. The process must not end with an index out of
// bounds, which counts as a file that did harm. Odin's decoders do not expect that even their
// small records are refused, so those succeed here.
@(test)
testFailsWithoutMemory :: proc(t: ^testing.T) {
	arena: TestArena
	TestArena_begin(t, &arena)
	defer TestArena_end(&arena)
	Limited :: struct {
		backing: mem.Allocator,
		left:    int, // allocations that succeed
	}
	allocate :: proc(
		data: rawptr,
		mode: mem.Allocator_Mode,
		size, alignment: int,
		old: rawptr,
		oldSize: int,
		loc := #caller_location,
	) -> (
		[]u8,
		mem.Allocator_Error,
	) {
		limited := (^Limited)(data)
		#partial switch mode {
		case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
			if size >= 1024 || !strings.contains(loc.file_path, "/core/") {
				if limited.left == 0 {
					return nil, .Out_Of_Memory
				}
				limited.left -= 1
			}
		}
		return limited.backing.procedure(
			limited.backing.data,
			mode,
			size,
			alignment,
			old,
			oldSize,
			loc,
		)
	}
	files := [?][]u8 {
		#load("testdata/png-16bit.png"),
		#load("testdata/png-palette-alpha.png"),
		#load("testdata/png-interlaced.png"),
		#load("testdata/jpeg-420.jpg"),
		#load("testdata/jpeg-progressive.jpg"),
		#load("testdata/jpeg-orientation-6.jpg"),
		#load("testdata/gif-previous.gif"),
		#load("testdata/webp-animated-part.webp"),
	}
	for file, index in files {
		if picture.formatOf(file) == .WebP && !WebP_isLoaded(&arena.webp) {
			continue
		}
		succeeded := 0
		for ; succeeded < 1000; succeeded += 1 {
			limited := Limited {
				backing = virtual.arena_allocator(&arena.arena),
				left    = succeeded,
			}
			context.allocator = {allocate, &limited}
			decoded := decodeFile(&arena.webp, file, 13, 13)
			if decoded.result == .Shown {
				break
			}
			testing.expectf(
				t,
				decoded.result == .Failed && decoded.pixels == nil,
				"file %d with %d allocations: %v",
				index,
				succeeded,
				decoded.result,
			)
		}
		testing.expectf(t, succeeded > 2 && succeeded < 1000, "file %d: %d", index, succeeded)
	}
}

@(test)
testRefusesWebPWithoutItsLibrary :: proc(t: ^testing.T) {
	none: WebP
	when ODIN_OS == .Linux {
		testing.expect(t, !WebP_load(&none, "/nonexistent/libwebp.so"), "expected no library")
	}
	file: []u8 = #load("testdata/webp-lossy.webp")
	decoded := decodeFile(&none, file, 100, 100)
	testing.expectf(t, decoded.result == .MissingLibrary, "%v", decoded.result)
	testing.expect(t, decoded.pixels == nil, "expected no pixels")
}
