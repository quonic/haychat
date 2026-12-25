package flash

// The flashes that somebody sees in the window (#142), whichever pixels of whichever GIF make them:
// parts of a picture, or several GIFs, can flash in turn, and none of them too often by itself.
//
// WCAG calls two changes one way and back a flash, and adds up the areas of those that are there at
// once. So a pixel is away at some instant of a flash when it is brighter than it was at an earlier
// instant of the same flash and than it is at a later one, or darker than at both. There is a flash
// when the pixels that are away at one instant cover a quarter of a field of ten degrees. Another
// flash is one that begins when that one has ended, or later; what overlaps is one flash. More than
// three in a second are four one after the other in one field, with all their changes within a
// second.
//
// Nothing else about the pixels matters, because a sender could use it: which of them become
// brighter and which darker, when each of them began, whether it changes in steps, or once more
// beforehand. But no change can be in two flashes, and further changes the same way are one: a
// pixel that becomes brighter, darker and brighter again has flashed bright or dark, but not both.
//
// So each GIF keeps the cells of its pictures of the last second (Flashes.pictures), and the
// question is whether there are three moments that divide the second into four parts, and a moment
// in each part, so that enough cells are away at each of the four, no change being used twice. Most
// GIFs are done with a quick look that asks for less (Part, Search_inTurn). For the others it is
// asked for all fields together, then for halves of them, down to one field (Window_search).
//
// It is stricter than WCAG in one thing: when a large area blinks, one part of it can stand for the
// bright flashes and the rest for the dark ones between them. So what fills half a field or more
// stops when it blinks more than twice a second: that is five changes, and four flashes in turn.

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "core:simd"
import "core:slice"
import "core:time"

// Some cells of one GIF, counted in tiles of the window. All GIFs start at the same left edge.
Counted :: struct {
	top:     int, // of the first row, in tiles
	columns: int,
	rows:    int,
	cell:    f32, // the area of one, in square points
	sums:    [dynamic]u32, // the cells above and to the left of each corner of a tile
}

// Cells that have gone one way and back with any flash that has all moments from `from` to `to`,
// and are away meanwhile from `begin` until `end`.
Part :: struct {
	value:         Value,
	from, to:      int, // moments: changes come with the pictures of these
	begin, end:    int, // within them
	using counted: Counted,
}

// What is counted, and each of them stops a GIF.
Count :: enum u8 {
	Often, // how often each pixel turns by itself
	InASecond, // four flashes in a second, one after the other
	AtOnce, // and the simpler count of these
}

Window :: struct {
	without:     bit_set[Count], // to measure the others alone (dev/tools/gif-flashes)
	bounds:      Maybe(Bounds), // others than BOUNDS, for tests
	// The frames of the last second that had new pictures.
	moments:     [dynamic]Moment,
	firstMoment: int, // the number of moments[0]
	parts:       [dynamic]Part, // by `to`
	spare:       [dynamic][dynamic]u32, // Part.sums for the next ones
	gifs:        [dynamic]^GIF,
	kinds:       Kinds,
	sets:        [SETS][dynamic]u32, // Window_atOnce's
	search:      Search,
}

Moment :: struct {
	at:      time.Tick,
	flashed: bool, // Window_atOnce has counted a flash
}

// A GIF that plays, or has ended within the last second: what it showed still counts.
GIF :: struct {
	id:      u64,
	ended:   bool,
	flashes: Flashes,
	recent:  u32, // Flashes_add's for its newest picture
	// What went back at once with its picture of a moment: the set and where it was, or nothing
	// (-1).
	set:     int,
	went:    Counted,
	wentAt:  int,
}

Window_destroy :: proc(window: ^Window) {
	for gif in window.gifs {
		GIF_destroy(gif)
	}
	delete(window.gifs)
	for part in window.parts {
		delete(part.sums)
	}
	delete(window.parts)
	delete(window.moments)
	Window_freeBuffers(window)
	window^ = {}
}

// What is kept only to be used again.
@(private = "file")
Window_freeBuffers :: proc(window: ^Window) {
	for sums in window.spare {
		delete(sums)
	}
	delete(window.spare)
	delete(window.kinds.kinds)
	for set in window.sets {
		delete(set)
	}
	Search_destroy(&window.search)
	window.spare, window.kinds, window.sets = nil, {}, {}
}

@(private = "file")
GIF_destroy :: proc(gif: ^GIF) {
	Flashes_destroy(&gif.flashes)
	delete(gif.went.sums)
	free(gif)
}

// A GIF has ended. What it showed counts until it is a second old.
Window_forget :: proc(window: ^Window, id: u64) {
	for gif in window.gifs {
		if gif.id == id {
			gif.ended = true
		}
	}
}

// The window is about to draw a frame with new pictures: what Window_show is told from
// now on is seen together. now never goes back.
Window_nextFrame :: proc(window: ^Window, now: time.Tick) {
	Window_forgetOld(window, now)
	append(&window.moments, Moment{at = now})
}

// Forgets what is more than a second old by now. Returns whether there is anything left of GIFs
// that have ended.
Window_forgetOld :: proc(window: ^Window, now: time.Tick) -> (left: bool) {
	old := 0
	for moment in window.moments {
		if time.tick_diff(moment.at, now) < TIME &&
		   len(window.moments) - old < MOMENTS_MAX {
			break
		}
		old += 1
	}
	remove_range(&window.moments, 0, old)
	window.firstMoment += old
	kept := 0
	for part in window.parts {
		if part.from < window.firstMoment {
			append(&window.spare, part.sums)
			continue
		}
		window.parts[kept] = part
		kept += 1
	}
	resize(&window.parts, kept)
	kept = 0
	for gif in window.gifs {
		recent := GIF_recent(window, gif)
		if gif.ended && recent == 0 {
			GIF_destroy(gif)
			continue
		}
		left ||= gif.ended
		// And the one before, from which the oldest of the changes went.
		Flashes_keep(&gif.flashes, recent + 1)
		window.gifs[kept] = gif
		kept += 1
	}
	resize(&window.gifs, kept)
	if kept == 0 {
		// Nothing may play for hours now, and a GIF can have made these large.
		Window_freeBuffers(window)
		shrink(&window.parts)
	}
	return
}

