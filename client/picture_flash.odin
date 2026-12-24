package client

// Whether a playing GIF flashes (#142): pictures that change between dark and bright many times a
// second can cause a seizure in people with photosensitive epilepsy. The rule is that of WCAG 2.2,
// 2.3.1 (https://www.w3.org/WAI/WCAG22/Understanding/three-flashes-or-below-threshold.html): not
// more than three flashes within any second on more than a quarter of any ten degrees of what
// somebody sees. It is asked before a picture is shown, so the fourth flash is never seen.
//
// A flash is a change of the brightness one way and back, by a tenth of the brightest there is or
// more, where the darker side is not bright itself; or the same to and from a strong red. Each
// pixel is followed by itself, because whatever is taken together, such as the mean of an area, can
// be kept still by what changes in it the other way. Pixels flash at once when each of them has
// changed too often in the same second, also when they do not change in the same picture.
//
// So what moves fast and has strong edges flashes too, such as text that scrolls by several pixels
// a picture. WCAG leaves out fine patterns like noise; this does not.

import "core:math"
import "core:math/rand"
import "core:mem"
import "core:simd"
import "core:slice"
import "core:time"

PICTURE_FLASHES_MAX :: 3
PICTURE_FLASH_TIME :: time.Second
// What WCAG takes for ten degrees of what somebody sees, in points, and how much of it is too much.
PICTURE_FLASH_FIELD :: [2]f32{341, 256}
PICTURE_FLASH_AREA :: 341 * 256 / 4
// Of a picture with more pixels, one is followed in each square of 2 x 2, 3 x 3 and so on, chosen
// by chance: a sender who knew which could keep those still.
PICTURE_FLASH_PIXELS_MAX :: 1 << 18
// The width and height of the tiles in which flashing pixels are counted, in points. A field covers
// one more each way than it is large, so that no field between them has more.
@(private = "file")
PICTURE_FLASH_TILE :: 8

@(private = "file")
PictureFlashSignal :: enum u8 {
	Brightness, // relative luminance
	Red, // WCAG's R - G - B where red is at least 80 % of the colour, else 0
}

// In 256ths, rounded so that nothing is missed: the values are rounded down.
@(private = "file")
PictureFlashRule :: struct {
	change:  u8, // the least that counts
	darkest: u8, // the most that the darker side may be
}

@(private = "file")
PICTURE_FLASH_RULES :: [PictureFlashSignal]PictureFlashRule {
	.Brightness = {change = 25, darkest = 204}, // 0.1 and 0.8
	.Red        = {change = 16, darkest = 255}, // 20 / 320, and any
}

// Pixels are followed 16 at a time, which takes a third of the time.
@(private = "file")
PICTURE_FLASH_LANES :: 16
@(private = "file")
PictureFlashValues :: #simd[PICTURE_FLASH_LANES]u8
@(private = "file")
PictureFlashBits :: #simd[PICTURE_FLASH_LANES]u32

// One signal of 16 pixels.
@(private = "file")
PictureFlashTrack :: struct {
	// In which of the last pictures it changed, the newest in the lowest bit. PICTURE_PLAY_BEAT
	// lets at most 31 into a second.
	changes: PictureFlashBits,
	// The darkest and the brightest since the last change; the next one is measured from there.
	low:     PictureFlashValues,
	high:    PictureFlashValues,
	// Which way the last change went: all bits or none.
	wasUp:   PictureFlashValues,
	wasDown: PictureFlashValues,
}

@(private = "file")
PictureFlashPixels :: struct {
	indices: [PICTURE_FLASH_LANES]u32, // in the picture
	tracks:  [PictureFlashSignal]PictureFlashTrack,
}

PictureFlashes :: struct {
	columns:    int, // of the pixels that are followed
	rows:       int,
	pixels:     []PictureFlashPixels, // row by row; the last lanes may be left over
	shown:      [31]time.Tick, // when the pictures before were, the newest first
	shownCount: int,
	tiles:      [dynamic]u32, // PictureFlashes_mostInAField's
	linear:     [256]u32, // of a colour's byte, up to 65535
}

