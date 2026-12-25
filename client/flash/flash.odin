// Whether playing GIFs flash (#142): pictures that change between dark and bright many times a
// second can cause a seizure in people with photosensitive epilepsy. The rule is that of WCAG 2.2,
// 2.3.1 (https://www.w3.org/WAI/WCAG22/Understanding/three-flashes-or-below-threshold.html): not
// more than three flashes within any second on more than a quarter of any ten degrees of what
// somebody sees. It is asked before a picture is shown (Window_show), so the fourth flash is never
// seen.
//
// A flash is a change of the brightness one way and back, by a tenth of the brightest there is or
// more, where the darker side is not bright itself; or the same to and from a strong red. Two
// things are counted, and each of them stops a GIF:
//
// - How often each pixel turns from one way to the other (Flashes_add). One that has turned more
//   than six times in a second flashes too often, whenever the others do it.
// - The flashes that somebody sees in the window, whichever pixels make them (window.odin).
//
// WCAG leaves out fine patterns, with squares of less than a tenth of a degree, such as noise and
// the dots of a GIF with few colours. So what counts is the mean of a pixel and its neighbours. At
// the edge of a small square that is much less than the pixel's own change, so that counts too
// when all pixels of a square of about 3 points that it is in change the same way (inSquares).
//
// What moves fast and has strong edges flashes too, such as text that scrolls by several pixels a
// picture. dev/tools/gif-flashes measures which GIFs that stops.
//
// This package has no HayChat types.
package flash

import "base:intrinsics"
import "core:math"
import "core:mem"
import "core:simd"
import "core:slice"
import "core:time"

FLASHES_MAX :: 3
TIME :: time.Second
// What WCAG takes for ten degrees of what somebody sees, in points, and how much of it is too much.
FIELD :: [2]f32{341, 256}
AREA :: 341 * 256 / 4
// A tenth of a degree. A pattern of smaller squares does not flash.
FINE :: 3.41
// The most cells each way that have to change together. A square of a tenth of a degree has 4 of
// them or more, but a diamond or a slanted stripe that wide has no upright square of 4 in it.
SQUARE_MAX :: 3
// The width and height of the tiles in which flashing pixels are counted, in points.
TILE :: 8

Value :: enum u8 {
	Brightness, // relative luminance
	Red, // WCAG's R - G - B where red is at least 80 % of the colour, else 0
}

// In 256ths, so that nothing is missed: values are rounded down, and a mean twice.
@(private)
Rule :: struct {
	change:  [Plane]u8, // the least that counts
	darkest: u8, // the most that the darker side may be
}

@(private, rodata)
RULES := [Value]Rule {
	.Brightness = {change = {.Own = 25, .Mean = 24}, darkest = 204}, // 0.1 and 0.8
	.Red        = {change = {.Own = 16, .Mean = 15}, darkest = 255}, // 20 / 320, and any
}

// What is known of a cell in a picture.
Plane :: enum u8 {
	Own, // its value
	Mean, // and that of it and its neighbours
}

// Cells are followed 16 at a time.
@(private)
LANES :: 16
@(private)
Lanes :: #simd[LANES]u8
@(private)
LaneBits :: #simd[LANES]u32

// How one value of all cells has turned, row by row.
Turns :: struct {
	followed:       [Plane]Followed,
	// In which of the last pictures it turned from one way to the other, by itself or by its mean:
	// the newest in the lowest bit. And which way it did so last: all bits or none.
	turns:          []u32,
	wasUp, wasDown: []u8,
	// Whether its last turn ended a flash that Window_atOnce has counted, and in the bit above,
	// once it has turned again, whether the one before did.
	used:           []u8,
}

// What the next change is measured from.
@(private)
Followed :: struct {
	low, high:      []u8, // the darkest and the brightest since the last change
	wasUp, wasDown: []u8, // which way that went
	since:          []u8, // how many pictures ago there was one, up to 255
}

// A picture of a GIF: when it was shown, how far down in the window, and its cells.
Picture :: struct {
	moment: int, // Window's
	top:    f32,
	cells:  [Value][Plane][]u8, // red: nil while there is none in it
}

// The most pictures of a GIF that are kept: those of a second, as the client shows them, and the
// one before.
PICTURES_MAX :: 40

