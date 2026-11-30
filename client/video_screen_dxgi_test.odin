package client

import "core:fmt"
import "core:testing"

// ── Spec ──────────────────────────────────────────────────────────

@(test)
testVideoDXGISpecParsing :: proc(t: ^testing.T) {
	spec, ok := videoParseSourceSpec("screen:dxgi")
	assert(ok, "expected screen:dxgi to parse")
	assert(spec.kind == .ScreenDXGI, fmt.tprintf("expected ScreenDXGI, got %v", spec.kind))
	assert(spec.display == -1, fmt.tprintf("expected the primary display, got %d", spec.display))
	assert(
		spec.fps == VIDEO_SCREEN_FPS_DEFAULT,
		fmt.tprintf("expected the default fps, got %d", spec.fps),
	)

	spec, ok = videoParseSourceSpec("screen:dxgi:2")
	assert(ok && spec.display == 2, fmt.tprintf("expected display 2, got %v %v", ok, spec))
	spec, ok = videoParseSourceSpec("screen:dxgi:0")
	assert(ok && spec.display == 0, fmt.tprintf("expected display 0, got %v %v", ok, spec))
	spec, ok = videoParseSourceSpec("screen:dxgi:1@15")
	assert(ok && spec.display == 1 && spec.fps == 15, fmt.tprintf("got %v %v", ok, spec))
	spec, ok = videoParseSourceSpec("screen:dxgi@5")
	assert(ok && spec.display == -1 && spec.fps == 5, fmt.tprintf("got %v %v", ok, spec))

	bad := []string {
		"screen",
		"screen:",
		"screen:dxgi:",
		"screen:dxgi:-1",
		"screen:dxgi:+1",
		"screen:dxgi:x",
		"screen:dxgi:64",
		"screen:dxgi:1@0",
		"screen:dxgi:1@121",
		"screen:dxgi:1@",
		"screen:dxgi:1@+5",
		"screen:dxgi:1:2",
		"screen:gdi",
		"screen:DXGI",
	}
	for text in bad {
		_, badOK := videoParseSourceSpec(text)
		assert(!badOK, fmt.tprintf("expected %q to be refused", text))
	}
}

@(test)
testVideoDXGISourceOpensOnlyOnWindows :: proc(t: ^testing.T) {
	when ODIN_OS != .Windows {
		spec, _ := videoParseSourceSpec("screen:dxgi:0")
		_, ok, errorText := videoOpenSource(spec, true)
		assert(!ok, "expected screen:dxgi to refuse to open outside Windows")
		assert(
			errorText == VIDEO_SCREEN_DXGI_WINDOWS_ONLY,
			fmt.tprintf("expected the Windows-only reason, got %q", errorText),
		)
		available, reason := videoScreenDXGIAvailable()
		assert(!available && reason != "", "expected DXGI unavailable, with a reason")
		assert(
			videoScreenDefaultBackend() != .DXGI,
			"expected another backend than DXGI outside Windows",
		)
	}
}

// ── Displays ──────────────────────────────────────────────────────

@(private = "file")
testDisplay :: proc(
	handle: uintptr,
	name: string,
	x, y: int,
	primary := false,
) -> VideoDXGIDisplay {
	display := VideoDXGIDisplay {
		handle  = rawptr(handle),
		bounds  = {x, y, 1920, 1080},
		primary = primary,
	}
	for character, index in name {
		display.deviceName[index] = u16(character)
	}
	return display
}