// Forgets everything, for another GIF.
PictureFlashes_destroy :: proc(flashes: ^PictureFlashes) {
	bytes := slice.to_bytes(flashes.pixels)
	mem.zero_explicit(raw_data(bytes), len(bytes)) // it is made of the last picture
	delete(flashes.pixels)
	delete(flashes.tiles)
	flashes^ = {}
}

// How much would flash too often, in square points, in the ten degrees of the picture where the
// most does, if these pixels (width * height, RGBA) were shown now, drawn as large as this (in
// points). They count as shown from here on. Every picture of a GIF has the same width and height.
PictureFlashes_add :: proc(
	flashes: ^PictureFlashes,
	pixels: []u8,
	width, height: int,
	drawn: [2]f32,
	now: time.Tick,
) -> f32 {
	first := len(flashes.pixels) == 0
	if first {
		PictureFlashes_init(flashes, width, height)
	}
	// Which bits of PictureFlashTrack.changes are of the last second.
	recent := u32(1)
	for shown, index in flashes.shown[:flashes.shownCount] {
		if time.tick_diff(shown, now) < PICTURE_FLASH_TIME {
			recent |= 2 << uint(index)
		}
	}
	copy(flashes.shown[1:], flashes.shown[:])
	flashes.shown[0] = now
	flashes.shownCount = min(flashes.shownCount + 1, len(flashes.shown))

	columns, rows := flashes.columns, flashes.rows
	tileColumns := clamp(int(math.ceil(drawn.x / PICTURE_FLASH_TILE)), 1, columns)
	tileRows := clamp(int(math.ceil(drawn.y / PICTURE_FLASH_TILE)), 1, rows)
	// One more each way, for the sums.
	resize(&flashes.tiles, (tileColumns + 1) * (tileRows + 1))
	slice.zero(flashes.tiles[:])
	flashing := false
	rules := PICTURE_FLASH_RULES
	for &group, number in flashes.pixels {
		values := PictureFlashes_read(flashes, pixels, group.indices)
		tooMany: PictureFlashBits
		for &track, signal in group.tracks {
			if first {
				track.low, track.high = values[signal], values[signal]
				continue
			}
			PictureFlashTrack_add(&track, values[signal], rules[signal])
			// A flash is two changes.
			count := simd.count_ones(track.changes & PictureFlashBits(recent))
			tooMany |= simd.lanes_gt(count, PictureFlashBits(PICTURE_FLASHES_MAX * 2))
		}
		if simd.reduce_or(tooMany) == 0 {
			continue
		}
		for pixelFlashes, lane in simd.to_array(tooMany) {
			index := number * PICTURE_FLASH_LANES + lane
			if pixelFlashes == 0 || index >= columns * rows {
				continue
			}
			flashing = true
			column, row := index % columns, index / columns
			tile := [2]int{column * tileColumns / columns, row * tileRows / rows}
			flashes.tiles[(tile.y + 1) * (tileColumns + 1) + tile.x + 1] += 1
		}
	}
	if !flashing || drawn.x <= 0 || drawn.y <= 0 {
		return 0
	}
	most := PictureFlashes_mostInAField(flashes, tileColumns, tileRows, drawn)
	return f32(most) * (drawn.x * drawn.y / f32(columns * rows))
}

@(private = "file")
PictureFlashes_init :: proc(flashes: ^PictureFlashes, width, height: int) {
	step := 1
	for {
		flashes.columns = (width + step - 1) / step
		flashes.rows = (height + step - 1) / step
		if flashes.columns * flashes.rows <= PICTURE_FLASH_PIXELS_MAX {
			break
		}
		step += 1
	}
	count := flashes.columns * flashes.rows
	flashes.pixels = make(
		[]PictureFlashPixels,
		(count + PICTURE_FLASH_LANES - 1) / PICTURE_FLASH_LANES,
	)
	for index in 0 ..< count {
		column, row := index % flashes.columns, index / flashes.columns
		x := column * step + rand.int_max(min(step, width - column * step))
		y := row * step + rand.int_max(min(step, height - row * step))
		group := &flashes.pixels[index / PICTURE_FLASH_LANES]
		group.indices[index % PICTURE_FLASH_LANES] = u32(y * width + x)
	}
	for &value, byte in flashes.linear {
		// sRGB, as in WCAG's relative luminance.
		share := f32(byte) / 255
		share = share <= 0.04045 ? share / 12.92 : math.pow((share + 0.055) / 1.055, 2.4)
		value = u32(share * 65535 + 0.5)
	}
}