// What one GIF has shown. It is followed in cells of its pixels, of a point or a little less.
Flashes :: struct {
	width, height:  int,
	step:           int, // so many pixels each way are a cell
	columns, rows:  int, // of cells
	stride:         int, // of cells: a few more, a multiple of LANES. Those stay 0.
	cell:           [2]f32, // how large one is, in points
	square:         int, // How many of them, each way, any square that is not fine has at least.
	turns:          [Value]Turns, // red once there is any
	pictures:       [PICTURES_MAX]Picture, // the newest first
	pictureCount:   int,
	tooOften:       f32, // Flashes_add's last answer
	spare:          [dynamic][]u8, // Picture.cells for the next ones
	none:           []u8, // the ones of a picture without red
	// Of the newest picture.
	reds:           []u8,
	mayUp, mayDown: []u8,
	often:          []u8,
	near, beside:   []u16, // with a bit for each cell. The second one is inSquares's.
	tiles:          []InTile, // of a row
	sums:           []u16, // Flashes_readMeans's
	linear:         [256]u32, // of a colour's byte, up to 65535
}

Flashes_destroy :: proc(flashes: ^Flashes) {
	free :: proc(values: ^[]$T) {
		bytes := slice.to_bytes(values^)
		mem.zero_explicit(raw_data(bytes), len(bytes)) // it is made of the pictures
		delete(values^)
		values^ = nil
	}
	Flashes_keep(flashes, 0)
	for &cells in flashes.spare {
		free(&cells)
	}
	delete(flashes.spare)
	for &turns in flashes.turns {
		for &followed in turns.followed {
			free(&followed.low)
			free(&followed.high)
			free(&followed.wasUp)
			free(&followed.wasDown)
			free(&followed.since)
		}
		free(&turns.turns)
		free(&turns.wasUp)
		free(&turns.wasDown)
		free(&turns.used)
	}
	for values in ([]^[]u8 {
			&flashes.none,
			&flashes.reds,
			&flashes.mayUp,
			&flashes.mayDown,
			&flashes.often,
		}) {
		free(values)
	}
	free(&flashes.near)
	free(&flashes.beside)
	free(&flashes.sums)
	delete(flashes.tiles)
	flashes^ = {}
}

// Forgets all but its newest pictures.
@(private)
Flashes_keep :: proc(flashes: ^Flashes, count: int) {
	for index in count ..< flashes.pictureCount {
		for value in flashes.pictures[index].cells {
			for cells in value {
				if cells != nil {
					append(&flashes.spare, cells)
				}
			}
		}
		flashes.pictures[index] = {}
	}
	flashes.pictureCount = min(flashes.pictureCount, count)
}

// Forgets the newest picture, which nobody has seen.
@(private)
Flashes_takeBack :: proc(flashes: ^Flashes) {
	unseen := flashes.pictures[0]
	copy(flashes.pictures[:], flashes.pictures[1:])
	flashes.pictures[PICTURES_MAX - 1] = {}
	flashes.pictures[flashes.pictureCount - 1] = unseen
	Flashes_keep(flashes, flashes.pictureCount - 1)
}

// The cells of a picture. All 0 where there is no red.
@(private)
Flashes_cells :: #force_inline proc(
	flashes: ^Flashes,
	picture: int,
	value: Value,
	plane: Plane,
) -> []u8 {
	cells := flashes.pictures[picture].cells[value][plane]
	return cells != nil ? cells : flashes.none
}

// Follows the next picture of a GIF (width * height, RGBA), drawn as large as this and so far down,
// in points. recent has a bit for each picture of the last second, this one's the lowest.
// Afterwards `turns` says where it turned. Returns what has flashed too often by itself, in square
// points, in the ten degrees of the picture where the most has.
Flashes_add :: proc(
	flashes: ^Flashes,
	pixels: []u8,
	width, height: int,
	drawn: [2]f32,
	recent: u32,
	moment := 0,
	top: f32 = 0,
) -> f32 {
	if flashes.stride == 0 {
		Flashes_init(flashes, width, height, drawn)
	}
	flashes.cell = drawn / {f32(flashes.columns), f32(flashes.rows)}
	Flashes_readTiles(flashes)
	Flashes_keep(flashes, PICTURES_MAX - 1)
	copy(flashes.pictures[1:], flashes.pictures[:])
	flashes.pictureCount += 1
	picture := &flashes.pictures[0]
	picture^ = {
		moment = moment,
		top    = top,
	}
	lights := Flashes_newCells(flashes)
	picture.cells[.Brightness][.Own] = lights
	if Flashes_read(flashes, pixels, lights) {
		reds := Flashes_newCells(flashes)
		copy(reds, flashes.reds)
		picture.cells[.Red][.Own] = reds
		if flashes.none == nil {
			// All 0, as every picture before was.
			flashes.none = make([]u8, flashes.stride * flashes.rows)
			Flashes_initTurns(flashes, .Red)
		}
	}
	slice.zero(flashes.often)
	for value in Value {
		if own := picture.cells[value][.Own]; own != nil {
			picture.cells[value][.Mean] = Flashes_newCells(flashes)
			Flashes_readMeans(flashes, own, picture.cells[value][.Mean])
		}
		if flashes.turns[value].turns != nil {
			Flashes_addTurns(flashes, value, recent)
		}
	}
	flashes.tooOften = Flashes_oftenArea(flashes)
	return flashes.tooOften
}

