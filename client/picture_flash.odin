package client

// Whether a playing GIF flashes (#142): pictures that change between dark and bright many times a
// second can cause a seizure in people with photosensitive epilepsy. The rule is that of WCAG 2.2,
// 2.3.1 (https://www.w3.org/WAI/WCAG22/Understanding/three-flashes-or-below-threshold): not more
// than three flashes within any second, on an area of a certain size, for which all GIFs that play
// count together. It is asked before a picture is shown, so the fourth flash is never seen.
//
// A flash is a change of the brightness one way and back, by a tenth of the brightest there is or
// more, where the darker side is not bright itself; or the same to and from a strong red. The
// picture is looked at in cells of PICTURE_FLASH_CELL, each by the mean of its pixels: all of them,
// because the sender could keep the others still. In smaller cells text that scrolls would flash.
//
// A pattern finer than a cell can change places with itself and keep the mean, as a checkerboard
// does. That counts as a change of the cell's brightness when PICTURE_FLASH_SWAPPED of its pixels
// get brighter or darker at once, some of them each way. Where fewer do, it is not seen.

import "../common"
import "core:math"
import "core:time"

// The width and height of a cell, in points.
PICTURE_FLASH_CELL :: 32
// Of a cell's pixels, and how many of them have to go each way: when a picture gets brighter as a
// whole, its pixels do not change places.
PICTURE_FLASH_SWAPPED :: 0.7
PICTURE_FLASH_SWAPPED_EACH_WAY :: 0.1
PICTURE_FLASHES_MAX :: 3
PICTURE_FLASH_TIME :: time.Second
// In points: a quarter of the 341 x 256 that WCAG takes for ten degrees of what somebody sees.
PICTURE_FLASH_AREA :: 341 * 256 / 4

@(private = "file")
PictureFlashSignal :: enum u8 {
	Brightness, // relative luminance, 0 to 1
	Red, // WCAG's (R - G - B) x 320 where red is at least 80 % of the colour, else 0
}

@(private = "file")
PictureFlashRule :: struct {
	change: f32, // the least that counts
	darker: f32, // what the darker side has to be below
}

@(private = "file")
PICTURE_FLASH_RULES :: [PictureFlashSignal]PictureFlashRule {
	.Brightness = {change = 0.1, darker = 0.8},
	.Red        = {change = 20, darker = math.F32_MAX},
}

// One signal of one cell.
@(private = "file")
PictureFlashTrack :: struct {
	rising:    Maybe(bool), // which way the last change went that counts, or none did yet
	low, high: f32, // since then; the next one is measured from the far end
	// When the last changes were. A flash is two, so this is one more than three flashes have. The
	// oldest is overwritten next.
	changes:   [PICTURE_FLASHES_MAX * 2 + 1]time.Tick,
	next:      int,
	count:     int,
}

PictureFlashes :: struct {
	columns:    int,
	rows:       int,
	tracks:     [][PictureFlashSignal]PictureFlashTrack, // of every cell, row by row
	brightness: []u8, // of every pixel of the last picture
	linear:     [256]u32, // of a colour's byte, up to 65535
}

// Forgets everything, for another GIF.
PictureFlashes_destroy :: proc(flashes: ^PictureFlashes) {
	common.wipeAndDeleteBytes(&flashes.brightness)
	delete(flashes.tracks)
	flashes^ = {}
}

// How much of the picture, 0 to 1, would flash too often if these pixels (width * height, RGBA)
// were shown now, drawn as large as this (in points). They count as shown from here on. Every
// picture of a GIF has the same size, and the cells stay as they were for the first.
PictureFlashes_add :: proc(
	flashes: ^PictureFlashes,
	pixels: []u8,
	width, height: int,
	drawn: [2]f32,
	now: time.Tick,
) -> f32 {
	first := len(flashes.tracks) == 0
	if first {
		flashes.columns = clamp(int(math.round(drawn.x / PICTURE_FLASH_CELL)), 1, width)
		flashes.rows = clamp(int(math.round(drawn.y / PICTURE_FLASH_CELL)), 1, height)
		flashes.tracks = make(
			[][PictureFlashSignal]PictureFlashTrack,
			flashes.columns * flashes.rows,
		)
		flashes.brightness = make([]u8, width * height)
		for &value, byte in flashes.linear {
			// sRGB, as in WCAG's relative luminance.
			share := f32(byte) / 255
			share = share <= 0.04045 ? share / 12.92 : math.pow((share + 0.055) / 1.055, 2.4)
			value = u32(share * 65535 + 0.5)
		}
	}
	rules := PICTURE_FLASH_RULES
	columns, rows := flashes.columns, flashes.rows
	flashing := 0
	for &tracks, cell in flashes.tracks {
		column, row := cell % columns, cell / columns
		colour, swapped := PictureFlashes_readCell(
			flashes,
			pixels,
			width,
			{column * width / columns, row * height / rows},
			{(column + 1) * width / columns, (row + 1) * height / rows},
		)
		values: [PictureFlashSignal]f32
		values[.Brightness] = colour.r * 0.2126 + colour.g * 0.7152 + colour.b * 0.0722
		if colour.r > 0 && colour.r >= (colour.r + colour.g + colour.b) * 0.8 {
			values[.Red] = max(colour.r - colour.g - colour.b, 0) * 320
		}
		tooMany := false
		for &track, signal in tracks {
			value := values[signal]
			if first {
				track.low, track.high = value, value
				continue
			}
			swaps := swapped && signal == .Brightness
			tooMany |= PictureFlashTrack_add(&track, value, rules[signal], swaps, now)
		}
		flashing += int(tooMany)
	}
	return f32(flashing) / f32(len(flashes.tracks))
}