// Pixels as they are drawn: what is transparent shows the gray behind every picture
// (ui.TRANSCRIPT_PICTURE_BACKGROUND).
@(private = "file")
PictureFlashes_read :: #force_inline proc(
	flashes: ^PictureFlashes,
	pixels: []u8,
	indices: [PICTURE_FLASH_LANES]u32,
) -> [PictureFlashSignal]PictureFlashValues {
	GRAY :: 0x75
	values: [PictureFlashSignal][PICTURE_FLASH_LANES]u8
	for index, lane in indices {
		bytes := pixels[index * 4:][:4]
		alpha := u32(bytes[3])
		colour: [3]u32
		for &channel, part in colour {
			byte := u32(bytes[part])
			if alpha != 255 {
				byte = (byte * alpha + GRAY * (255 - alpha)) / 255
			}
			channel = flashes.linear[byte]
		}
		// WCAG's shares of the three colours, in 256ths.
		values[.Brightness][lane] = u8(
			(colour.r * 54 + colour.g * 183 + colour.b * 19) >> 16,
		)
		others := colour.g + colour.b
		values[.Red][lane] = colour.r >= others * 4 ? u8((colour.r - others) >> 8) : 0
	}
	return {
		.Brightness = simd.from_array(values[.Brightness]),
		.Red = simd.from_array(values[.Red]),
	}
}

@(private = "file")
PictureFlashTrack_add :: #force_inline proc(
	track: ^PictureFlashTrack,
	next: PictureFlashValues,
	rule: PictureFlashRule,
) {
	change, darkest := PictureFlashValues(rule.change), PictureFlashValues(rule.darkest)
	up := simd.lanes_ge(simd.saturating_sub(next, track.low), change)
	up &= simd.lanes_le(track.low, darkest) & ~track.wasUp
	down := simd.lanes_ge(simd.saturating_sub(track.high, next), change)
	down &= simd.lanes_le(next, darkest) & ~track.wasDown & ~up
	track.low = simd.select(down, next, simd.min(track.low, next))
	track.high = simd.select(up, next, simd.max(track.high, next))
	track.wasUp = track.wasUp & ~down | up
	track.wasDown = track.wasDown & ~up | down
	changed := cast(PictureFlashBits)((up | down) & PictureFlashValues(1))
	track.changes = simd.shl(track.changes, PictureFlashBits(1)) | changed
}

// The most of the flashing pixels that lie in one field, from their number in each tile.
@(private = "file")
PictureFlashes_mostInAField :: proc(
	flashes: ^PictureFlashes,
	columns, rows: int,
	drawn: [2]f32,
) -> (
	most: u32,
) {
	// Every entry becomes the sum of the tiles above it and to its left.
	sums := flashes.tiles[:]
	stride := columns + 1
	for row in 1 ..= rows {
		inRow: u32
		for column in 1 ..= columns {
			inRow += sums[row * stride + column]
			sums[row * stride + column] = sums[(row - 1) * stride + column] + inRow
		}
	}
	field := PICTURE_FLASH_FIELD
	across := min(int(math.ceil(field.x / drawn.x * f32(columns))) + 1, columns)
	down := min(int(math.ceil(field.y / drawn.y * f32(rows))) + 1, rows)
	for row in down ..= rows {
		for column in across ..= columns {
			below, above := row * stride + column, (row - down) * stride + column
			left := sums[below - across] - sums[above - across]
			most = max(most, sums[below] - sums[above] - left)
		}
	}
	return
}