@(test)
testVideoDXGIOrderLikeSDL :: proc(t: ^testing.T) {
	// EnumDisplayMonitors order with the primary third: SDL lists it first, the rest after it
	// in enumeration order.
	displays := []VideoDXGIDisplay {
		testDisplay(0x10, `\\.\DISPLAY2`, -1920, 0),
		testDisplay(0x20, `\\.\DISPLAY3`, 1920, 0),
		testDisplay(0x30, `\\.\DISPLAY1`, 0, 0, true),
		testDisplay(0x40, `\\.\DISPLAY4`, 3840, 0),
	}
	videoDXGIOrderLikeSDL(displays)
	expected := []uintptr{0x30, 0x10, 0x20, 0x40}
	for handle, index in expected {
		assert(
			uintptr(displays[index].handle) == handle,
			fmt.tprintf("display %d: expected %x, got %p", index, handle, displays[index].handle),
		)
	}
	// Already in order, and no primary at all: unchanged.
	videoDXGIOrderLikeSDL(displays)
	assert(uintptr(displays[0].handle) == 0x30, "expected the primary to stay first")
	none := []VideoDXGIDisplay{testDisplay(1, "a", 0, 0), testDisplay(2, "b", 1920, 0)}
	videoDXGIOrderLikeSDL(none)
	assert(uintptr(none[0].handle) == 1 && uintptr(none[1].handle) == 2, "expected no change")
	videoDXGIOrderLikeSDL(nil)
}

@(test)
testVideoDXGIMatchOutput :: proc(t: ^testing.T) {
	outputs := []VideoDXGIDisplay {
		testDisplay(0x30, `\\.\DISPLAY1`, 0, 0),
		testDisplay(0x10, `\\.\DISPLAY2`, -1920, 0),
		testDisplay(0x20, `\\.\DISPLAY3`, 1920, 0),
	}
	outputs[2].adapter = 1

	// By handle, even when the name and position differ.
	target := testDisplay(0x10, `\\.\DISPLAY9`, 5000, 5000)
	index := videoDXGIMatchOutput(outputs, target)
	assert(index == 1, fmt.tprintf("expected the handle to match output 1, got %d", index))

	// A new handle after a reconfiguration: by device name.
	target = testDisplay(0x99, `\\.\DISPLAY3`, 5000, 5000)
	index = videoDXGIMatchOutput(outputs, target)
	assert(index == 2, fmt.tprintf("expected the name to match output 2, got %d", index))

	// No handle, no name: by desktop rectangle.
	target = {bounds = {-1920, 0, 1920, 1080}}
	index = videoDXGIMatchOutput(outputs, target)
	assert(index == 1, fmt.tprintf("expected the rectangle to match output 1, got %d", index))

	// Gone.
	target = testDisplay(0x99, `\\.\DISPLAY7`, 7680, 0)
	index = videoDXGIMatchOutput(outputs, target)
	assert(index == -1, fmt.tprintf("expected no output for a disconnected display, got %d", index))
	index = videoDXGIMatchOutput(nil, target)
	assert(index == -1, "expected no output when none is attached")
}

// ── Rotation ──────────────────────────────────────────────────────

@(test)
testVideoScreenRotation :: proc(t: ^testing.T) {
	// A 3 × 2 scan-out image whose pixels hold their own (x, y).
	WIDTH :: 3
	HEIGHT :: 2
	source: [WIDTH * HEIGHT]u32
	for y in 0 ..< HEIGHT {
		for x in 0 ..< WIDTH {
			source[y * WIDTH + x] = u32(x) | u32(y) << 8 | 0xff00_0000
		}
	}
	for rotation in VideoScreenRotation {
		desktopWidth, desktopHeight := videoScreenRotatedSize(WIDTH, HEIGHT, rotation)
		// Padded strides on both sides.
		destination: [8 * 8]u32
		videoScreenRotateBGRA(
			([^]u8)(&source[0]),
			WIDTH * 4,
			WIDTH,
			HEIGHT,
			([^]u8)(&destination[0]),
			8 * 4,
			rotation,
		)
		for y in 0 ..< HEIGHT {
			for x in 0 ..< WIDTH {
				dx, dy: int
				switch rotation {
				case .Identity:
					dx, dy = x, y
				case .Rotate90:
					dx, dy = desktopWidth - 1 - y, x
				case .Rotate180:
					dx, dy = desktopWidth - 1 - x, desktopHeight - 1 - y
				case .Rotate270:
					dx, dy = y, desktopHeight - 1 - x
				}
				got := destination[dy * 8 + dx]
				assert(
					got == source[y * WIDTH + x],
					fmt.tprintf("%v: pixel %d,%d at %d,%d holds %x", rotation, x, y, dx, dy, got),
				)
			}
		}
		if rotation == .Rotate90 || rotation == .Rotate270 {
			assert(desktopWidth == HEIGHT && desktopHeight == WIDTH, "expected a swapped size")
		} else {
			assert(desktopWidth == WIDTH && desktopHeight == HEIGHT, "expected the same size")
		}
		// Nothing outside the desktop's rectangle was written.
		for y in 0 ..< 8 {
			for x in 0 ..< 8 {
				if x >= desktopWidth || y >= desktopHeight {
					written := destination[y * 8 + x]
					assert(written == 0, fmt.tprintf("%v wrote %d,%d", rotation, x, y))
				}
			}
		}
	}
}