// How many of its pictures are of the last second.
@(private = "file")
GIF_recent :: proc(window: ^Window, gif: ^GIF) -> int {
	for picture, index in gif.flashes.pictures[:gif.flashes.pictureCount] {
		if picture.moment < window.firstMoment {
			return index
		}
	}
	return gif.flashes.pictureCount
}

// The pictures of the last frame got on screen a little later than Window_nextFrame
// was told.
Window_shownAt :: proc(window: ^Window, at: time.Tick) {
	if count := len(window.moments); count > 0 {
		window.moments[count - 1].at = at
	}
}

// Whether the window would flash too much if the GIF showed this picture in this frame, drawn as
// large as this and so far down in the window, in points. If not, it counts as shown; if so, the
// GIF is forgotten. A GIF has one picture in a frame at most.
Window_show :: proc(
	window: ^Window,
	id: u64,
	pixels: []u8,
	width, height: int,
	drawn: [2]f32,
	top: f32,
) -> (
	tooMuch: bool,
) {
	gif := Window_gif(window, id, width, height)
	flashes := &gif.flashes
	pictures := min(GIF_recent(window, gif) + 1, 32)
	gif.recent = max(u32) >> uint(32 - pictures)
	moment := window.firstMoment + len(window.moments) - 1
	_ = Flashes_add(flashes, pixels, width, height, drawn, gif.recent, moment, top)

	tooOften: f32
	for other in window.gifs {
		if !other.ended && GIF_recent(window, other) > 0 {
			tooOften += other.flashes.tooOften
		}
	}
	before := len(window.parts)
	tooMuch = tooOften >= AREA && .Often not_in window.without
	if !tooMuch && .InASecond not_in window.without {
		Window_addParts(window, gif)
		tooMuch = len(window.parts) > before && Window_tooMany(window)
	}
	// The last one, because it notes a flash that everybody sees.
	if !tooMuch && .AtOnce not_in window.without {
		tooMuch = Window_atOnce(window, gif)
	}
	if tooMuch {
		// Nobody sees it.
		for len(window.parts) > before {
			append(&window.spare, pop(&window.parts).sums)
		}
		Flashes_takeBack(flashes)
		gif.ended = true
	}
	return
}

@(private = "file")
Window_gif :: proc(
	window: ^Window,
	id: u64,
	width, height: int,
) -> ^GIF {
	for gif in window.gifs {
		if gif.id == id && !gif.ended {
			if gif.flashes.width == width && gif.flashes.height == height {
				return gif
			}
			gif.ended = true
		}
	}
	gif := new(GIF)
	gif.id = id
	append(&window.gifs, gif)
	return gif
}

// ── Tiles ────────────────────────────────────────────────────────

// The tiles that a GIF is in, when it is so far down in the window, in points.
@(private = "file")
countedOf :: proc(flashes: ^Flashes, top: f32) -> Counted {
	first := tileRow(flashes, top, 0)
	return {
		top     = first,
		columns = tileColumn(flashes, flashes.columns - 1) + 1,
		rows    = tileRow(flashes, top, flashes.rows - 1) - first + 1,
		cell    = flashes.cell.x * flashes.cell.y,
	}
}

// The tiles that a cell's upper left corner is in.
@(private = "file")
tileColumn :: #force_inline proc(flashes: ^Flashes, column: int) -> int {
	return int(f32(column) * flashes.cell.x / TILE)
}
@(private = "file")
tileRow :: #force_inline proc(flashes: ^Flashes, top: f32, row: int) -> int {
	return int(math.floor((top + f32(row) * flashes.cell.y) / TILE))
}

// Which column of tiles a cell is in, and all of its LANES that are in the same one.
InTile :: struct {
	column: u16,
	cells:  u16,
}

@(private)
Flashes_readTiles :: proc(flashes: ^Flashes) {
	for &tile, column in flashes.tiles {
		tile = {
			column = u16(tileColumn(flashes, column)),
		}
		word := flashes.tiles[column / LANES * LANES:][:LANES]
		for &other, lane in word[:column % LANES + 1] {
			if other.column == tile.column {
				other.cells |= 1 << uint(column % LANES)
				tile.cells |= 1 << uint(lane)
			}
		}
	}
}

// Counts these cells of a row, from this column on, with the row's tiles.
@(private = "file")
countIn :: #force_inline proc(flashes: ^Flashes, sums: []u32, column: int, cells: u16) {
	for bits := cells; bits != 0; {
		tile := flashes.tiles[column + int(intrinsics.count_trailing_zeros(bits))]
		sums[tile.column + 1] += u32(intrinsics.count_ones(bits & tile.cells))
		bits &~= tile.cells
	}
}

// Counts the cells of a picture that was so far down.
@(private = "file")
Flashes_count :: proc(
	flashes: ^Flashes,
	top: f32,
	cells: []u16,
	allocator := context.temp_allocator,
) -> Counted {
	counted := countedOf(flashes, top)
	counted.sums = make([dynamic]u32, Counted_size(counted), allocator)
	words := flashes.stride / LANES
	for row in 0 ..< flashes.rows {
		down := tileRow(flashes, top, row) - counted.top + 1
		sums := counted.sums[down * (counted.columns + 1):]
		for ones, word in cells[row * words:][:words] {
			countIn(flashes, sums, word * LANES, ones)
		}
	}
	Counted_sumUp(&counted)
	return counted
}

// Room for the counts: a row and a column more than there are tiles, both always 0.
@(private = "file")
Counted_size :: #force_inline proc(counted: Counted) -> int {
	return (counted.columns + 1) * (counted.rows + 1)
}

// From the cells in each tile to the ones above and to the left of each corner, in place.
@(private = "file")
Counted_sumUp :: proc(counted: ^Counted) {
	stride, sums := counted.columns + 1, counted.sums[:]
	for row := stride; row < len(sums); row += stride {
		inRow: u32
		for column in 1 ..= counted.columns {
			inRow += sums[row + column]
			sums[row + column] = sums[row - stride + column] + inRow
		}
	}
}

// How many tiles a field is large. It covers one more each way than it is, so that no field between
// them has more.
@(private = "file")
fieldTiles :: proc() -> [2]int {
	field := FIELD
	return {
		int(math.ceil(field.x / TILE)) + 1,
		int(math.ceil(field.y / TILE)) + 1,
	}
}

