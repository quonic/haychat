#+test
package picture

// The header reader sees every file before anything else does, and Answer_isValid everything a
// decoder says, so both are tried with what they should never get. That every client reads the same
// turn from a file is in picture_test.odin, with the cleaning.

import "core:math/rand"
import "core:slice"
import "core:testing"

@(private = "file")
TestFile :: struct {
	name:   string,
	file:   []u8,
	header: Header,
}

@(private = "file")
TEST_FILES := [?]TestFile {
	{
		"PNG",
		#load("../../picture-decoder/testdata/png-interlaced.png"),
		{format = .PNG, width = 32, height = 24, orientation = 1, pixelsMax = PIXELS_MAX},
	},
	{
		"GIF",
		#load("../../picture-decoder/testdata/gif-keep.gif"),
		{format = .GIF, width = 32, height = 24, orientation = 1, pixelsMax = PIXELS_MAX},
	},
	{
		"JPEG",
		#load("../../picture-decoder/testdata/jpeg-progressive.jpg"),
		{format = .JPEG, width = 32, height = 24, orientation = 1, pixelsMax = PHOTO_PIXELS_MAX},
	},
	{
		"JPEG with ink",
		#load("../../picture-decoder/testdata/jpeg-cmyk.jpg"),
		{format = .JPEG, width = 32, height = 24, orientation = 1, pixelsMax = PIXELS_MAX},
	},
	{
		"PNG with 16 bits",
		#load("../../picture-decoder/testdata/png-16bit.png"),
		{format = .PNG, width = 32, height = 24, orientation = 1, pixelsMax = DEEP_PIXELS_MAX},
	},
	{
		"turned JPEG",
		#load("../../picture-decoder/testdata/jpeg-orientation-6.jpg"),
		{format = .JPEG, width = 24, height = 32, orientation = 6, pixelsMax = PHOTO_PIXELS_MAX},
	},
	{
		"lossy WebP",
		#load("../../picture-decoder/testdata/webp-lossy.webp"),
		{format = .WebP, width = 32, height = 24, orientation = 1, pixelsMax = PHOTO_PIXELS_MAX},
	},
	{
		"lossy WebP with alpha",
		#load("../../picture-decoder/testdata/webp-lossy-alpha.webp"),
		{format = .WebP, width = 32, height = 24, orientation = 1, pixelsMax = PHOTO_PIXELS_MAX},
	},
	{
		"lossless WebP",
		#load("../../picture-decoder/testdata/webp-lossless.webp"),
		{format = .WebP, width = 32, height = 24, orientation = 1, pixelsMax = PIXELS_MAX},
	},
	{
		"animated WebP",
		#load("../../picture-decoder/testdata/webp-animated.webp"),
		{format = .WebP, width = 32, height = 24, orientation = 1, pixelsMax = PIXELS_MAX},
	},
}

@(test)
testReadsHeaders :: proc(t: ^testing.T) {
	for test in TEST_FILES {
		header, ok := readHeader(test.file)
		if frame := header.webPFirstFrame; frame.length > 0 {
			testing.expect(t, test.name == "animated WebP", test.name)
			testing.expect(t, frame.width == 32 && frame.height == 24, "expected the whole canvas")
			testing.expect(
				t,
				frame.start > 0 && frame.start + frame.length <= len(test.file),
				"expected the frame inside the file",
			)
			header.webPFirstFrame = {}
			header.pixelsMax = PIXELS_MAX
		}
		testing.expectf(t, ok && header == test.header, "%s: %v %v", test.name, ok, header)
	}
	width, height := Header_shownSize({width = 24, height = 32, orientation = 6})
	testing.expect(t, width == 32 && height == 24, "expected the sides swapped")
	_, ok := readHeader(nil)
	testing.expect(t, !ok, "expected nothing from no file")
}

