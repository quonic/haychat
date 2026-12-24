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
// Parts of a picture, or several GIFs, can also flash in turn, none of them too often. So the
// flashes that somebody sees in the window are counted too, whichever pixels make them
// (PictureScreenFlashes). One is there when enough pixels at once go back on a change that is less
// than a second old, and either all of them become brighter or all darker, or their changes before
// came at once too. Without the second half of that, most films would flash: where something moves,
// some pixels go back at every moment, about as many up as down, on changes of any age. Of several
// GIFs those pixels count together that lie within the same ten degrees.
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
@(private = "file")
PictureFlashLanes :: bit_set[0 ..< PICTURE_FLASH_LANES]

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
	// Where the next change back would be part of a flash of the window: not where the last one was
	// the end of such a flash itself. And where the last picture went back on a change.
	open:    PictureFlashValues,
	back:    PictureFlashValues,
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
	backSet:    int, // which pixels made the last picture's back.most, or 0
	tiles:      [PICTURE_FLASH_SETS][dynamic]f32, // PictureFlashTiles.areas of each set
	sums:       [dynamic]f32, // pictureFlashTilesMost's
	linear:     [256]u32, // of a colour's byte, up to 65535
}

// Which pixels are counted together: those that have flashed too often themselves in the last
// second, and of those that go back on a change now the ones that become brighter, the ones that
// become darker, and, PICTURE_FLASH_SINCE + n, the ones whose change before is n pictures old, from
// 1 to 31.
@(private = "file")
PICTURE_FLASH_TOO_OFTEN :: 0
@(private = "file")
PICTURE_FLASH_BRIGHTER :: 1
@(private = "file")
PICTURE_FLASH_DARKER :: 2
@(private = "file")
PICTURE_FLASH_SINCE :: 2
@(private = "file")
PICTURE_FLASH_SETS :: PICTURE_FLASH_SINCE + 32
@(private = "file")
PictureFlashSets :: bit_set[0 ..< PICTURE_FLASH_SETS;u64]

// Where pixels were counted, in tiles of the window. All pictures begin at the same left edge.
PictureFlashTiles :: struct {
	top:     int, // of the first row
	columns: int,
	rows:    int,
	areas:   []f32, // in square points, row by row (borrowed)
	most:    f32, // of all fields
}

// The flashes of all GIFs in a window.
PictureScreenFlashes :: struct {
	// When pixels went back on a change, the newest first, and in which area at most. Pictures
	// shown within a beat are one moment, so there are at most 31 in a second.
	moments: [31]PictureFlashMoment,
	count:   int,
	// Where they did at the newest one, for each GIF, with their areas one after the other.
	parts:   [dynamic]PictureFlashTiles, // areas is nil
	areas:   [dynamic]f32,
	all:     [dynamic]f32, // PictureScreenFlashes_together's
	sums:    [dynamic]f32,
}

PictureFlashMoment :: struct {
	at:   time.Tick, // it lasts for PICTURE_PLAY_BEAT
	area: f32, // in square points
}

PictureScreenFlashes_destroy :: proc(screen: ^PictureScreenFlashes) {
	delete(screen.parts)
	delete(screen.areas)
	delete(screen.all)
	delete(screen.sums)
	screen^ = {}
}

// Forgets everything, for another GIF.
PictureFlashes_destroy :: proc(flashes: ^PictureFlashes) {
	bytes := slice.to_bytes(flashes.pixels)
	mem.zero_explicit(raw_data(bytes), len(bytes)) // it is made of the last picture
	delete(flashes.pixels)
	for tiles in flashes.tiles {
		delete(tiles)
	}
	delete(flashes.sums)
	flashes^ = {}
}