// How much has flashed too often by itself, in the field with the most, in square points.
Flashes_oftenArea :: proc(flashes: ^Flashes) -> f32 {
	any: u16
	for &cells, word in flashes.near {
		cells = maskOf(load(flashes.often, word * LANES))
		any |= cells
	}
	if any == 0 {
		return 0
	}
	return mostIn({Flashes_count(flashes, flashes.pictures[0].top, flashes.near)})
}

// Fields whose first tile is one of these.
@(private = "file")
Fields :: struct {
	left, right, top, bottom: int, // right and bottom are the last ones
}

// The most that these have together in one field, in square points.
@(private = "file")
mostIn :: proc(all: []Counted) -> (most: f32) {
	field := fieldTiles()
	top, bottom, columns := max(int), min(int), 0
	for counted in all {
		top = min(top, counted.top)
		bottom = max(bottom, counted.top + counted.rows)
		columns = max(columns, counted.columns)
	}
	for row in top ..= max(bottom - field.y, top) {
		for column in 0 ..= max(columns - field.x, 0) {
			fields := Fields{column, column, row, row}
			area: f32
			for counted in all {
				area += areaInAny(counted, fields)
			}
			most = max(most, area)
		}
	}
	return
}

// What lies in any of these fields.
@(private = "file")
areaInAny :: #force_inline proc(counted: Counted, fields: Fields) -> f32 {
	field := fieldTiles()
	return areaBetween(
		counted,
		fields.left,
		fields.right + field.x,
		fields.top,
		fields.bottom + field.y,
	)
}

// And in each of them.
@(private = "file")
areaInEach :: #force_inline proc(counted: Counted, fields: Fields) -> f32 {
	field := fieldTiles()
	return areaBetween(
		counted,
		fields.right,
		fields.left + field.x,
		fields.bottom,
		fields.top + field.y,
	)
}

@(private = "file")
areaBetween :: #force_inline proc(counted: Counted, left, right, top, bottom: int) -> f32 {
	first, last := min(left, counted.columns), min(right, counted.columns)
	above := clamp(top - counted.top, 0, counted.rows) * (counted.columns + 1)
	below := clamp(bottom - counted.top, 0, counted.rows) * (counted.columns + 1)
	if first >= last || above >= below {
		return 0
	}
	sums := counted.sums[:]
	cells := sums[below + last] - sums[below + first]
	cells -= sums[above + last] - sums[above + first]
	return f32(cells) * counted.cell
}

// ── Parts ────────────────────────────────────────────────────────

// One kind of the cells that went back with a GIF's newest picture, by how many pictures ago they
// were away, and how many ago they had last been as they are now, or beyond.
@(private = "file")
Kind :: struct {
	away, before:  int,
	using counted: Counted,
}

@(private = "file")
Kinds :: struct {
	kinds: [dynamic]Kind,
	// Which one it is by away and before, counted from 1.
	at:    [PICTURES_MAX][PICTURES_MAX]u8,
}

@(private = "file")
Window_kindOf :: proc(window: ^Window, flashes: ^Flashes, away, before: int) -> ^Kind {
	before, kinds := before, &window.kinds
	if kinds.at[away][before] == 0 && len(kinds.kinds) >= window.search.bounds.kinds {
		before = away + 1
	}
	index := &kinds.at[away][before]
	if index^ == 0 {
		counted := countedOf(flashes, flashes.pictures[away].top)
		counted.sums = pop_safe(&window.spare) or_else make([dynamic]u32)
		clear(&counted.sums)
		resize(&counted.sums, Counted_size(counted))
		append(&kinds.kinds, Kind{away, before, counted})
		index^ = u8(len(kinds.kinds))
	}
	return &kinds.kinds[index^ - 1]
}

// Notes which cells were away in one of the GIF's pictures and have gone back with its newest one.
// It is what GIF_away finds, and a little more: a cell's own values are counted wherever all cells
// of a square have changed within the last second, whichever way and whenever each of them did.
@(private = "file")
Window_addParts :: proc(window: ^Window, gif: ^GIF) {
	window.search.bounds = window.bounds.? or_else BOUNDS
	flashes := &gif.flashes
	recent := GIF_recent(window, gif)
	count := flashes.pictureCount
	if recent < 2 || count < 3 {
		return
	}
	for value in Value {
		if flashes.turns[value].turns == nil {
			continue
		}
		rule := RULES[value]
		darkest := rule.darkest
		cells := [Plane][PICTURES_MAX][^]u8 {
			.Own  = picturesOf(flashes, value, .Own),
			.Mean = picturesOf(flashes, value, .Mean),
		}
		// Where anything has changed within the last second.
		near, followed := flashes.near, &flashes.turns[value].followed
		for &ones, word in near {
			since := load(followed[.Own].since, word * LANES)
			ones = maskOf(simd.lanes_lt(since, Lanes(u8(recent))))
		}
		inSquares(flashes, near)
		for &ones, word in near {
			since := load(followed[.Mean].since, word * LANES)
			ones |= maskOf(simd.lanes_lt(since, Lanes(u8(recent))))
		}

		for row in 0 ..< flashes.rows {
			for column := 0; column < flashes.columns; column += LANES {
				at := row * flashes.stride + column
				if near[at / LANES] == 0 {
					continue // most of a picture
				}
				counts := lanesOf(near[at / LANES])
				now, least, most: [Plane]Lanes
				for plane in Plane {
					now[plane] = loadFrom(&cells[plane], 0, at)
					least[plane] = 255
				}
				for away in 1 ..< recent {
					// Those that are back for the first time.
					was: [Plane]Lanes
					bright, dark, back, more: Lanes
					for plane in Plane {
						change := rule.change[plane]
						was[plane] = loadFrom(&cells[plane], away, at)
						bright |= changesBy(now[plane], was[plane], change, darkest)
						dark |= changesBy(was[plane], now[plane], change, darkest)
						back |= changesBy(least[plane], was[plane], change, darkest)
					}
					bright &= counts &~ back
					back = {}
					for plane in Plane {
						back |= changesBy(was[plane], most[plane], rule.change[plane], darkest)
						least[plane] = simd.min(least[plane], was[plane])
						most[plane] = simd.max(most[plane], was[plane])
						more |= simd.lanes_gt(least[plane], now[plane])
						more |= simd.lanes_lt(most[plane], now[plane])
					}
					dark &= counts &~ back
					for before in away + 1 ..< min(recent + 1, count) {
						if simd.reduce_or(bright | dark) == 0 {
							break
						}
						up, down: Lanes
						for plane in Plane {
							change, one := rule.change[plane], loadFrom(&cells[plane], before, at)
							up |= changesBy(one, was[plane], change, darkest)
							down |= changesBy(was[plane], one, change, darkest)
						}
						found := bright & up | dark & down
						bright &~= found
						dark &~= found
						if bits := maskOf(found); bits != 0 {
							kind := Window_kindOf(window, flashes, away, before)
							y := tileRow(flashes, flashes.pictures[away].top, row) - kind.top + 1
							sums := kind.sums[y * (kind.columns + 1):]
							countIn(flashes, sums, column, bits)
						}
					}
					if simd.reduce_or(more) == 0 {
						break
					}
				}
			}
		}
		for &kind in window.kinds.kinds {
			window.kinds.at[kind.away][kind.before] = 0
			Counted_sumUp(&kind.counted)
			append(
				&window.parts,
				Part {
					value = value,
					from = flashes.pictures[kind.before - 1].moment,
					to = flashes.pictures[0].moment,
					begin = flashes.pictures[kind.away].moment,
					end = flashes.pictures[kind.away - 1].moment,
					counted = kind.counted,
				},
			)
		}
		clear(&window.kinds.kinds)
	}
}