@(private = "file")
Flashes_newCells :: proc(flashes: ^Flashes) -> []u8 {
	return pop_safe(&flashes.spare) or_else make([]u8, flashes.stride * flashes.rows)
}

@(private = "file")
Flashes_init :: proc(flashes: ^Flashes, width, height: int, drawn: [2]f32) {
	flashes.width, flashes.height = width, height
	pixel := [2]f32{drawn.x / f32(width), drawn.y / f32(height)}
	// A picture is never drawn larger than it is, but smaller on a display with more pixels.
	flashes.step = clamp(int(1 / max(pixel.x, pixel.y, 0.125)), 1, 8)
	step := flashes.step
	flashes.columns = (width + step - 1) / step
	flashes.rows = (height + step - 1) / step
	flashes.stride = mem.align_forward_int(flashes.columns + SQUARE_MAX - 1, LANES)
	// A square has whole pixels, but it can begin and end within a cell of several.
	least := int(math.ceil(FINE / max(pixel.x, pixel.y, 0.125)))
	flashes.square = clamp((least - step + 1) / step, 1, SQUARE_MAX)
	count := flashes.stride * flashes.rows
	for values in ([]^[]u8 {
			&flashes.reds,
			&flashes.mayUp,
			&flashes.mayDown,
			&flashes.often,
		}) {
		values^ = make([]u8, count)
	}
	flashes.near, flashes.beside = make([]u16, count / LANES), make([]u16, count / LANES)
	flashes.tiles = make([]InTile, flashes.stride)
	flashes.sums = make([]u16, count)
	Flashes_initTurns(flashes, .Brightness)
	for &value, byte in flashes.linear {
		// sRGB, as in WCAG's relative luminance.
		share := f32(byte) / 255
		share = share <= 0.04045 ? share / 12.92 : math.pow((share + 0.055) / 1.055, 2.4)
		value = u32(share * 65535 + 0.5)
	}
}

@(private = "file")
Flashes_initTurns :: proc(flashes: ^Flashes, value: Value) {
	count := flashes.stride * flashes.rows
	turns := &flashes.turns[value]
	for &followed in turns.followed {
		followed.low, followed.high = make([]u8, count), make([]u8, count)
		followed.wasUp, followed.wasDown = make([]u8, count), make([]u8, count)
		followed.since = make([]u8, count)
		slice.fill(followed.since, 255)
	}
	turns.turns = make([]u32, count)
	turns.wasUp, turns.wasDown = make([]u8, count), make([]u8, count)
	turns.used = make([]u8, count)
}

// The cells' values: the mean of their pixels as they are drawn. What is transparent shows the gray
// behind every picture in the chat (ui.TRANSCRIPT_PICTURE_BACKGROUND). Returns whether any is red.
@(private = "file")
Flashes_read :: proc(flashes: ^Flashes, pixels, brightness: []u8) -> bool {
	GRAY :: 0x75
	read :: #force_inline proc(flashes: ^Flashes, pixel: [4]u8) -> (light, red: u32) {
		colour: [3]u32 = ---
		if pixel.a == 255 {
			colour = {
				flashes.linear[pixel.r],
				flashes.linear[pixel.g],
				flashes.linear[pixel.b],
			}
		} else {
			alpha := u32(pixel.a)
			for part in 0 ..< 3 {
				byte := (u32(pixel[part]) * alpha + GRAY * (255 - alpha)) / 255
				colour[part] = flashes.linear[byte]
			}
		}
		// WCAG's shares of the three colours, in 256ths.
		light = colour.r * 54 + colour.g * 183 + colour.b * 19
		others := colour.g + colour.b
		red = colour.r >= others * 4 ? colour.r - others : 0
		return
	}
	all := slice.reinterpret([][4]u8, pixels)
	step := flashes.step
	anyRed: u32
	for row in 0 ..< flashes.rows {
		lights := brightness[row * flashes.stride:][:flashes.columns]
		reds := flashes.reds[row * flashes.stride:][:flashes.columns]
		if step == 1 {
			for pixel, column in all[row * flashes.width:][:flashes.columns] {
				light, red := read(flashes, pixel)
				lights[column] = u8(light >> 16)
				reds[column] = u8(red >> 8)
				anyRed |= red
			}
			continue
		}
		bottom := min((row + 1) * step, flashes.height)
		for column in 0 ..< flashes.columns {
			right := min((column + 1) * step, flashes.width)
			light, red, count: u32
			for y in row * step ..< bottom {
				for pixel in all[y * flashes.width:][column * step:right] {
					oneLight, oneRed := read(flashes, pixel)
					light += oneLight
					red += oneRed
					count += 1
				}
			}
			lights[column] = u8(light / count >> 16)
			reds[column] = u8(red / count >> 8)
			anyRed |= red
		}
	}
	return anyRed > 0
}