// The mean colour of a cell in linear light, as it is drawn: what is transparent shows the gray
// behind every picture (ui.TRANSCRIPT_PICTURE_BACKGROUND). And whether its pixels changed places
// since the last picture, whose brightness is replaced with this one's.
@(private = "file")
PictureFlashes_readCell :: proc(
	flashes: ^PictureFlashes,
	pixels: []u8,
	width: int,
	from, to: [2]int,
) -> (
	mean: [3]f32,
	swapped: bool,
) {
	GRAY :: 0x75
	rules := PICTURE_FLASH_RULES
	change := i32(rules[.Brightness].change * 255)
	darker := i32(rules[.Brightness].darker * 255)
	sums: [3]u64
	brighter, dimmer: u32
	for y in from.y ..< to.y {
		row := pixels[(y * width + from.x) * 4:(y * width + to.x) * 4]
		lastRow := flashes.brightness[y * width + from.x:y * width + to.x]
		for &last, index in lastRow {
			bytes := row[index * 4:][:4]
			alpha := u32(bytes[3])
			colour: [3]u32
			for &channel, part in colour {
				byte := u32(bytes[part])
				if alpha != 255 {
					byte = (byte * alpha + GRAY * (255 - alpha)) / 255
				}
				channel = flashes.linear[byte]
				sums[part] += u64(channel)
			}
			// WCAG's shares of the three colours, in 256ths.
			now := i32((colour.r * 54 + colour.g * 183 + colour.b * 19) >> 16)
			before := i32(last)
			last = u8(now)
			isDark := min(now, before) < darker
			brighter += u32(isDark && now - before >= change)
			dimmer += u32(isDark && before - now >= change)
		}
	}
	count := f32((to.x - from.x) * (to.y - from.y))
	for sum, index in sums {
		mean[index] = f32(sum) / (count * 65535)
	}
	swapped =
		f32(brighter + dimmer) >= PICTURE_FLASH_SWAPPED * count &&
		f32(min(brighter, dimmer)) >= PICTURE_FLASH_SWAPPED_EACH_WAY * count
	return
}

// Takes the signal's next value. swapped says that it changed even if its value does not show it.
// Returns whether it has now changed more often within PICTURE_FLASH_TIME than three flashes do.
@(private = "file")
PictureFlashTrack_add :: proc(
	track: ^PictureFlashTrack,
	value: f32,
	rule: PictureFlashRule,
	swapped: bool,
	now: time.Tick,
) -> bool {
	rising, changed := track.rising.?
	switch {
	case (!changed || !rising) &&
	     value - track.low >= rule.change &&
	     track.low < rule.darker:
		track.rising = true
		track.high = value
	case (!changed || rising) && track.high - value >= rule.change && value < rule.darker:
		track.rising = false
		track.low = value
	case:
		track.low = min(track.low, value)
		track.high = max(track.high, value)
		if !swapped {
			return PictureFlashTrack_isOver(track, now)
		}
	}
	track.changes[track.next] = now
	track.next = (track.next + 1) % len(track.changes)
	track.count = min(track.count + 1, len(track.changes))
	return PictureFlashTrack_isOver(track, now)
}

@(private = "file")
PictureFlashTrack_isOver :: proc(track: ^PictureFlashTrack, now: time.Tick) -> bool {
	oldest := track.changes[track.next]
	return(
		track.count == len(track.changes) &&
		time.tick_diff(oldest, now) < PICTURE_FLASH_TIME \
	)
}