// ── Flashes at once ──────────────────────────────────────────────

// The other count, from before the search below, and simpler: a moment is a flash when enough cells
// at once go back on a change that is less than a second old, and all of them become brighter, or
// all darker, or their changes before came at once too. Those cells can only be in another flash
// with two more changes. The search leaves out flashes that need slightly more than a second for
// both changes of all four. This counts when they end, so where it finds them it stops them from
// three times a second. It is not enough alone: a sender can let pixels that flash together begin
// one after the other and some of them become dark while others become bright.

// The sets of cells that are counted together: brighter, darker, and, SINCE + n, the
// ones whose change before is n pictures old, from 1 to 31.
@(private = "file")
BRIGHTER :: 0
@(private = "file")
DARKER :: 1
@(private = "file")
SINCE :: 1
@(private = "file")
SETS :: SINCE + 32
@(private = "file")
Sets :: bit_set[0 ..< SETS;u64]

// The sets that a cell is in with the newest picture.
@(private = "file")
GIF_setsOf :: #force_inline proc(
	gif: ^GIF,
	at: int,
) -> (
	sets: Sets,
) {
	for &turns in gif.flashes.turns {
		if turns.turns == nil || turns.turns[at] & 1 == 0 || turns.used[at] & 2 != 0 {
			continue
		}
		if before := turns.turns[at] & gif.recent &~ 1; before != 0 {
			sets += {turns.wasUp[at] != 0 ? BRIGHTER : DARKER}
			sets += {SINCE + int(intrinsics.count_trailing_zeros(before))}
		}
	}
	return
}

// Whether any of these cells and the ones after it, LANES of them, turned with the newest picture.
@(private = "file")
GIF_turned :: #force_inline proc(gif: ^GIF, first: int) -> bool {
	turned: LaneBits
	for &turns in gif.flashes.turns {
		if turns.turns != nil {
			turned |= load(turns.turns, first)
		}
	}
	return simd.reduce_or(turned & LaneBits(1)) != 0
}

// Whether the GIF's newest picture ends the fourth flash within a second, together with what the
// other GIFs showed at the same moment.
@(private = "file")
Window_atOnce :: proc(
	window: ^Window,
	gif: ^GIF,
) -> bool {
	flashes := &gif.flashes
	gif.set = -1
	top := flashes.pictures[0].top
	went := countedOf(flashes, top)
	found: Sets
	for first := 0; first < len(flashes.often); first += LANES {
		if !GIF_turned(gif, first) {
			continue
		}
		for at in first ..< first + LANES {
			for &turns in flashes.turns {
				if turns.turns != nil && turns.turns[at] & 1 != 0 {
					turns.used[at] = turns.used[at] & 1 << 1
				}
			}
			sets := GIF_setsOf(gif, at)
			if sets == {} {
				continue
			}
			x := tileColumn(flashes, at % flashes.stride) + 1
			y := tileRow(flashes, top, at / flashes.stride) - went.top + 1
			for set in sets {
				if set not_in found {
					found += {set}
					clear(&window.sets[set])
					resize(&window.sets[set], Counted_size(went))
				}
				window.sets[set][y * (went.columns + 1) + x] += 1
			}
		}
	}
	most: f32
	for set in found {
		went.sums = window.sets[set]
		Counted_sumUp(&went)
		if f32(went.sums[len(went.sums) - 1]) * went.cell <= most {
			continue // all of it is not more
		}
		if area := mostIn({went}); area > most {
			most = area
			gif.set = set
		}
	}
	if gif.set < 0 {
		return false
	}
	went.sums = window.sets[gif.set]
	window.sets[gif.set] = gif.went.sums
	gif.went = went
	gif.wentAt = flashes.pictures[0].moment

	all := make([dynamic]Counted, context.temp_allocator)
	for other in window.gifs {
		if !other.ended && other.set >= 0 && other.wentAt == gif.wentAt {
			append(&all, other.went)
		}
	}
	if mostIn(all[:]) < AREA {
		return false
	}
	newest := gif.wentAt - window.firstMoment
	before := 0
	for moment in window.moments[:newest] {
		before += int(moment.flashed)
	}
	if before >= FLASHES_MAX {
		return true
	}
	window.moments[newest].flashed = true
	for other in window.gifs {
		if !other.ended && other.set >= 0 && other.wentAt == gif.wentAt {
			GIF_use(other)
		}
	}
	return false
}

// The cells of its set have ended a flash with its newest picture.
@(private = "file")
GIF_use :: proc(gif: ^GIF) {
	flashes := &gif.flashes
	for first := 0; first < len(flashes.often); first += LANES {
		if !GIF_turned(gif, first) {
			continue
		}
		for at in first ..< first + LANES {
			if gif.set not_in GIF_setsOf(gif, at) {
				continue
			}
			for &turns in flashes.turns {
				if turns.turns != nil && turns.turns[at] & 1 != 0 {
					turns.used[at] |= 1
				}
			}
		}
	}
}