// How much would flash if these pixels (width * height, RGBA) were shown now, drawn as large as this
// and so far down in the window, in points. tooOften is what has flashed too often by itself, in
// square points, in the ten degrees of the picture where the most has. back is what goes back on a
// change at once, for PictureScreenFlashes_add (borrowed until the next call). The pixels count as
// shown from here on. Every picture of a GIF has the same width and height. screen has the flashes
// of the window up to now.
PictureFlashes_add :: proc(
	flashes: ^PictureFlashes,
	screen: ^PictureScreenFlashes,
	pixels: []u8,
	width, height: int,
	drawn: [2]f32,
	top: f32,
	now: time.Tick,
) -> (
	tooOften: f32,
	back: PictureFlashTiles,
) {
	first := len(flashes.pixels) == 0
	if first {
		PictureFlashes_init(flashes, width, height)
	}
	// Which pixels ended a flash with the picture before, or 0. If there were not enough of them
	// for one, or others made it, they can still do it with their next change.
	ended := flashes.backSet
	if ended != 0 && !PictureScreenFlashes_flashedAt(screen, flashes.shown[0]) {
		ended = 0
	}
	flashes.backSet = 0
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
	tileTop := math.floor(top / PICTURE_FLASH_TILE)
	below := top - tileTop * PICTURE_FLASH_TILE // the first row of tiles begins above it
	tileColumns := max(int(math.ceil(drawn.x / PICTURE_FLASH_TILE)), 1)
	tileRows := max(int(math.ceil((below + drawn.y) / PICTURE_FLASH_TILE)), 1)
	// How large a pixel is.
	pixel := drawn / {f32(columns), f32(rows)}
	found: PictureFlashSets
	rules := PICTURE_FLASH_RULES
	for &group, number in flashes.pixels {
		values := PictureFlashes_read(flashes, pixels, group.indices)
		if first {
			for &track, signal in group.tracks {
				track.low, track.high = values[signal], values[signal]
			}
			continue
		}
		tooOften: PictureFlashValues
		back: PictureFlashValues
		for &track, signal in group.tracks {
			tooOften |= PictureFlashTrack_add(&track, values[signal], rules[signal], recent, ended)
			back |= track.back
		}
		counted := simd.extract_lsbs(tooOften | back)
		if counted == {} {
			continue
		}
		// Of each track: where it went back, where it became brighter, and how many pictures ago
		// it changed before.
		backs, ups: [PictureFlashSignal]PictureFlashLanes
		since: [PictureFlashSignal][PICTURE_FLASH_LANES]u32
		for &track, signal in group.tracks {
			backs[signal] = simd.extract_lsbs(track.back)
			ups[signal] = simd.extract_lsbs(track.wasUp)
			before := track.changes & PictureFlashBits(recent &~ 1)
			since[signal] = simd.to_array(simd.count_trailing_zeros(before))
		}
		flashed := simd.extract_lsbs(tooOften)
		for lane in counted {
			index := number * PICTURE_FLASH_LANES + lane
			if index >= columns * rows {
				break // the lanes left over
			}
			sets: PictureFlashSets
			if lane in flashed {
				sets += {PICTURE_FLASH_TOO_OFTEN}
			}
			for lanes, signal in backs {
				if lane in lanes {
					sets += {lane in ups[signal] ? PICTURE_FLASH_BRIGHTER : PICTURE_FLASH_DARKER}
					sets += {PICTURE_FLASH_SINCE + int(since[signal][lane])}
				}
			}
			column := int(f32(index % columns) * pixel.x / PICTURE_FLASH_TILE)
			row := int((below + f32(index / columns) * pixel.y) / PICTURE_FLASH_TILE)
			tile := min(row, tileRows - 1) * tileColumns + min(column, tileColumns - 1)
			for set in sets {
				tiles := &flashes.tiles[set]
				if set not_in found {
					found += {set}
					resize(tiles, tileColumns * tileRows)
					slice.zero(tiles[:])
				}
				tiles[tile] += pixel.x * pixel.y
			}
		}
	}
	for set in found {
		tiles := PictureFlashTiles {
			top     = int(tileTop),
			columns = tileColumns,
			rows    = tileRows,
			areas   = flashes.tiles[set][:],
		}
		tiles.most = pictureFlashTilesMost(tiles, &flashes.sums)
		if set == PICTURE_FLASH_TOO_OFTEN {
			tooOften = tiles.most
		} else if tiles.most > back.most {
			back = tiles
			flashes.backSet = set
		}
	}
	return
}

// Whether the window would flash once more than it may within a second if these pixels went back on
// a change now. If not, they count as shown.
PictureScreenFlashes_add :: proc(
	screen: ^PictureScreenFlashes,
	back: PictureFlashTiles,
	now: time.Tick,
) -> (
	tooMany: bool,
) {
	if back.most <= 0 {
		return false
	}
	if screen.count == 0 || time.tick_diff(screen.moments[0].at, now) >= PICTURE_PLAY_BEAT {
		copy(screen.moments[1:], screen.moments[:])
		screen.moments[0] = {
			at = now,
		}
		screen.count = min(screen.count + 1, len(screen.moments))
		clear(&screen.parts)
		clear(&screen.areas)
	}
	moment := &screen.moments[0]
	append(&screen.parts, back)
	screen.parts[len(screen.parts) - 1].areas = nil
	append(&screen.areas, ..back.areas)
	area := len(screen.parts) == 1 ? back.most : PictureScreenFlashes_together(screen)
	if moment.area < PICTURE_FLASH_AREA && area >= PICTURE_FLASH_AREA {
		others := 0
		for other in screen.moments[1:screen.count] {
			recent := time.tick_diff(other.at, now) < PICTURE_FLASH_TIME
			others += int(recent && other.area >= PICTURE_FLASH_AREA)
		}
		if others >= PICTURE_FLASHES_MAX {
			pop(&screen.parts)
			resize(&screen.areas, len(screen.areas) - len(back.areas))
			return true
		}
	}
	moment.area = max(moment.area, area)
	return false
}