// ── Pointer ───────────────────────────────────────────────────────

@(private = "file")
TEST_POINTER_IMAGE_SIZE :: 8

@(private = "file")
testPointerImage :: proc(image: ^[TEST_POINTER_IMAGE_SIZE * TEST_POINTER_IMAGE_SIZE * 4]u8) {
	for index in 0 ..< TEST_POINTER_IMAGE_SIZE * TEST_POINTER_IMAGE_SIZE {
		image[index * 4 + 0] = 0x10
		image[index * 4 + 1] = 0x20
		image[index * 4 + 2] = 0x30
		image[index * 4 + 3] = 0x77
	}
}

@(private = "file")
testPointerPixel :: proc(image: []u8, x, y: int) -> [4]u8 {
	offset := (y * TEST_POINTER_IMAGE_SIZE + x) * 4
	return {image[offset], image[offset + 1], image[offset + 2], image[offset + 3]}
}

@(test)
testVideoPointerMonochrome :: proc(t: ^testing.T) {
	// A 4 × 1 pointer: AND 0011, XOR 0101 → black, white, screen, inverted screen.
	data := [2]u8{0b0011_0000, 0b0101_0000}
	shape := VideoPointerShape {
		type   = .Monochrome,
		width  = 4,
		height = 2,
		pitch  = 1,
		data   = data[:],
	}
	image: [TEST_POINTER_IMAGE_SIZE * TEST_POINTER_IMAGE_SIZE * 4]u8
	testPointerImage(&image)
	overlay: VideoPointerOverlay
	defer VideoPointerOverlay_destroy(&overlay)
	VideoPointerOverlay_draw(&overlay, &image[0], TEST_POINTER_IMAGE_SIZE * 4, 8, 8, shape, 2, 3)
	expected := [4][4]u8 {
		{0, 0, 0, 0x77},
		{255, 255, 255, 0x77},
		{0x10, 0x20, 0x30, 0x77},
		{0xef, 0xdf, 0xcf, 0x77},
	}
	for want, column in expected {
		got := testPointerPixel(image[:], 2 + column, 3)
		assert(got == want, fmt.tprintf("column %d: expected %v, got %v", column, want, got))
	}
	untouched := testPointerPixel(image[:], 2, 4)
	assert(untouched == {0x10, 0x20, 0x30, 0x77}, "expected the row below untouched")

	// Restoring puts the picture back as it was.
	VideoPointerOverlay_restore(&overlay, &image[0], TEST_POINTER_IMAGE_SIZE * 4)
	for column in 0 ..< 4 {
		got := testPointerPixel(image[:], 2 + column, 3)
		assert(
			got == {0x10, 0x20, 0x30, 0x77},
			fmt.tprintf("column %d not restored: %v", column, got),
		)
	}
}