// ── Four flashes in a second ─────────────────────────────────────

// The moments of a second that the search has room for. There are about half as many, because GIFs
// change in frames that are nearly a beat apart (State_playPictures).
MOMENTS_MAX :: 64

// What the count may cost for one picture, whatever it shows: a sender must not decide that. A GIF
// for which it is not enough stops.
Bounds :: struct {
	// Of the cells of a picture that can be told apart (Kind). Further ones are counted as if they
	// had been as they are now until they were away, which makes the quick look ask for less, never
	// for more.
	kinds:       int,
	partBytes:   int, // of the Parts of the last second
	searchBytes: int, // of all that the exact search finds out
	// Of the exact search, about in nanoseconds: how many cells it looks at, 16 at a time, and as
	// much more for its other steps as they take. It is asked before each step, so what one takes
	// can come on top.
	work:        int,
}
BOUNDS :: Bounds {
	kinds       = 64,
	partBytes   = 64 << 20,
	searchBytes = 64 << 20,
	work        = 1 << 27,
}
@(private = "file")
WORK_WORD :: 1 << 2
@(private = "file")
WORK_LOOKUP :: 1 << 7
@(private = "file")
WORK_FIELDS :: 1 << 16

// The last stage moves the field by so many points, and it covers as much more than it is.
@(private = "file")
FIELD_STEP :: 2

// What the search works with. All moments in it are counted from the first of the last second.
Search :: struct {
	value:     Value,
	count:     int, // of the moments
	// The quick look.
	parts:     [dynamic]Found, // by `to`
	// How much is away after each moment by what begins at another one or later and is back at a
	// third or before: count * count * count of them. And the most of it at any moment.
	away:      [dynamic]f64,
	most:      [MOMENTS_MAX][MOMENTS_MAX]f64,
	latest:    [FLASHES_MAX + 1]int, // when each of the four flashes has to end
	// The exact one, with all it has found out for this picture.
	seen:      [dynamic][MOMENTS_MAX + 1]int, // GIF_seen's, by GIF
	changes:   map[Two]^Changes,
	cells:     [dynamic]u16, // GIF_away's
	left:      [dynamic]int, // GIF_shared's: the words that have any
	aways:     map[Span]^Away,
	pairs:     map[Pair]^Shared,
	bounds:    Bounds,
	work:      int,
	bytes:     int,
	failed:    map[Failed]bool, // in the fields that are looked at
	fours:     int, // how often Window_isFour was asked
	// The most of the flashes of each Four that count, by how much each of the four does.
	worth:     [WEIGHTS][FOURS]u8,
	worthRead: bool,
}

// A Part, and how much of it is in the fields that are looked at.
@(private = "file")
Found :: struct {
	from, to, begin, end: int,
	area:                 f64,
}

// A flash with all its changes from one moment to another, and when it is looked at: after `at`.
@(private = "file")
Flash :: struct {
	from, at, to: int,
}

// The same by the pictures of one GIF: the one that is there then, the last one before the flash
// and the first one after it.
@(private = "file")
Span :: struct {
	gif, at, before, after: u8,
}

// Two pictures of a GIF.
@(private = "file")
Two :: struct {
	gif, older, newer: u8,
}

// The cells that have become brighter or darker from one to the other, by their means or because
// they are in a square that has.
@(private = "file")
Changes :: struct {
	up, down: []u16, // a bit for each
}

// The cells that are away then.
@(private = "file")
Away :: struct {
	bright, dark:  []u16, // a bit for each
	using counted: Counted,
}

// Two flashes, one after the other, and the pictures before and after the moment between them.
@(private = "file")
Pair :: struct {
	one, two:      Span,
	before, after: u8,
}

// The cells that are away in both of them, but with the same change.
@(private = "file")
Shared :: struct {
	cells:         []u16, // a bit for each
	using counted: Counted,
}

// After so many flashes, the last of them this one, there are not enough others.
@(private = "file")
Failed :: struct {
	count: int,
	flash: Flash,
}

@(private = "file")
Search_destroy :: proc(search: ^Search) {
	delete(search.parts)
	delete(search.away)
	delete(search.cells)
	delete(search.left)
	delete(search.seen)
	search^ = {}
}

@(private = "file")
Window_tooMany :: proc(window: ^Window) -> bool {
	search := &window.search
	search.count = len(window.moments)
	search.work, search.bytes = 0, 0
	partBytes := 0
	for part in window.parts {
		partBytes += slice.size(part.sums[:])
	}
	if partBytes > search.bounds.partBytes {
		return true
	}
	field := fieldTiles()
	for value in Value {
		fields := Fields {
			top    = max(int),
			bottom = min(int),
		}
		for part in window.parts {
			if part.value == value {
				fields.right = max(fields.right, part.columns - field.x)
				fields.top = min(fields.top, part.top)
				fields.bottom = max(fields.bottom, part.top + part.rows - field.y)
			}
		}
		if fields.top == max(int) {
			continue
		}
		fields.bottom = max(fields.bottom, fields.top)
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		search.value = value
		search.changes = make(map[Two]^Changes, context.temp_allocator)
		search.aways = make(map[Span]^Away, context.temp_allocator)
		search.pairs = make(map[Pair]^Shared, context.temp_allocator)
		search.failed = make(map[Failed]bool, context.temp_allocator)
		clear(&search.seen)
		for gif in window.gifs {
			append(&search.seen, GIF_seen(window, gif))
		}
		if Window_search(window, fields) {
			return true
		}
	}
	return false
}

// Which of the GIF's pictures was there before each moment, and after the last one. -1: none.
@(private = "file")
GIF_seen :: proc(window: ^Window, gif: ^GIF) -> (seen: [MOMENTS_MAX + 1]int) {
	picture := 0
	for index := len(window.moments); index >= 0; index -= 1 {
		for picture < gif.flashes.pictureCount &&
		    gif.flashes.pictures[picture].moment >= window.firstMoment + index {
			picture += 1
		}
		seen[index] = picture < gif.flashes.pictureCount ? picture : -1
	}
	return
}