// The most of what all parts of the newest moment have in one field.
@(private = "file")
PictureScreenFlashes_together :: proc(screen: ^PictureScreenFlashes) -> f32 {
	top, bottom, columns := max(int), min(int), 0
	for part in screen.parts {
		top = min(top, part.top)
		bottom = max(bottom, part.top + part.rows)
		columns = max(columns, part.columns)
	}
	resize(&screen.all, columns * (bottom - top))
	slice.zero(screen.all[:])
	rest := screen.areas[:]
	for part in screen.parts {
		for row in part.top - top ..< part.top - top + part.rows {
			for area, column in rest[:part.columns] {
				screen.all[row * columns + column] += area
			}
			rest = rest[part.columns:]
		}
	}
	tiles := PictureFlashTiles {
		columns = columns,
		rows    = bottom - top,
		areas   = screen.all[:],
	}
	return pictureFlashTilesMost(tiles, &screen.sums)
}

// Whether the pixels that went back on a change then were enough for a flash.
@(private = "file")
PictureScreenFlashes_flashedAt :: proc(screen: ^PictureScreenFlashes, then: time.Tick) -> bool {
	for moment in screen.moments[:screen.count] {
		since := time.tick_diff(moment.at, then)
		if since >= 0 && since < PICTURE_PLAY_BEAT {
			return moment.area >= PICTURE_FLASH_AREA
		}
	}
	return false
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
	recent: u32,
	ended: int,
) -> (
	tooOften: PictureFlashValues,
) {
	switch ended {
	case 0:
	case PICTURE_FLASH_BRIGHTER:
		track.open &= ~(track.back & track.wasUp)
	case PICTURE_FLASH_DARKER:
		track.open &= ~(track.back & track.wasDown)
	case:
		since := u32(1) << uint(ended - PICTURE_FLASH_SINCE)
		upToThen := track.changes & PictureFlashBits(since * 2 - 2)
		then := simd.lanes_eq(upToThen, PictureFlashBits(since))
		track.open &= ~(track.back & cast(PictureFlashValues)then)
	}

	change, darkest := PictureFlashValues(rule.change), PictureFlashValues(rule.darkest)
	up := simd.lanes_ge(simd.saturating_sub(next, track.low), change)
	up &= simd.lanes_le(track.low, darkest) & ~track.wasUp
	down := simd.lanes_ge(simd.saturating_sub(track.high, next), change)
	down &= simd.lanes_le(next, darkest) & ~track.wasDown & ~up
	track.low = simd.select(down, next, simd.min(track.low, next))
	track.high = simd.select(up, next, simd.max(track.high, next))
	track.wasUp = track.wasUp & ~down | up
	track.wasDown = track.wasDown & ~up | down
	changed := up | down
	track.changes = simd.shl(track.changes, PictureFlashBits(1))
	track.changes |= cast(PictureFlashBits)(changed & PictureFlashValues(1))

	inTime := track.changes & PictureFlashBits(recent)
	// They go up and down in turn, so the change before this one went the other way.
	track.back = changed & track.open
	track.back &= cast(PictureFlashValues)simd.lanes_gt(inTime, PictureFlashBits(1))
	track.open |= changed
	// A flash is two changes.
	many := simd.lanes_gt(simd.count_ones(inTime), PictureFlashBits(PICTURE_FLASHES_MAX * 2))
	return cast(PictureFlashValues)many
}

// The most that lies in one field. sums is for its work only.
@(private = "file")
pictureFlashTilesMost :: proc(tiles: PictureFlashTiles, sums: ^[dynamic]f32) -> (most: f32) {
	// Of the tiles above and to the left of each corner.
	stride := tiles.columns + 1
	resize(sums, stride * (tiles.rows + 1))
	slice.zero(sums[:stride])
	for row in 1 ..= tiles.rows {
		inRow: f32
		sums[row * stride] = 0
		for area, column in tiles.areas[(row - 1) * tiles.columns:][:tiles.columns] {
			inRow += area
			sums[row * stride + column + 1] = sums[(row - 1) * stride + column + 1] + inRow
		}
	}
	field := PICTURE_FLASH_FIELD
	across := min(int(math.ceil(field.x / PICTURE_FLASH_TILE)) + 1, tiles.columns)
	down := min(int(math.ceil(field.y / PICTURE_FLASH_TILE)) + 1, tiles.rows)
	for row in down ..= tiles.rows {
		for column in across ..= tiles.columns {
			below, above := row * stride + column, (row - down) * stride + column
			left := sums[below - across] - sums[above - across]
			most = max(most, sums[below] - sums[above] - left)
		}
	}
	return
}