@(test)
testVideoPointerColorAndMaskedColor :: proc(t: ^testing.T) {
	// 2 × 1 colour pointer: opaque red, half transparent white.
	color := [8]u8{0, 0, 255, 255, 255, 255, 255, 128}
	shape := VideoPointerShape {
		type   = .Color,
		width  = 2,
		height = 1,
		pitch  = 8,
		data   = color[:],
	}
	image: [TEST_POINTER_IMAGE_SIZE * TEST_POINTER_IMAGE_SIZE * 4]u8
	testPointerImage(&image)
	overlay: VideoPointerOverlay
	defer VideoPointerOverlay_destroy(&overlay)
	VideoPointerOverlay_draw(&overlay, &image[0], TEST_POINTER_IMAGE_SIZE * 4, 8, 8, shape, 0, 0)
	got := testPointerPixel(image[:], 0, 0)
	assert(got == {0, 0, 255, 0x77}, fmt.tprintf("expected opaque red, got %v", got))
	got = testPointerPixel(image[:], 1, 0)
	// 255 * 128/255 + 0x10 * 127/255, rounded.
	assert(got == {136, 144, 152, 0x77}, fmt.tprintf("expected a half blend, got %v", got))

	// Masked colour: alpha 0 replaces, alpha 0xFF XORs.
	masked := [8]u8{0x01, 0x02, 0x03, 0x00, 0xff, 0xff, 0xff, 0xff}
	shape = {
		type   = .MaskedColor,
		width  = 2,
		height = 1,
		pitch  = 8,
		data   = masked[:],
	}
	testPointerImage(&image)
	VideoPointerOverlay_forget(&overlay)
	VideoPointerOverlay_draw(&overlay, &image[0], TEST_POINTER_IMAGE_SIZE * 4, 8, 8, shape, 6, 7)
	got = testPointerPixel(image[:], 6, 7)
	assert(got == {0x01, 0x02, 0x03, 0x77}, fmt.tprintf("expected the colour, got %v", got))
	got = testPointerPixel(image[:], 7, 7)
	assert(got == {0xef, 0xdf, 0xcf, 0x77}, fmt.tprintf("expected the inverse, got %v", got))
}

@(test)
testVideoPointerClipsAndMoves :: proc(t: ^testing.T) {
	// A 4 × 4 opaque black pointer, partly off each edge, then moved: the previous spot is put
	// back before the next one is drawn.
	color: [4 * 4 * 4]u8
	for index in 0 ..< 16 {
		color[index * 4 + 3] = 255
	}
	shape := VideoPointerShape {
		type   = .Color,
		width  = 4,
		height = 4,
		pitch  = 16,
		data   = color[:],
	}
	image: [TEST_POINTER_IMAGE_SIZE * TEST_POINTER_IMAGE_SIZE * 4]u8
	testPointerImage(&image)
	overlay: VideoPointerOverlay
	defer VideoPointerOverlay_destroy(&overlay)
	stride := TEST_POINTER_IMAGE_SIZE * 4
	positions := [][2]int{{-2, -2}, {6, 6}, {-10, 3}, {3, 20}, {2, 2}}
	for position in positions {
		VideoPointerOverlay_draw(&overlay, &image[0], stride, 8, 8, shape, position.x, position.y)
		for y in 0 ..< 8 {
			for x in 0 ..< 8 {
				inside :=
					x >= position.x &&
					x < position.x + 4 &&
					y >= position.y &&
					y < position.y + 4
				want := inside ? [4]u8{0, 0, 0, 0x77} : [4]u8{0x10, 0x20, 0x30, 0x77}
				got := testPointerPixel(image[:], x, y)
				assert(got == want, fmt.tprintf("at %v: pixel %d,%d is %v", position, x, y, got))
			}
		}
	}
}