// Whether one of these fields has four flashes. It is asked of all of them together first: of what
// lies in any of them, and as much of it shared as lies in each.
@(private = "file")
Window_search :: proc(window: ^Window, fields: Fields) -> bool {
	search := &window.search
	search.work += WORK_FIELDS
	clear(&search.parts)
	for part in window.parts {
		if part.value != search.value {
			continue
		}
		if area := areaInAny(part, fields); area > 0 {
			append(
				&search.parts,
				Found {
					from = part.from - window.firstMoment,
					to = part.to - window.firstMoment,
					begin = part.begin - window.firstMoment,
					end = part.end - window.firstMoment,
					area = f64(area),
				},
			)
		}
	}
	if !Search_inTurn(search) {
		return false
	}
	Search_sumUp(search)
	clear(&search.failed)
	four: [FLASHES_MAX + 1]Flash
	if !Window_goOn(window, fields, &four, 0) {
		return false
	}
	across, down := fields.right - fields.left, fields.bottom - fields.top
	if across == 0 && down == 0 {
		return true
	}
	first, second := fields, fields
	if across >= down {
		first.right = fields.left + across / 2
		second.left = first.right + 1
	} else {
		first.bottom = fields.top + down / 2
		second.top = first.bottom + 1
	}
	return(
		Window_search(window, first) ||
		Window_search(window, second) \
	)
}

// Whether there are four flashes one after the other, whatever changes they share. Each time the
// one that ends first is taken: whatever comes after another one also comes after that.
@(private = "file")
Search_inTurn :: proc(search: ^Search) -> bool {
	flashes, begin, next := 0, 0, 0
	away: [MOMENTS_MAX]f64 // after each moment
	for to in 1 ..< search.count {
		more: [MOMENTS_MAX]f64 // from each moment on, or less
		any := false
		for ; next < len(search.parts) && search.parts[next].to == to; next += 1 {
			if part := search.parts[next]; part.from >= begin {
				more[part.begin] += part.area
				more[part.end] -= part.area
				any = true
			}
		}
		if !any {
			continue
		}
		area, most: f64
		for moment in begin ..< to {
			area += more[moment]
			away[moment] += area
			most = max(most, away[moment])
		}
		if most >= AREA {
			flashes += 1
			if flashes > FLASHES_MAX {
				return true
			}
			begin = to
			away = {}
		}
	}
	return false
}

@(private = "file")
Search_sumUp :: proc(search: ^Search) {
	count := search.count
	clear(&search.away)
	resize(&search.away, count * count * count)
	away := search.away[:]
	for part in search.parts {
		away[(part.from * count + part.begin) * count + part.to] += part.area
		away[(part.from * count + part.end) * count + part.to] -= part.area
	}
	// From what begins and ends at a moment to what is there after it.
	for from in 0 ..< count {
		for at in from * count + 1 ..< (from + 1) * count {
			row, before := away[at * count:][:count], away[(at - 1) * count:][:count]
			for &area, to in row {
				area += before[to]
			}
		}
	}
	// Whatever begins later too.
	for from := count - 2; from >= 0; from -= 1 {
		later := away[(from + 1) * count * count:][:count * count]
		for &area, index in away[from * count * count:][:count * count] {
			area += later[index]
		}
	}
	// And whatever ends before.
	for from in 0 ..< count {
		search.most[from] = {}
		for at in from ..< count {
			area: f64
			for &one, to in away[(from * count + at) * count:][:count] {
				area += one
				one = area
				search.most[from][to] = max(search.most[from][to], area)
			}
		}
	}
	latest := count - 1
	for flash := FLASHES_MAX; flash >= 0; flash -= 1 {
		search.latest[flash] = latest
		from := latest - 1
		for from > 0 && search.most[from][latest] < AREA {
			from -= 1
		}
		latest = from
	}
}

// Whether there are more flashes after the first ones of these four, until there are all of them.
// Any two that follow each other have half a field together without using a change twice. With more
// room between its ends a flash has only more cells, so each one begins where the one before ends,
// and the last one ends with the second.
@(private = "file")
Window_goOn :: proc(
	window: ^Window,
	fields: Fields,
	four: ^[FLASHES_MAX + 1]Flash,
	count: int,
) -> bool {
	search := &window.search
	from := count > 0 ? four[count - 1].to : 0
	first := count == FLASHES_MAX ? search.count - 1 : from + 1
	for to in first ..= search.latest[count] {
		if search.most[from][to] < AREA {
			continue
		}
		for at in from ..< to {
			if search.away[(from * search.count + at) * search.count + to] < AREA {
				continue
			}
			search.work += WORK_LOOKUP
			if search.work > search.bounds.work || search.bytes > search.bounds.searchBytes {
				return true
			}
			next := Flash{from, at, to}
			area := Window_areaAway(window, next, fields)
			if area < AREA {
				continue
			}
			if count > 0 {
				area += Window_areaAway(window, four[count - 1], fields)
				if area < 2 * AREA ||
				   area - Window_areaShared(window, four[count - 1], next, fields) < 2 * AREA {
					continue
				}
			}
			four[count] = next
			if count == FLASHES_MAX {
				one := fields.left == fields.right && fields.top == fields.bottom
				if !one || Window_isFour(window, {fields.left, fields.top}, four^) {
					return true
				}
				continue
			}
			if search.failed[{count, next}] {
				continue
			}
			fours := search.fours
			if Window_goOn(window, fields, four, count + 1) {
				return true
			}
			if search.fours == fours {
				// Whichever ones came before.
				search.failed[{count, next}] = true
			}
		}
	}
	return false
}

@(private = "file")
Window_areaAway :: proc(window: ^Window, flash: Flash, fields: Fields) -> (area: f32) {
	for gif, index in window.gifs {
		if away := GIF_away(&window.search, gif, index, flash); away != nil {
			area += areaInAny(away, fields)
		}
	}
	return
}

@(private = "file")
Window_areaShared :: proc(window: ^Window, one, two: Flash, fields: Fields) -> (area: f32) {
	for gif, index in window.gifs {
		if shared := GIF_shared(&window.search, gif, index, one, two); shared != nil {
			area += areaInEach(shared, fields)
		}
	}
	return
}

@(private = "file")
Search_spanOf :: proc(
	search: ^Search,
	gif: ^GIF,
	index: int,
	flash: Flash,
) -> (
	span: Span,
	ok: bool,
) {
	seen := &search.seen[index]
	if gif.flashes.turns[search.value].turns == nil || seen[flash.at + 1] < 0 {
		return
	}
	before := seen[flash.from]
	if before < 0 {
		before = gif.flashes.pictureCount - 1
	}
	span = {u8(index), u8(seen[flash.at + 1]), u8(before), u8(seen[flash.to + 1])}
	return span, span.before > span.at && span.at > span.after
}