// What a message states about its picture: the size as shown, read from a file on the disk, with
// its details and without them.
@(test)
testShownSizeComesFromTheFileAsItIsSent :: proc(t: ^testing.T) {
	for test in ([?]struct {
			name:          string,
			file:          []u8,
			width, height: int,
		} {
			{"photo.jpg", #load("testdata/photo.jpg"), 16, 24}, // turned
			{"photo.clean.jpg", #load("testdata/photo.clean.jpg"), 16, 24},
			{"photo.png", #load("testdata/photo.png"), 16, 24}, // turned
			{"photo.clean.png", #load("testdata/photo.clean.png"), 16, 24},
			{"photo.webp", #load("testdata/photo.webp"), 16, 24}, // turned
			{"photo.clean.webp", #load("testdata/photo.clean.webp"), 16, 24},
			{"animated.gif", #load("testdata/animated.gif"), 24, 16},
			{"progressive.jpg", #load("testdata/progressive.jpg"), 24, 16}, // upside down
		}) {
		file := test.file
		width, height, ok := shownSizeFrom(sourceFromBytes(&file))
		testing.expectf(
			t,
			ok && width == test.width && height == test.height,
			"%s: %v %d x %d",
			test.name,
			ok,
			width,
			height,
		)
		file = file[:9]
		_, _, ok = shownSizeFrom(sourceFromBytes(&file))
		testing.expectf(t, !ok, "expected no size from the start of %s", test.name)
	}
	unreadable := Source {
		size = 1000,
		readAt = proc(_: rawptr, _: []u8, _: u64) -> bool {return false},
	}
	_, _, ok := shownSizeFrom(unreadable)
	testing.expect(t, !ok, "expected no size from a file that cannot be read")
}

@(test)
testStatedSizesOverTheLimits :: proc(t: ^testing.T) {
	testing.expect(t, !sizeIsOverLimits(0, 0), "expected no size to be no reason")
	testing.expect(t, !sizeIsOverLimits(5000, 5000), "expected 25 megapixels to be fine")
	testing.expect(t, sizeIsOverLimits(5000, 5001), "expected more to be too many")
	testing.expect(t, !sizeIsOverLimits(1, SIDE_MAX), "expected the longest side to be fine")
	testing.expect(t, sizeIsOverLimits(1, SIDE_MAX + 1), "expected a longer one to be too long")
	testing.expect(t, sizeIsOverLimits(SIDE_MAX + 1, 1), "expected a wider one to be too wide")
	testing.expect(t, sizeIsOverLimits(65_535, 65_535), "expected the largest to be too large")
}

// Every file cut off everywhere, and 200,000 files with wrong bytes. What it answers does not
// matter; an index outside the file would end the test.
@(test)
testHeaderReaderSurvivesAnything :: proc(t: ^testing.T) {
	for test in TEST_FILES {
		for length in 0 ..= len(test.file) {
			// A copy of that length, so that reading further is outside it.
			file := slice.clone(test.file[:length])
			_, _ = readHeader(file)
			delete(file)
		}
	}
	for _ in 0 ..< 200_000 {
		test := rand.choice(TEST_FILES[:])
		storage: [256]u8
		file := storage[:min(len(test.file), 1 + rand.int_max(len(storage)))]
		copy(file, test.file)
		for _ in 0 ..= rand.int_max(6) {
			position := rand.int_max(len(file))
			file[position] = rand.choice([]u8{0, 1, 0x7f, 0x80, 0xff, u8(rand.uint32())})
		}
		header, ok := readHeader(file)
		if ok {
			testing.expectf(t, header.width > 0 && header.height > 0, "%v", header)
			frame := header.webPFirstFrame
			testing.expectf(
				t,
				frame.start >= 0 && frame.start + frame.length <= len(file),
				"%v leaves the file of %d bytes",
				frame,
				len(file),
			)
		}
	}
}

@(test)
testLimits :: proc(t: ^testing.T) {
	expect :: proc(
		t: ^testing.T,
		width, height, pixelsMax: int,
		mode: Mode,
		within: bool,
		loc := #caller_location,
	) {
		header := Header {
			width     = width,
			height    = height,
			pixelsMax = pixelsMax,
		}
		testing.expect(t, Header_isWithinLimits(header, mode) == within, loc = loc)
	}
	expect(t, 4000, 4000, PIXELS_MAX, .Show, true)
	expect(t, 4000, 4001, PIXELS_MAX, .Show, false)
	expect(t, 5712, 4284, PHOTO_PIXELS_MAX, .Show, true) // a phone's 24 megapixels
	expect(t, 5000, 5000, PHOTO_PIXELS_MAX, .Show, true)
	expect(t, 5000, 5001, PHOTO_PIXELS_MAX, .Show, false)
	expect(t, 3840, 2160, DEEP_PIXELS_MAX, .Show, true) // a screen with more than 8 bits
	expect(t, 3000, 3001, DEEP_PIXELS_MAX, .Show, false)
	expect(t, SIDE_MAX, 1, PHOTO_PIXELS_MAX, .Show, true)
	expect(t, 1, SIDE_MAX + 1, PHOTO_PIXELS_MAX, .Show, false)
	expect(t, max(int), max(int), PHOTO_PIXELS_MAX, .Show, false)
	expect(t, 2000, 2000, PIXELS_MAX, .Play, true)
	expect(t, 2000, 2001, PIXELS_MAX, .Play, false)
}

@(test)
testFitsIntoBoxes :: proc(t: ^testing.T) {
	for test in ([?][6]int {
			{100, 50, 400, 300, 100, 50}, // it never grows
			{4000, 3000, 400, 300, 400, 300},
			{4000, 1000, 400, 300, 400, 100},
			{1000, 4000, 400, 300, 75, 300},
			{SIDE_MAX, 1, 400, 300, 400, 1},
			{1, SIDE_MAX, 400, 300, 1, 300},
			{5000, 5000, 1, 1, 1, 1},
		}) {
		width, height := fitInBox(test[0], test[1], test[2], test[3])
		testing.expectf(t, width == test[4] && height == test[5], "%v: %d x %d", test, width, height)
	}
}

@(test)
testBelievesOnlyValidBlocks :: proc(t: ^testing.T) {
	good := Answer {
		magic      = u32le(MAGIC),
		format     = u8(Format.PNG),
		realWidth  = 4000,
		realHeight = 3000,
		width      = 400,
		height     = 300,
	}
	testing.expect(t, Answer_isValid(good, 400, 300), "expected a good answer to pass")
	testing.expect(t, !Answer_isValid(good, 399, 300), "expected none wider than the box")
	testing.expect(t, !Answer_isValid(good, 400, 299), "expected none higher than the box")
	for index in 0 ..< 9 {
		bad := good
		switch index {
		case 0:
			bad.magic += 1
		case 1:
			bad.magic += 1 << 24
		case 2:
			bad.result = u8(max(AnswerResult)) + 1
		case 3:
			bad.format = u8(max(Format)) + 1
		case 4:
			bad.animated = 2
		case 5:
			bad.width = 0
		case 6:
			bad.height = 0
		case 7:
			bad.realWidth = SIDE_MAX + 1
		case 8:
			bad.realHeight = 0
		}
		testing.expectf(t, !Answer_isValid(bad, 400, 300), "expected %v refused", bad)
	}
	failed := Answer {
		magic  = u32le(MAGIC),
		result = u8(AnswerResult.Failed),
	}
	testing.expect(t, Answer_isValid(failed, 400, 300), "a refusal needs no size")

	testing.expect(t, !magicIsOfOtherVersion(u32le(MAGIC)), "ours is no other version")
	testing.expect(t, magicIsOfOtherVersion(u32le(MAGIC + 1 << 24)), "expected another version")
	testing.expect(t, !magicIsOfOtherVersion(0), "expected nonsense to be no version")

	for delayMS in ([?]u16le{ANIMATION_BEAT_MS, 100, 65535}) {
		testing.expectf(t, Frame_isValid({delayMS}), "expected %d ms to pass", delayMS)
	}
	for delayMS in ([?]u16le{0, 1, ANIMATION_BEAT_MS - 1}) {
		testing.expectf(t, !Frame_isValid({delayMS}), "expected %d ms refused", delayMS)
	}

	request := Request {
		magic      = u32le(MAGIC),
		boxWidth   = BOX_SIDE_MAX,
		boxHeight  = 1,
		fileLength = FILE_BYTES_MAX,
	}
	testing.expect(t, Request_isValid(request), "expected a good request to pass")
	request.fileLength += 1
	testing.expect(t, !Request_isValid(request), "expected too long a file refused")
	request.fileLength = 1
	request.boxWidth += 1
	testing.expect(t, !Request_isValid(request), "expected too large a box refused")
}