@(private)
load :: #force_inline proc(values: []$T, at: int) -> #simd[LANES]T {
	return intrinsics.unaligned_load((^#simd[LANES]T)(&values[at]))
}

@(private)
store :: #force_inline proc(values: []$T, at: int, value: #simd[LANES]T) {
	intrinsics.unaligned_store((^#simd[LANES]T)(&values[at]), value)
}

@(private = "file")
Flashes_addTurns :: proc(flashes: ^Flashes, value: Value, recent: u32) {
	turns := &flashes.turns[value]
	own := Flashes_cells(flashes, 0, value, .Own)
	means := Flashes_cells(flashes, 0, value, .Mean)
	followed := &turns.followed
	if flashes.pictureCount == 1 {
		copy(followed[.Own].low, own)
		copy(followed[.Own].high, own)
		copy(followed[.Mean].low, means)
		copy(followed[.Mean].high, means)
		return
	}
	rule := RULES[value]
	for at := 0; at < len(own); at += LANES {
		mean, next := &followed[.Mean], load(means, at)
		up, down := Followed_changes(mean, at, next, rule.change[.Mean], rule.darkest)
		Followed_measure(mean, at, next, up, down)
		next = load(own, at)
		up, down = Followed_changes(&followed[.Own], at, next, rule.change[.Own], rule.darkest)
		store(flashes.mayUp, at, up)
		store(flashes.mayDown, at, down)
	}
	// A cell's own change counts in a square of which all cells have gone the same way, now or with
	// their last change.
	for way in ([][2][]u8 {
			{flashes.mayUp, followed[.Own].wasUp},
			{flashes.mayDown, followed[.Own].wasDown},
		}) {
		for &cells, word in flashes.near {
			cells = maskOf(load(way[0], word * LANES) | load(way[1], word * LANES))
		}
		inSquares(flashes, flashes.near)
		for cells, word in flashes.near {
			store(way[0], word * LANES, load(way[0], word * LANES) & lanesOf(cells))
		}
	}
	for at := 0; at < len(own); at += LANES {
		up, down := load(flashes.mayUp, at), load(flashes.mayDown, at)
		Followed_measure(&followed[.Own], at, load(own, at), up, down)
		// The mean's too.
		changed := simd.lanes_eq(load(followed[.Mean].since, at), Lanes(0))
		up |= changed & load(followed[.Mean].wasUp, at)
		down |= changed & load(followed[.Mean].wasDown, at)
		up &~= load(turns.wasUp, at)
		down &~= load(turns.wasDown, at) | up
		store(turns.wasUp, at, load(turns.wasUp, at) &~ down | up)
		store(turns.wasDown, at, load(turns.wasDown, at) &~ up | down)
		bits := load(turns.turns, at)
		if simd.reduce_or(up | down) == 0 && simd.reduce_or(bits) == 0 {
			continue
		}
		bits = simd.shl(bits, LaneBits(1)) | cast(LaneBits)((up | down) & Lanes(1))
		store(turns.turns, at, bits)
		// A flash is two of them.
		inTime := simd.count_ones(bits & LaneBits(recent))
		often := cast(Lanes)simd.lanes_gt(inTime, LaneBits(FLASHES_MAX * 2))
		store(flashes.often, at, load(flashes.often, at) | often)
	}
}

// Which of these have become brighter or darker by so much since their last change that counted.
@(private = "file")
Followed_changes :: #force_inline proc(
	followed: ^Followed,
	at: int,
	next: Lanes,
	change, darkest: u8,
) -> (
	up, down: Lanes,
) {
	up = changesBy(load(followed.low, at), next, change, darkest)
	down = changesBy(next, load(followed.high, at), change, darkest)
	since := simd.saturating_add(load(followed.since, at), Lanes(1))
	store(followed.since, at, since &~ (up | down))
	return
}

// Which are brighter in the second one by so much, where the first one is dark enough.
@(private)
changesBy :: #force_inline proc(low, high: Lanes, change, darkest: u8) -> Lanes {
	enough := simd.lanes_ge(simd.saturating_sub(high, low), Lanes(change))
	return enough & simd.lanes_le(low, Lanes(darkest))
}