// The cells of the GIF that are away in the flash then, nil if there are none.
@(private = "file")
GIF_away :: proc(search: ^Search, gif: ^GIF, index: int, flash: Flash) -> ^Away {
	span, ok := Search_spanOf(search, gif, index, flash)
	if !ok {
		return nil
	}
	if known, found := search.aways[span]; found {
		return known
	}
	flashes := &gif.flashes
	size := flashes.stride * flashes.rows
	// Which are brighter or darker than with a picture before it, and those than with one after it.
	words := size / LANES
	clear(&search.cells)
	resize(&search.cells, words * 4)
	bright, dark := search.cells[:words], search.cells[words:][:words]
	thenDarker, thenBrighter := search.cells[words * 2:][:words], search.cells[words * 3:]
	for picture in span.at + 1 ..= span.before {
		changes := GIF_changes(search, gif, span.gif, picture, span.at)
		addTo(bright, changes.up)
		addTo(dark, changes.down)
	}
	for picture in span.after ..< span.at {
		changes := GIF_changes(search, gif, span.gif, span.at, picture)
		addTo(thenBrighter, changes.up)
		addTo(thenDarker, changes.down)
	}
	search.work += size / 16 * int(span.before - span.after) + size / 4
	any: u16
	for &cells, word in bright {
		cells &= thenDarker[word]
		dark[word] &= thenBrighter[word]
		thenDarker[word] = cells | dark[word]
		any |= cells | dark[word]
	}
	if any == 0 {
		search.aways[span] = nil
		return nil
	}
	away := new(Away, context.temp_allocator)
	away.bright = slice.clone(bright, context.temp_allocator)
	away.dark = slice.clone(dark, context.temp_allocator)
	away.counted = Flashes_count(flashes, flashes.pictures[span.at].top, thenDarker)
	search.bytes += slice.size(away.sums[:]) + slice.size(bright) * 2
	search.aways[span] = away
	return away
}

@(private = "file")
addTo :: proc(cells, more: []u16) {
	#no_bounds_check for &ones, word in cells {
		ones |= more[word]
	}
}

// What has changed from one picture to a newer one.
@(private = "file")
GIF_changes :: proc(search: ^Search, gif: ^GIF, index, older, newer: u8) -> ^Changes {
	two := Two{index, older, newer}
	if known, found := search.changes[two]; found {
		return known
	}
	flashes, rule := &gif.flashes, RULES[search.value]
	size := flashes.stride * flashes.rows
	search.work += size / 2
	own := [2][]u8 {
		Flashes_cells(flashes, int(older), search.value, .Own),
		Flashes_cells(flashes, int(newer), search.value, .Own),
	}
	means := [2][]u8 {
		Flashes_cells(flashes, int(older), search.value, .Mean),
		Flashes_cells(flashes, int(newer), search.value, .Mean),
	}
	changes := new(Changes, context.temp_allocator)
	changes.up = make([]u16, size / LANES, context.temp_allocator)
	changes.down = make([]u16, size / LANES, context.temp_allocator)
	search.bytes += slice.size(changes.up) * 2
	search.changes[two] = changes
	for cells, which in ([][]u16{changes.up, changes.down}) {
		from, to := which, 1 - which
		more: u16 // than those by the mean
		for &ones, word in cells {
			low, high := load(own[from], word * LANES), load(own[to], word * LANES)
			ones = maskOf(changesBy(low, high, rule.change[.Own], rule.darkest))
			low, high = load(means[from], word * LANES), load(means[to], word * LANES)
			flashes.near[word] = maskOf(changesBy(low, high, rule.change[.Mean], rule.darkest))
			more |= ones &~ flashes.near[word]
		}
		if more != 0 {
			inSquares(flashes, cells)
			for &ones, word in cells {
				ones |= flashes.near[word]
			}
		} else {
			copy(cells, flashes.near)
		}
	}
	return changes
}

// One plane of all pictures, for the loops that take most of the time.
@(private = "file")
picturesOf :: proc(
	flashes: ^Flashes,
	value: Value,
	plane: Plane,
) -> (
	pictures: [PICTURES_MAX][^]u8,
) {
	for picture in 0 ..< flashes.pictureCount {
		pictures[picture] = raw_data(Flashes_cells(flashes, picture, value, plane))
	}
	return
}

@(private = "file")
loadFrom :: #force_inline proc(
	pictures: ^[PICTURES_MAX][^]u8,
	#any_int picture: int,
	at: int,
) -> Lanes {
	return intrinsics.unaligned_load((^Lanes)(&pictures[picture][at]))
}

// The cells of the GIF that are away in both flashes, bright in one and dark in the other, and do
// not go back and forth again between the two: so both have the same change. nil if there are none.
@(private = "file")
GIF_shared :: proc(search: ^Search, gif: ^GIF, index: int, one, two: Flash) -> ^Shared {
	first := GIF_away(search, gif, index, one)
	second := GIF_away(search, gif, index, two)
	if first == nil || second == nil {
		return nil
	}
	seen := &search.seen[index]
	before := seen[two.from]
	if before < 0 {
		before = gif.flashes.pictureCount - 1
	}
	pair := Pair {
		before = u8(before),
		after  = u8(seen[one.to + 1]),
	}
	pair.one, _ = Search_spanOf(search, gif, index, one)
	pair.two, _ = Search_spanOf(search, gif, index, two)
	if known, found := search.pairs[pair]; found {
		return known
	}
	flashes := &gif.flashes
	size := flashes.stride * flashes.rows
	search.work += size / 2
	shared := new(Shared, context.temp_allocator)
	search.pairs[pair] = shared
	shared.cells = make([]u16, size / LANES, context.temp_allocator)
	top := flashes.pictures[pair.one.at].top
	// If it has moved, a cell may be in a field in one flash and not in the other. What is not
	// noted here only makes the answer stricter.
	left := &search.left
	clear(left)
	for &cells, word in shared.cells {
		if top != flashes.pictures[pair.two.at].top {
			break
		}
		cells = first.bright[word] & second.dark[word] | first.dark[word] & second.bright[word]
		cells &~= first.bright[word] & second.bright[word] | first.dark[word] & second.dark[word]
		if cells != 0 {
			append(left, word)
		}
	}
	// Not the ones that go back by the end of the first flash, and once more before the second one:
	// they are away in each with a change of its own.
	for then := min(int(pair.one.at) - 2, int(pair.before)); then > int(pair.two.at); then -= 1 {
		last := GIF_changes(search, gif, pair.one.gif, u8(then), pair.two.at)
		for back in max(then + 1, int(pair.after)) ..< int(pair.one.at) {
			if len(left) == 0 {
				break
			}
			once := GIF_changes(search, gif, pair.one.gif, pair.one.at, u8(back))
			again := GIF_changes(search, gif, pair.one.gif, u8(back), u8(then))
			search.work += len(left) * WORK_WORD
			kept := 0
			for word in left {
				falls := once.down[word] & again.up[word] & last.down[word]
				rises := once.up[word] & again.down[word] & last.up[word]
				cells := &shared.cells[word]
				cells^ &~= first.bright[word] & falls | first.dark[word] & rises
				if cells^ != 0 {
					left[kept] = word
					kept += 1
				}
			}
			resize(left, kept)
		}
	}
	shared.counted = Flashes_count(flashes, top, shared.cells)
	search.bytes += slice.size(shared.sums[:]) + slice.size(shared.cells)
	return shared
}