@(test)
testVideoPointerShapeValidation :: proc(t: ^testing.T) {
	data: [64]u8
	valid := VideoPointerShape {
		type   = .Color,
		width  = 4,
		height = 4,
		pitch  = 16,
		data   = data[:],
	}
	assert(videoPointerShapeValid(valid), "expected a whole 4 × 4 colour shape to be valid")
	short := valid
	short.data = data[:63]
	assert(!videoPointerShapeValid(short), "expected a shape with too little data refused")
	narrow := valid
	narrow.pitch = 15
	assert(!videoPointerShapeValid(narrow), "expected a pitch below the row refused")
	odd := VideoPointerShape {
		type   = .Monochrome,
		width  = 8,
		height = 3,
		pitch  = 1,
		data   = data[:],
	}
	assert(!videoPointerShapeValid(odd), "expected a monochrome shape of odd height refused")
	unknown := valid
	unknown.type = VideoPointerShapeType(3)
	assert(!videoPointerShapeValid(unknown), "expected an unknown type refused")

	// An invalid shape is not drawn, and nothing is saved.
	image: [TEST_POINTER_IMAGE_SIZE * TEST_POINTER_IMAGE_SIZE * 4]u8
	testPointerImage(&image)
	overlay: VideoPointerOverlay
	defer VideoPointerOverlay_destroy(&overlay)
	VideoPointerOverlay_draw(&overlay, &image[0], TEST_POINTER_IMAGE_SIZE * 4, 8, 8, short, 0, 0)
	assert(!overlay.active, "expected nothing drawn for an invalid shape")
	intact := testPointerPixel(image[:], 0, 0) == {0x10, 0x20, 0x30, 0x77}
	assert(intact, "expected the picture intact")
}

// ── Capture checks' BMP ─────────────────────────────────────────────

@(test)
testVideoEncodeFrameBMP :: proc(t: ^testing.T) {
	// 2 × 2 BGRx: the BMP is bottom-up, so the second row comes first.
	pixels := [16]u8{1, 2, 3, 0, 4, 5, 6, 0, 7, 8, 9, 0, 10, 11, 12, 0}
	frame := VideoSourceFrame {
		format  = .BGRX,
		width   = 2,
		height  = 2,
		planes  = {&pixels[0], nil, nil},
		strides = {8, 0, 0},
	}
	bytes, ok := videoEncodeFrameBMP(frame)
	defer delete(bytes)
	assert(ok, "expected a BMP")
	assert(len(bytes) == 54 + 16, fmt.tprintf("expected 70 bytes, got %d", len(bytes)))
	assert(bytes[0] == 'B' && bytes[1] == 'M', "expected the BM signature")
	assert(bytes[2] == 70 && bytes[10] == 54 && bytes[18] == 2 && bytes[22] == 2, "bad header")
	assert(bytes[28] == 32, fmt.tprintf("expected 32 bits per pixel, got %d", bytes[28]))
	first := [4]u8{bytes[54], bytes[55], bytes[56], bytes[57]}
	assert(first == {7, 8, 9, 255}, fmt.tprintf("expected the bottom row first, got %v", first))

	// RGBx swaps to BGR.
	frame.format = .RGBX
	swapped, swappedOK := videoEncodeFrameBMP(frame)
	defer delete(swapped)
	assert(swappedOK && swapped[54] == 9 && swapped[56] == 7, "expected red and blue swapped")

	// NV12 (the portal's, for --screen-check): limited-range white, then pure blue's chroma.
	luma := [4]u8{235, 235, 235, 235}
	chroma := [2]u8{128, 128}
	nv12 := VideoSourceFrame {
		format  = .NV12,
		width   = 2,
		height  = 2,
		planes  = {&luma[0], &chroma[0], nil},
		strides = {2, 2, 0},
	}
	white, whiteOK := videoEncodeFrameBMP(nv12)
	defer delete(white)
	assert(whiteOK, "expected NV12 to convert")
	whitePixel := [4]u8{white[54], white[55], white[56], white[57]}
	assert(whitePixel == {255, 255, 255, 255}, fmt.tprintf("expected white, got %v", whitePixel))
	luma = {41, 41, 41, 41}
	chroma = {240, 110}
	blue, blueOK := videoEncodeFrameBMP(nv12)
	defer delete(blue)
	bluePixel := [3]u8{blue[54], blue[55], blue[56]}
	assert(
		blueOK && bluePixel[0] > 230 && bluePixel[1] < 30 && bluePixel[2] < 30,
		fmt.tprintf("expected blue (BGR), got %v", bluePixel),
	)
	frame.format = .YUY2
	_, unknownOK := videoEncodeFrameBMP(frame)
	assert(!unknownOK, "expected YUY2 refused")
}