@(private = "file")
Followed_measure :: #force_inline proc(followed: ^Followed, at: int, next, up, down: Lanes) {
	low, high := load(followed.low, at), load(followed.high, at)
	changed := up | down
	store(followed.low, at, simd.select(changed, next, simd.min(low, next)))
	store(followed.high, at, simd.select(changed, next, simd.max(high, next)))
	store(followed.wasUp, at, load(followed.wasUp, at) &~ down | up)
	store(followed.wasDown, at, load(followed.wasDown, at) &~ up | down)
}

// Each cell's mean with its neighbours, which count half, and a quarter at the corners. At the edge
// of the picture the cell itself stands for the ones beyond it.
@(private = "file")
Flashes_readMeans :: proc(flashes: ^Flashes, values, means: []u8) {
	Sums :: #simd[LANES]u16
	columns, rows, stride := flashes.columns, flashes.rows, flashes.stride
	sums := flashes.sums
	for row in 0 ..< rows {
		from, to := values[row * stride:][:stride], sums[row * stride:][:stride]
		// All but the first and the last.
		at := 1
		for ; at + LANES < columns; at += LANES {
			middle := cast(Sums)load(from, at)
			sides := cast(Sums)load(from, at - 1) + cast(Sums)load(from, at + 1)
			store(to, at, middle + middle + sides)
		}
		for column in at ..< columns - 1 {
			sides := u16(from[column - 1]) + u16(from[column + 1])
			to[column] = u16(from[column]) * 2 + sides
		}
		last := columns - 1
		to[0] = u16(from[0]) * 3 + u16(from[min(1, last)])
		if last > 0 {
			to[last] = u16(from[last]) * 3 + u16(from[last - 1])
		}
	}
	for row in 0 ..< rows {
		above, below := max(row - 1, 0) * stride, min(row + 1, rows - 1) * stride
		for at := 0; at < stride; at += LANES {
			middle := load(sums, row * stride + at)
			total := load(sums, above + at) + load(sums, below + at) + middle + middle
			mean := simd.shr(total, Sums(4))
			store(means, row * stride + at, cast(Lanes)mean)
		}
	}
}

// A bit for each lane, and back.
@(private)
maskOf :: #force_inline proc(lanes: Lanes) -> u16 {
	return transmute(u16)simd.extract_msbs(lanes)
}

@(private)
lanesOf :: #force_inline proc(mask: u16) -> Lanes {
	BITS :: Lanes{1, 2, 4, 8, 16, 32, 64, 128, 1, 2, 4, 8, 16, 32, 64, 128}
	both := transmute(Lanes)#simd[8]u16{0 ..< 8 = mask}
	bytes := simd.swizzle(both, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1, 1, 1, 1)
	return simd.lanes_eq(bytes & BITS, BITS)
}

// Leaves only the cells that are in a square of them that is not fine.
@(private)
inSquares :: proc(flashes: ^Flashes, cells: []u16) {
	// Each cell is taken together with the next one, and then these two with the same so much
	// further on: with SQUARE_MAX or less, that is all of a square's.
	first := min(flashes.square - 1, 1)
	steps := [2]int{first, flashes.square - 1 - first}
	across := [2]u32{u32(steps[0]), u32(steps[1])}
	count, beside := len(cells), flashes.beside[:len(cells)]
	#no_bounds_check {
		// First only the upper left cell of each square: all to the right of it, and below.
		for word in 0 ..< count - 1 {
			all := u32(cells[word]) | u32(cells[word + 1]) << LANES
			all &= all >> across[0]
			beside[word] = u16(all & (all >> across[1]))
		}
		all := u32(cells[count - 1])
		all &= all >> across[0]
		beside[count - 1] = u16(all & (all >> across[1]))
		for step in steps {
			further := step * flashes.stride / LANES
			if further == 0 {
				continue
			}
			for word in 0 ..< count - further {
				beside[word] &= beside[word + further]
			}
			slice.zero(beside[max(count - further, 0):])
		}
		// And from there all of it.
		for step in steps {
			if step > 0 {
				further := step * flashes.stride / LANES
				for word := count - 1; word >= further; word -= 1 {
					beside[word] |= beside[word - further]
				}
			}
		}
		before: u32
		for &ones, word in cells {
			any := before | u32(beside[word]) << LANES
			before = u32(beside[word])
			any |= any << across[0]
			ones = u16((any | any << across[1]) >> LANES)
		}
	}
}