// In which of four flashes a cell is, a bit for each, and above them which two that follow each
// other it is not in both of, because they have the same change.
@(private = "file")
FOURS :: 1 << (4 + 3)
// How much each of the four counts: 0, 1 or 2, not all 0.
@(private = "file")
WEIGHTS :: 3 * 3 * 3 * 3 - 1

// Whether four flashes that follow each other have a quarter of one field each, when no cell uses a
// change twice. The field begins with this tile.
//
// Each cell can be used for some of the flashes, and it is asked whether they can be shared out so
// that each flash has enough. That is so if, however much each of the flashes counts, the cells are
// worth enough together. With counts of 0, 1 and 2 that may be asked too little, which only makes
// the answer stricter.
@(private = "file")
Window_isFour :: proc(window: ^Window, tile: [2]int, four: [FLASHES_MAX + 1]Flash) -> bool {
	STEPS :: TILE / FIELD_STEP
	search := &window.search
	search.fours += 1
	field := FIELD
	field += FIELD_STEP
	for down in 0 ..< STEPS {
		// By the step across from which on they are in the field, or less.
		areas: [STEPS + 1][FOURS]f64
		for gif, index in window.gifs {
			flashes := &gif.flashes
			aways: [FLASHES_MAX + 1]^Away
			shareds: [FLASHES_MAX]^Shared
			any := false
			for flash, which in four {
				aways[which] = GIF_away(search, gif, index, flash)
				any ||= aways[which] != nil
				if which > 0 {
					shareds[which - 1] = GIF_shared(search, gif, index, four[which - 1], flash)
				}
			}
			if !any {
				continue
			}
			search.work += flashes.stride * flashes.rows * 2
			counts: [STEPS + 1][FOURS]i32
			for row in 0 ..< flashes.rows {
				inField: [FLASHES_MAX + 1]u16
				for flash, which in four {
					if aways[which] == nil {
						continue
					}
					picture := flashes.pictures[search.seen[index][flash.at + 1]]
					y := picture.top + f32(row) * flashes.cell.y
					y -= f32(tile.y * TILE + down * FIELD_STEP)
					inField[which] = y >= 0 && y < field.y ? max(u16) : 0
				}
				for column := 0; column < flashes.columns; column += LANES {
					word := (row * flashes.stride + column) / LANES
					in4: [FLASHES_MAX + 1]u16
					all: u16
					for away, which in aways {
						if inField[which] != 0 {
							in4[which] = away.bright[word] | away.dark[word]
							all |= in4[which]
						}
					}
					if all == 0 {
						continue
					}
					same: [FLASHES_MAX]u16
					for shared, which in shareds {
						if shared != nil {
							same[which] = shared.cells[word]
						}
					}
					for ; all != 0; all &= all - 1 {
						lane := intrinsics.count_trailing_zeros(all)
						x := f32(column + int(lane)) * flashes.cell.x - f32(tile.x * TILE)
						if x < 0 || x >= field.x + (STEPS - 1) * FIELD_STEP {
							continue
						}
						code: int
						for bits, which in in4 {
							code |= int(bits >> lane & 1) << uint(which)
						}
						for bits, which in same {
							code |= int(bits >> lane & 1) << uint(4 + which)
						}
						first := x < field.x ? 0 : int((x - field.x) / FIELD_STEP) + 1
						counts[first][code] += 1
						counts[min(int(x / FIELD_STEP) + 1, STEPS)][code] -= 1
					}
				}
			}
			for &step, which in counts {
				for count, code in step {
					areas[which][code] += f64(count) * f64(flashes.cell.x * flashes.cell.y)
				}
			}
		}
		for step in 0 ..< STEPS {
			if step > 0 {
				areas[step] += areas[step - 1]
			}
			if Search_isEnough(search, areas[step]) {
				return true
			}
		}
	}
	return false
}

@(private = "file")
Search_isEnough :: proc(search: ^Search, areas: [FOURS]f64) -> bool {
	weightsOf :: proc(index: int) -> [4]int {
		number := index + 1
		return {number % 3, number / 3 % 3, number / 9 % 3, number / 27}
	}
	if !search.worthRead {
		search.worthRead = true
		for &worths, index in search.worth {
			weights := weightsOf(index)
			for &worth, code in worths {
				for flashes in 1 ..< 16 {
					if flashes &~ code != 0 || flashes & (flashes >> 1) & (code >> 4) != 0 {
						continue
					}
					sum := 0
					for weight, which in weights {
						sum += flashes >> uint(which) & 1 * weight
					}
					worth = max(worth, u8(sum))
				}
			}
		}
	}
	for worths, index in search.worth {
		weights := weightsOf(index)
		worth: f64
		for area, code in areas {
			worth += area * f64(worths[code])
		}
		if worth < AREA * f64(weights[0] + weights[1] + weights[2] + weights[3]) {
			return false
		}
	}
	return true
}
