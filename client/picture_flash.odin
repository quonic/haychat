package client

// Whether a playing GIF flashes (#142): pictures that change between dark and bright many times a
// second can cause a seizure in people with photosensitive epilepsy. The rule is that of WCAG 2.2,
// 2.3.1 (https://www.w3.org/WAI/WCAG22/Understanding/three-flashes-or-below-threshold): not more
// than three flashes within any second, on an area of a certain size, for which all GIFs that play
// count together. It is asked before a picture is shown, so the fourth flash is never seen.
//
// A flash is a change of the brightness one way and back, by a tenth of the brightest there is or
// more, where the darker side is not bright itself; or the same to and from a strong red. The
// picture is looked at in PICTURE_FLASH_SIDE x PICTURE_FLASH_SIDE cells, each by the mean of some
// of its pixels, so what one costs (a quarter of a millisecond) does not grow with the picture. A
// pattern that is finer than a cell and changes places with itself is not seen: a cell is at most
// 15 x 10 points in the chat, and 60 x 32 in the larger view in a window of 1920 x 1080.

import "core:math"
import "core:time"

PICTURE_FLASH_SIDE :: 32
PICTURE_FLASH_CELLS :: PICTURE_FLASH_SIDE * PICTURE_FLASH_SIDE
// Of a cell's width and height.
PICTURE_FLASH_SAMPLES :: 8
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
	tracks: [PictureFlashSignal][PICTURE_FLASH_CELLS]PictureFlashTrack,
	linear: [256]f32, // of a colour's byte
	began:  bool,
}

// How much of the picture, 0 to 1, would flash too often if these pixels (width * height, RGBA)
// were shown now. They count as shown from here on.
PictureFlashes_add :: proc(
	flashes: ^PictureFlashes,
	pixels: []u8,
	width, height: int,
	now: time.Tick,
) -> f32 {
	rules := [PictureFlashSignal]PictureFlashRule {
		.Brightness = {change = 0.1, darker = 0.8},
		.Red = {change = 20, darker = math.F32_MAX},
	}
	first := !flashes.began
	if first {
		flashes.began = true
		for &value, byte in flashes.linear {
			// sRGB, as in WCAG's relative luminance.
			share := f32(byte) / 255
			value = share <= 0.04045 ? share / 12.92 : math.pow((share + 0.055) / 1.055, 2.4)
		}
	}
	flashing := 0
	for cell in 0 ..< PICTURE_FLASH_CELLS {
		colour := pictureFlashColour(
			&flashes.linear,
			pixels,
			width,
			height,
			cell % PICTURE_FLASH_SIDE,
			cell / PICTURE_FLASH_SIDE,
		)
		values: [PictureFlashSignal]f32
		values[.Brightness] = colour.r * 0.2126 + colour.g * 0.7152 + colour.b * 0.0722
		if colour.r > 0 && colour.r >= (colour.r + colour.g + colour.b) * 0.8 {
			values[.Red] = max(colour.r - colour.g - colour.b, 0) * 320
		}
		tooMany := false
		for value, signal in values {
			track := &flashes.tracks[signal][cell]
			if first {
				track.low, track.high = value, value
			} else if PictureFlashTrack_add(track, value, rules[signal], now) {
				tooMany = true
			}
		}
		flashing += int(tooMany)
	}
	return f32(flashing) / PICTURE_FLASH_CELLS
}

// Takes the signal's next value. Whether it has now changed more often within PICTURE_FLASH_TIME
// than three flashes do.
@(private = "file")
PictureFlashTrack_add :: proc(
	track: ^PictureFlashTrack,
	value: f32,
	rule: PictureFlashRule,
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
		return PictureFlashTrack_isOver(track, now)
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

// The mean colour of a cell in linear light, as it is drawn: what is transparent shows the gray
// behind every picture (ui.TRANSCRIPT_PICTURE_BACKGROUND).
@(private = "file")
pictureFlashColour :: proc(
	linear: ^[256]f32,
	pixels: []u8,
	width, height: int,
	column, row: int,
) -> (
	mean: [3]f32,
) {
	GRAY :: 0x75
	left, right := column * width / PICTURE_FLASH_SIDE, (column + 1) * width / PICTURE_FLASH_SIDE
	top, bottom := row * height / PICTURE_FLASH_SIDE, (row + 1) * height / PICTURE_FLASH_SIDE
	// A picture may have fewer pixels than there are cells.
	right, bottom = max(right, left + 1), max(bottom, top + 1)
	stepX := max((right - left) / PICTURE_FLASH_SAMPLES, 1)
	stepY := max((bottom - top) / PICTURE_FLASH_SAMPLES, 1)
	count := 0
	for y := top; y < bottom; y += stepY {
		for x := left; x < right; x += stepX {
			pixel := pixels[(y * width + x) * 4:][:4]
			alpha := int(pixel[3])
			for &channel, index in mean {
				byte := (int(pixel[index]) * alpha + GRAY * (255 - alpha)) / 255
				channel += linear[byte]
			}
			count += 1
		}
	}
	return mean / f32(count)
}
