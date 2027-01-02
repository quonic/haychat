#+build linux
package screencast

// The wrapper's conversion of pictures with 10 bits per colour (#429), from
// HAYCHAT_SCREENCAST_LIBRARY as check.sh builds it. The negotiation of these formats is
// dev/screencast-pipewire-check.sh's.

import "core:testing"

// PipeWire's numbers of these formats (enum spa_video_format).
@(private = "file")
SPA_BGRx :: 8
@(private = "file")
SPA_xRGB_210LE :: 80
@(private = "file")
SPA_xBGR_210LE :: 81
@(private = "file")
SPA_ARGB_210LE :: 84
@(private = "file")
SPA_ABGR_210LE :: 85

@(private = "file")
TenBitOrder :: struct {
	spaFormat: u32,
	// How far up in the pixel the colour is.
	red:       uint,
	blue:      uint,
	want:      PixelFormat,
}

@(private = "file")
TEN_BIT_ORDERS := [?]TenBitOrder {
	{spaFormat = SPA_xRGB_210LE, red = 20, blue = 0, want = .BGRX},
	{spaFormat = SPA_xBGR_210LE, red = 0, blue = 20, want = .RGBX},
	{spaFormat = SPA_ARGB_210LE, red = 20, blue = 0, want = .BGRX},
	{spaFormat = SPA_ABGR_210LE, red = 0, blue = 20, want = .RGBX},
}

@(test)
testTenBitPictureIsBroughtDownToEight :: proc(t: ^testing.T) {
	if !screencastTestPrerequisite(t, pipewireLoad(), PIPEWIRE_LIBRARY_NAME) {
		return
	}
	// 10 bits and the 8 they become: the ends, the middle, and both sides of a step.
	LEVELS :: [?][2]u32{{0, 0}, {3, 0}, {4, 1}, {511, 127}, {512, 128}, {1019, 254}, {1023, 255}}
	levels := LEVELS
	// More pixels than a vector register holds and not a multiple of it, in two rows with
	// room after each that must stay as it is.
	WIDTH :: 37
	STRIDE :: WIDTH * 4 + 12
	UNTOUCHED :: 0xa5
	for order in TEN_BIT_ORDERS {
		source, destination: [STRIDE * 2]u8
		for &value in destination {
			value = UNTOUCHED
		}
		for y in 0 ..< 2 {
			for x in 0 ..< WIDTH {
				red, green, blue := tenBitLevels(levels[:], x, y)
				// The two highest bits (alpha, or nothing) must not reach a colour.
				pixel := u32(x % 4) << 30 | red[0] << order.red | green[0] << 10
				pixel |= blue[0] << order.blue
				bytes := transmute([4]u8)u32le(pixel)
				copy(source[y * STRIDE + x * 4:], bytes[:])
			}
		}
		format := pipewireLibrary.symbols.convert_10_bit(
			order.spaFormat,
			&destination[0],
			STRIDE,
			&source[0],
			STRIDE,
			WIDTH,
			2,
		)
		testing.expect_value(t, format, order.want)
		for y in 0 ..< 2 {
			for x in 0 ..< WIDTH {
				red, green, blue := tenBitLevels(levels[:], x, y)
				want := [4]u8{u8(blue[1]), u8(green[1]), u8(red[1]), 255}
				if order.want == .RGBX {
					want = {want[2], want[1], want[0], 255}
				}
				got: [4]u8
				copy(got[:], destination[y * STRIDE + x * 4:][:4])
				testing.expectf(
					t,
					got == want,
					"format %d, pixel %d,%d: got %v, want %v",
					order.spaFormat,
					x,
					y,
					got,
					want,
				)
			}
			for value in destination[y * STRIDE + WIDTH * 4:][:STRIDE - WIDTH * 4] {
				testing.expect_value(t, value, UNTOUCHED)
			}
		}
	}
}

@(test)
testOtherFormatsAreNotConverted :: proc(t: ^testing.T) {
	if !screencastTestPrerequisite(t, pipewireLoad(), PIPEWIRE_LIBRARY_NAME) {
		return
	}
	source := [4]u8{1, 2, 3, 4}
	destination: [4]u8
	format := pipewireLibrary.symbols.convert_10_bit(
		SPA_BGRx,
		&destination[0],
		4,
		&source[0],
		4,
		1,
		1,
	)
	testing.expect_value(t, format, PixelFormat.None)
	testing.expect_value(t, destination, [4]u8{})
}

// The levels of one pixel, different for each colour so that a swapped order shows.
@(private = "file")
tenBitLevels :: proc(levels: [][2]u32, x, y: int) -> (red, green, blue: [2]u32) {
	at := x + y * 3
	return levels[at % len(levels)],
		levels[(at / 2 + 2) % len(levels)],
		levels[(at / 3 + 4) % len(levels)]
}
