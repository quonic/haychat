package flash

import "core:math"
import "core:math/rand"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:testing"
import "core:time"

// ── WCAG's words, slowly ─────────────────────────────────────────

// What a picture is made of: kinds of squares or bars, all of one kind alike. None is fine. What is
// in them can be: then the light of the whole square counts.
@(private = "file")
KINDS :: 8

// How bright one kind was with each picture so far.
@(private = "file")
TestKind :: struct {
	area:   f64, // in the field, in square points
	lights: [dynamic]f64, // from 0 to 1, or how red
}

// How bright a gray of this byte is, from 0 to 1.
@(private = "file")
testLight :: proc(level: u8) -> f64 {
	byte := f64(level) / 255
	return byte <= 0.04045 ? byte / 12.92 : math.pow((byte + 0.055) / 1.055, 2.4)
}

// 1 when it is that much brighter, -1 when it is darker. A change is a tenth or more, and its
// darker side is under 0.8. Of a red alone it is 20 of 320, however bright it is.
@(private = "file")
testChange :: proc(from, to: f64, red: bool) -> int {
	least, darkest := red ? 0.0625 : 0.1, red ? 1.0 : 0.8
	if abs(to - from) < least || min(from, to) >= darkest {
		return 0
	}
	return to > from ? 1 : -1
}

// One flash, from the change to the picture `begin` until the one to the picture `end`: the kinds
// that are away at one instant between them, 1 for brighter and -1 for darker than with a picture
// before that and with one after it. pairs has the last of the former and the first of the latter.
@(private = "file")
TestFlash :: struct {
	begin, end: int,
	away:       [KINDS]int,
	pairs:      [KINDS][2]int,
}

// Whether there are four flashes from the picture `oldest` to `last`: one after the other, each on
// a quarter of the field, and no change in two of them. Every way to choose them is tried.
@(private = "file")
testFour :: proc(kinds: []TestKind, red: bool, oldest, last: int) -> bool {
	flashes := make([dynamic]TestFlash, context.temp_allocator)
	first := max(oldest, 1) // the first picture is no change
	for begin in first ..< last {
		for end in begin + 1 ..= last {
			for instant in begin ..< end {
				flash := TestFlash {
					begin = begin,
					end   = end,
				}
				area: f64
				for kind, index in kinds {
					for way in ([]int{1, -1}) {
						before, after := instant - 1, instant + 1
						now := kind.lights[instant]
						for before >= begin - 1 &&
						    testChange(kind.lights[before], now, red) != way {
							before -= 1
						}
						for after <= end && testChange(now, kind.lights[after], red) != -way {
							after += 1
						}
						if before >= begin - 1 && after <= end {
							// It can be both at once. Then one of them is enough here.
							area += flash.away[index] == 0 ? kind.area : 0
							flash.away[index] = way
							flash.pairs[index] = {before, after}
						}
					}
				}
				if area < AREA {
					continue
				}
				known := false
				#reverse for other in flashes {
					if other.begin != begin || other.end != end {
						break
					}
					known ||= other == flash
				}
				if !known {
					append(&flashes, flash)
				}
			}
		}
	}
	chosen: [4]TestFlash
	return testChoose(kinds, red, flashes[:], chosen[:], 0, first, last)
}

@(private = "file")
testChoose :: proc(
	kinds: []TestKind,
	red: bool,
	flashes: []TestFlash,
	chosen: []TestFlash,
	count: int,
	first, last: int,
) -> bool {
	if count == len(chosen) {
		return testEachItsOwn(kinds, red, chosen)
	}
	for flash in flashes {
		// With more room a flash has only more pixels: nothing is left between two of them.
		if flash.begin != (count == 0 ? first : chosen[count - 1].end) ||
		   count == len(chosen) - 1 && flash.end != last {
			continue
		}
		chosen[count] = flash
		// These two at least.
		if count > 0 && !testEachItsOwn(kinds, red, chosen[count - 1:count + 1]) {
			continue
		}
		if testChoose(kinds, red, flashes, chosen, count + 1, first, last) {
			return true
		}
	}
	return false
}

// Whether each flash can have a quarter of the field when no change is used twice.
@(private = "file")
testEachItsOwn :: proc(kinds: []TestKind, red: bool, flashes: []TestFlash) -> bool {
	left: [KINDS]f64 // of each kind, for this flash
	for kind, index in kinds {
		left[index] = kind.area
	}
	for flash, number in flashes {
		// How many of the next flashes a kind connects: each begins with the change that ends the
		// one before. It does when it goes the other way and nothing came between. First the kinds
		// that no other flash wants. Then those that the next one does not need because it could
		// not use them without taking them from the one after it. Those that only the next one
		// wants are last.
		connects :: proc(
			kinds: []TestKind,
			red: bool,
			flashes: []TestFlash,
			kind: int,
		) -> (
			count: int,
		) {
			for count + 1 < len(flashes) {
				one, next := flashes[count], flashes[count + 1]
				if one.away[kind] == 0 || next.away[kind] != -one.away[kind] {
					break
				}
				for from in one.pairs[kind][1] ..= next.pairs[kind][0] {
					for to in from + 1 ..= next.pairs[kind][0] {
						lights := kinds[kind].lights
						if testChange(lights[from], lights[to], red) == one.away[kind] {
							return
						}
					}
				}
				count += 1
			}
			return
		}
		used: [KINDS]f64
		missing := f64(AREA)
		for order in ([]int{0, 2, 3, 1}) {
			for _, index in kinds {
				if flash.away[index] != 0 &&
				   connects(kinds, red, flashes[number:], index) == order {
					used[index] = min(left[index], missing)
					missing -= used[index]
				}
			}
		}
		if missing > 0 {
			return false
		}
		for kind, index in kinds {
			shared := connects(kinds, red, flashes[number:], index) > 0
			left[index] = kind.area - (shared ? used[index] : 0)
		}
	}
	return true
}

// Whatever flashes more than three times in a second by these words is stopped, however the sender
// spreads it over the picture and over time. HAYCHAT_FLASH_RUNS=20000 with -o:speed tries more.
@(test)
testFlashesAreWCAGs :: proc(t: ^testing.T) {
	runs := 60
	if text := os.get_env("HAYCHAT_FLASH_RUNS", context.temp_allocator); text != "" {
		runs = strconv.parse_int(text) or_else runs
	}
	stopped, flashed := 0, 0
	for run in 0 ..< runs {
		plan := testPlan()
		stops, flashes := testRun(plan)
		stopped += int(stops)
		flashed += int(flashes)
		testing.expectf(t, stops || !flashes, "%d: four flashes in a second play: %v", run, plan)
		free_all(context.temp_allocator)
	}
	testing.expectf(
		t,
		flashed > runs / 8 && stopped < runs,
		"%d of %d flash, %d stopped",
		flashed,
		runs,
		stopped,
	)
}

// How a picture changes.
@(private = "file")
TestPlan :: struct {
	size:    [2]int, // of the picture, in pixels
	pixel:   f32, // how large one is, in points
	top:     f32, // where the picture is in the window
	// The field that is looked at: where it begins in the picture, in points. All squares outside
	// of it are of one kind.
	field:   [2]f32,
	outside: int,
	red:     bool, // from black to red
	square:  [2]int, // of one square or bar
	stripes: bool, // in a regular order
	kinds:   int,
	shares:  [KINDS]int, // how many squares of each kind there are for one another
	fill:    [KINDS]TestFill,
	delay:   [2]int, // ms, at least and at most
	// With each picture: of dots, how many of four pixels are bright, and of others the gray.
	levels:  [48][KINDS]u8,
}

// What is in the squares of a kind.
@(private = "file")
TestFill :: enum u8 {
	Plain,
	Dots, // of one pixel each, at other places in each picture
	Small, // squares that are just not fine, and every other one stays dark
}

@(private = "file")
testPlan :: proc() -> (plan: TestPlan) {
	KindSet :: bit_set[0 ..< KINDS;u8]
	plan.pixel = rand.choice([]f32{1, 1.5, 2})
	plan.size = {int(341 / plan.pixel), int(256 / plan.pixel)}
	if rand.int_max(3) == 0 {
		larger := [2]f32{460, 320}
		plan.size = {int(larger.x / plan.pixel), int(larger.y / plan.pixel)}
		plan.field = (larger - FIELD) * {rand.float32(), rand.float32()}
	}
	plan.top = f32(int(rand.float32() * 160)) / 4 - 20
	plan.red = rand.int_max(4) == 0
	least := int(math.ceil(FINE / plan.pixel))
	side := rand.choice([]int{least, least + 1, least * 2, least * 5, least * 12})
	plan.square = {side, side}
	if rand.int_max(2) == 0 {
		plan.square[rand.int_max(2)] = max(plan.size.x, plan.size.y)
	}
	plan.stripes = rand.int_max(2) == 0
	plan.kinds = 1 + rand.int_max(KINDS)
	for index in 0 ..< plan.kinds {
		plan.shares[index] = 1 + rand.int_max(3) / 2
	}
	plan.outside = rand.int_max(plan.kinds)
	plan.delay = rand.choice([][2]int{{34, 34}, {40, 40}, {50, 50}, {34, 90}, {60, 120}, {85, 85}})

	// Which of them are bright with each picture.
	all: KindSet
	for index in 0 ..< plan.kinds {
		all += {index}
	}
	bright: [len(plan.levels)]KindSet
	switch rand.int_max(3) {
	case 0:
		// Whichever change, now and then.
		often := 0.05 + rand.float32() * 0.4
		for picture in 1 ..< len(bright) {
			bright[picture] = bright[picture - 1]
			for index in 0 ..< plan.kinds {
				if rand.float32() < often {
					bright[picture] ~= {index}
				}
			}
		}
	case 1:
		// Each kind has its own beat, as when several groups flash in turn.
		groups := 1 + rand.int_max(4)
		hold := 1 + rand.int_max(5)
		for index in 0 ..< plan.kinds {
			begin := index % groups * hold + rand.int_max(3)
			stays := max(hold + rand.int_max(3) - 1, 1)
			every := max(groups * hold, stays + 1)
			dark := rand.int_max(4) == 0
			for picture in 0 ..< len(bright) {
				at := (picture + every * 9 - begin) % every
				if (at < stays) != dark {
					bright[picture] += {index}
				}
			}
		}
	case 2:
		// A few pictures over and over, with one more change at the beginning for some.
		every := 2 + rand.int_max(8)
		pattern: [10]KindSet
		for &one in pattern[:every] {
			one = transmute(KindSet)(u8(rand.uint32())) & all
		}
		ahead := transmute(KindSet)(u8(rand.uint32() & rand.uint32())) & all
		bright[0] = all & ~pattern[1] & ahead
		for picture in 1 ..< len(bright) {
			bright[picture] = pattern[picture % every]
		}
	}

	// How bright and how dark they are. Some are in between for a picture. And some go only a
	// little at first, or come back a little soon after, so that they seem to change at other
	// times.
	Levels :: [3]u8
	grays := []Levels {
		{0, 188, 255},
		{0, 60, 90},
		{90, 110, 128},
		{192, 208, 224},
		{64, 128, 192},
	}
	dotted := []Levels{{0, 2, 4}, {1, 2, 3}, {0, 1, 2}, {2, 3, 4}, {0, 4, 4}}
	same, sameDots := rand.choice(grays), rand.choice(dotted)
	mixed := rand.int_max(3) == 0
	filled := side >= least * 5 ? rand.int_max(4) : 0
	between := rand.int_max(3) == 0 ? rand.float32() * 0.3 : 0
	inSteps := rand.int_max(2) == 0
	for index in 0 ..< plan.kinds {
		switch filled {
		case 1:
			plan.fill[index] = .Dots
		case 2:
			plan.fill[index] = rand.choice_enum(TestFill)
		case 3:
			plan.fill[index] = index % 2 == 0 ? .Dots : .Small
		}
		dots := plan.fill[index] == .Dots
		levels := dots ? sameDots : same
		if mixed {
			levels = rand.choice(dots ? dotted : grays)
		}
		for &pictures, picture in plan.levels {
			level := int(index in bright[picture]) * 2
			pictures[index] = levels[rand.float32() < between ? 1 : level]
		}
		if !inSteps {
			continue
		}
		// So many pictures before a change it begins, and so many after one it is still all of it.
		ahead, whole := rand.int_max(6), rand.choice([]int{1, 1, 2, 3, 50})
		since := 50
		for &pictures, picture in plan.levels {
			is := index in bright[picture]
			since = picture > 0 && is != (index in bright[picture - 1]) ? 0 : since + 1
			back := since >= whole
			for later in bright[picture:min(picture + ahead + 1, len(bright))] {
				back ||= (index in later) != is
			}
			if back {
				pictures[index] = dots ? 1 + u8(is) * 2 : testNearly(levels[int(is) * 2], is)
			}
		}
	}
	return
}

// The gray that is just a tenth darker than this one, or brighter.
@(private = "file")
testNearly :: proc(level: u8, darker: bool) -> u8 {
	other := level
	for other != (darker ? 0 : 255) && abs(testLight(other) - testLight(level)) < 0.1 {
		other = darker ? other - 1 : other + 1
	}
	return other
}

// Shows it. flashes says that by WCAG's words there were four flashes within a second, before or
// when it was stopped.
@(private = "file")
testRun :: proc(plan: TestPlan) -> (stops, flashes: bool) {
	plan := plan
	width, height := plan.size.x, plan.size.y
	drawn := [2]f32{f32(width), f32(height)} * plan.pixel
	order := make([dynamic]int, context.temp_allocator)
	for share, index in plan.shares[:plan.kinds] {
		for _ in 0 ..< share {
			append(&order, index)
		}
	}
	columns := (width + plan.square.x - 1) / plan.square.x
	rows := (height + plan.square.y - 1) / plan.square.y
	small := int(math.ceil(FINE / plan.pixel))
	squares := make([]int, columns * rows, context.temp_allocator)
	// In pixels, those that are all in it.
	field := [2][2]int {
		{int(math.ceil(plan.field.x / plan.pixel)), int((plan.field.x + FIELD.x) / plan.pixel)},
		{int(math.ceil(plan.field.y / plan.pixel)), int((plan.field.y + FIELD.y) / plan.pixel)},
	}
	for &square, index in squares {
		at := [2]int{index % columns, index / columns}
		square = plan.stripes ? order[(at.x + at.y) % len(order)] : rand.choice(order[:])
		for size, axis in plan.square {
			if (at[axis] + 1) * size <= field[axis][0] || at[axis] * size >= field[axis][1] {
				square = plan.outside
			}
		}
	}
	kinds: [KINDS]TestKind
	kindOf := make([]int, width * height, context.temp_allocator)
	for &kind, index in kindOf {
		at := [2]int{index % width, index / width}
		square := at / plan.square
		kind = squares[square.y * columns + square.x]
		counts := true
		for size, axis in plan.square {
			// What is cut off at the end of the picture may be fine. And the mean of dots is that
			// of the whole square only where there are such dots all around.
			cut := (square[axis] + 1) * size > plan.size[axis] && size < plan.size[axis]
			inSquare := at[axis] % size
			edge := inSquare == 0 || inSquare == size - 1 || at[axis] == plan.size[axis] - 1
			counts &&= !cut && !(plan.fill[kind] == .Dots && edge)
			counts &&= plan.fill[kind] != .Small || size >= plan.size[axis] || size % small == 0
			counts &&= at[axis] >= field[axis][0] && at[axis] < field[axis][1]
		}
		if plan.fill[kind] == .Small {
			counts &&= (at.x / small + at.y / small) % 2 == 0
		}
		if counts {
			kinds[kind].area += f64(plan.pixel * plan.pixel)
		}
	}
	for &kind in kinds {
		kind.lights = make([dynamic]f64, context.temp_allocator)
	}
	// However few kinds of cells it tells apart.
	bounds := FAR
	bounds.kinds = rand.choice([]int{1, 4, BOUNDS.kinds})
	window := Window {
		without = OTHERS,
		bounds  = bounds,
	}
	defer Window_destroy(&window)
	pixels := make([][4]u8, width * height, context.temp_allocator)
	times := make([dynamic]int, context.temp_allocator)
	start := time.tick_now()
	now := 0
	for levels, picture in plan.levels {
		append(&times, now)
		for &kind, index in kinds[:plan.kinds] {
			light := testLight(levels[index])
			if plan.fill[index] == .Dots {
				light = f64(levels[index]) / 4
			}
			append(&kind.lights, light)
		}
		shift := rand.int_max(4)
		for &pixel, index in pixels {
			kind := kindOf[index]
			level := levels[kind]
			x, y := index % width, index / width
			switch plan.fill[kind] {
			case .Plain:
			case .Dots:
				level = (x % 2 + y % 2 * 2 + shift) % 4 < int(level) ? 255 : 0
			case .Small:
				level = (x / small + y / small) % 2 == 0 ? level : 0
			}
			pixel = plan.red ? {level, 0, 0, 255} : gray(level)
		}
		first := 0
		for now - times[first] >= 1000 {
			first += 1
		}
		flashes = testFour(kinds[:plan.kinds], plan.red, first, picture)
		Window_nextFrame(&window, time.tick_add(start, time.Duration(now) * time.Millisecond))
		stops = Window_show(&window, 1, slice.to_bytes(pixels), width, height, drawn, plan.top)
		if stops || flashes {
			return
		}
		now += plan.delay[0] + rand.int_max(plan.delay[1] - plan.delay[0] + 1)
	}
	return
}

// ── One pattern after another ────────────────────────────────────

@(private = "file")
BLACK :: [4]u8{0, 0, 0, 255}
@(private = "file")
WHITE :: [4]u8{255, 255, 255, 255}

@(private = "file")
gray :: proc(level: u8) -> [4]u8 {
	return {level, level, level, 255}
}

// The gray that is so bright, from 0 to 1.
@(private = "file")
lit :: proc(light: f32) -> [4]u8 {
	return gray(u8(math.pow(clamp(light, 0, 1), 1 / 2.2) * 255 + 0.5))
}

@(private = "file")
TestPaint :: #type proc(step, x, y: int) -> [4]u8

// Shows a GIF until it is stopped, and returns with which picture that was, or -1. drawn is in
// points; the pictures are shown for these times in turn.
@(private = "file")
testStopsAt :: proc(
	paint: TestPaint,
	delay: [2]int, // ms
	size := FIELD_SIZE,
	drawn := [2]f32{},
	pictures := 40,
	without := bit_set[Count]{},
) -> int {
	gif := TestGIF {
		paint = paint,
		size  = size,
		drawn = drawn,
	}
	return testWindowStopsAt({gif}, delay, pictures, without)
}

// The exact count has to find by itself whatever flashes. The others may be faster.
@(private = "file")
OTHERS :: bit_set[Count]{.Often, .AtOnce}

// So far away that no GIF stops because of them, which would hide what the search does not find.
@(private = "file")
FAR :: Bounds {
	kinds       = BOUNDS.kinds,
	partBytes   = 1 << 30,
	searchBytes = 1 << 30,
	work        = 1 << 34,
}

@(private = "file")
FIELD_SIZE :: [2]int{341, 256}

@(private = "file")
TestGIF :: struct {
	paint:       TestPaint,
	size:        [2]int,
	drawn:       [2]f32, // none: size
	top:         f32,
	first, last: int, // It is shown with these pictures; no last: up to the end.
}

// The same for several GIFs, until one of them is.
@(private = "file")
testWindowStopsAt :: proc(
	gifs: []TestGIF,
	delay: [2]int,
	pictures := 40,
	without := bit_set[Count]{},
) -> int {
	window := Window {
		without = without,
		bounds  = FAR,
	}
	defer Window_destroy(&window)
	now := time.tick_now()
	for step in 0 ..< pictures {
		Window_nextFrame(&window, now)
		for gif, index in gifs {
			if step < gif.first || gif.last > 0 && step > gif.last {
				continue
			}
			size := gif.size
			drawn := gif.drawn == {} ? [2]f32{f32(size.x), f32(size.y)} : gif.drawn
			pixels := make([][4]u8, size.x * size.y, context.temp_allocator)
			for &pixel, at in pixels {
				pixel = gif.paint(step, at % size.x, at / size.x)
			}
			bytes := slice.to_bytes(pixels)
			tooMuch := Window_show(&window, u64(index), bytes, size.x, size.y, drawn, gif.top)
			free_all(context.temp_allocator)
			if tooMuch {
				return step
			}
		}
		now = time.tick_add(now, time.Duration(delay[step % 2]) * time.Millisecond)
	}
	return -1
}

@(private = "file")
RED :: [4]u8{255, 0, 0, 255}
// Beside black this is much of a change in red, and too little in brightness.
@(private = "file")
DARK_RED :: [4]u8{170, 0, 0, 255}

// The picture is as large as a field.
@(test)
testPatternsThatFlash :: proc(t: ^testing.T) {
	Case :: struct {
		name:    string,
		delay:   [2]int,
		paint:   TestPaint,
		stopsAt: int,
	}
	for item in ([]Case {
			{
				"all of it, 15 a second",
				{33, 33},
				proc(step, x, y: int) -> [4]u8 {return step % 2 == 0 ? BLACK : WHITE},
				5,
			},
			{
				// A part of it can stand for the bright flashes and the rest for the dark ones
				// between them: stricter than WCAG.
				"all of it, 2.5 a second",
				{199, 199},
				proc(step, x, y: int) -> [4]u8 {return step % 2 == 0 ? BLACK : WHITE},
				5,
			},
			{
				"all of it, 2 a second",
				{250, 250},
				proc(step, x, y: int) -> [4]u8 {return step % 2 == 0 ? BLACK : WHITE},
				-1,
			},
			{
				"a lightning now and then",
				{50, 50},
				proc(step, x, y: int) -> [4]u8 {
					return step % 20 == 1 || step % 20 == 3 ? WHITE : BLACK
				},
				-1,
			},
			{
				"in steps",
				{40, 40},
				proc(step, x, y: int) -> [4]u8 {
					levels := [?]u8{0, 90, 160, 255, 160, 90}
					return gray(levels[step % 6])
				},
				13,
			},
			{
				"three groups of two kinds, one of them later",
				{40, 40},
				// Every other kind is bright at first. One goes bright, the other dark a picture
				// later, and both go back at once.
				proc(step, x, y: int) -> [4]u8 {
					kind := x / 20 % 6
					at := (step + 11 - kind / 2 * 4) % 12
					return kind % 2 == 0 ? at < 4 ? WHITE : BLACK : at > 0 && at < 4 ? BLACK : WHITE
				},
				17,
			},
			{
				"two groups of three kinds, one after the other",
				{40, 40},
				proc(step, x, y: int) -> [4]u8 {
					kind := x / 20 % 6
					at := (step + 11 - kind / 2 * 6 - kind % 3) % 12
					return at < 3 ? WHITE : BLACK
				},
				24,
			},
			{
				// A white curtain that opens and closes in five pictures.
				"a curtain",
				{34, 34},
				proc(step, x, y: int) -> [4]u8 {
					at := (step + 9 - x * 4 / 341) % 9
					return at < 4 ? WHITE : BLACK
				},
				22,
			},
			{
				// Two groups of three kinds, each kind a little later than the one before, and all
				// of a group back at once. By the first tenth of each change no two of them would
				// ever be away together.
				"bars that are brightest for a picture only",
				{34, 34},
				proc(step, x, y: int) -> [4]u8 {
					kind := x / 14 % 6
					at := (step + 12 - kind / 3 * 6) % 12 - kind % 3 * 2
					return at == 0 ? lit(0.75) : at > 0 && at < 6 - kind % 3 * 2 ? lit(0.6) : BLACK
				},
				24,
			},
			{
				// Each begins a little when the one before does.
				"three groups that begin a tenth ahead",
				{40, 40},
				proc(step, x, y: int) -> [4]u8 {
					at := (step + 11 - x / 20 % 3 * 4) % 12
					return at < 4 ? lit(0.75) : at >= 7 ? lit(0.12) : BLACK
				},
				16,
			},
			{
				"two halves in turn",
				{80, 80},
				proc(step, x, y: int) -> [4]u8 {
					return (step + (x < 170 ? 1 : 0)) / 2 % 2 == 1 ? WHITE : BLACK
				},
				8,
			},
			{
				// The mean of the picture stays the same.
				"two halves that change places",
				{100, 100},
				proc(step, x, y: int) -> [4]u8 {
					return (x < 170) == (step % 2 == 0) ? WHITE : BLACK
				},
				5,
			},
			{
				// Every other column has changed once more before.
				"three groups with another change ahead",
				{40, 40},
				proc(step, x, y: int) -> [4]u8 {
					if step == 0 {
						return x / 8 % 2 == 0 ? WHITE : BLACK
					}
					at := (step + 5 - x / 16 % 3 * 2) % 6
					return at < 2 ? WHITE : BLACK
				},
				9,
			},
			{
				"five groups, each less than a quarter",
				{60, 60},
				proc(step, x, y: int) -> [4]u8 {
					return (step + 4 - x / 7 % 5) / 5 % 2 == 1 ? WHITE : BLACK
				},
				-1,
			},
			{
				// Its pixels have 3.7 flashes a second, one group after the other, so that never
				// four of the whole of it follow each other in a second.
				"a quarter in four groups",
				{34, 34},
				proc(step, x, y: int) -> [4]u8 {
					return x < 88 && (step + 3 - x / 22) / 4 % 2 == 1 ? WHITE : BLACK
				},
				28,
			},
			{
				// The same for the mean of dots.
				"a quarter in four groups of dots",
				{34, 34},
				proc(step, x, y: int) -> [4]u8 {
					bright := x < 96 && (step + 3 - x / 24) / 4 % 2 == 1
					return bright && (x % 2 + y % 2 * 2 + step) % 4 == 0 ? WHITE : BLACK
				},
				28,
			},
			{
				// The first two flashes have changes of their own, and so do the last two. But the
				// second and the third share one.
				"three flashes and a half",
				{100, 100},
				proc(step, x, y: int) -> [4]u8 {
					bright := x / 20 % 3 == 0 ? step == 1 || step == 4 : step == 2 || step > 3
					return x / 20 % 3 < 2 && bright ? WHITE : BLACK
				},
				-1,
			},
			{
				// Four flashes need more than a second, and three begin and end in one: the simpler
				// count stops it.
				"three groups at 3.1 a second",
				{80, 80},
				proc(step, x, y: int) -> [4]u8 {
					at := (step + 11 - x / 16 % 3 * 4) % 12
					return at < 4 ? WHITE : BLACK
				},
				29,
			},
			{
				// Three quarters of the field, and half of each group begins later.
				"three groups at 3.1 a second that end at once",
				{80, 80},
				proc(step, x, y: int) -> [4]u8 {
					group := x / 43 % 4
					at := (step + 11 - group * 4) % 12
					return group < 3 && at < 4 && at >= y / 8 % 2 ? WHITE : BLACK
				},
				17,
			},
			{
				"red and black",
				{50, 50},
				proc(step, x, y: int) -> [4]u8 {return step % 2 == 0 ? RED : BLACK},
				5,
			},
			{
				// 0.07 of the brightest red, and much less in brightness.
				"red and a darker red",
				{50, 50},
				proc(step, x, y: int) -> [4]u8 {
					return step % 2 == 0 ? RED : {247, 0, 0, 255}
				},
				5,
			},
			{
				"red squares and darker ones",
				{50, 50},
				proc(step, x, y: int) -> [4]u8 {
					return (x / 4 + y / 4 + step) % 2 == 0 ? RED : {247, 0, 0, 255}
				},
				5,
			},
			{
				// About as bright as each other.
				"red and green",
				{50, 50},
				proc(step, x, y: int) -> [4]u8 {return step % 2 == 0 ? RED : {0, 148, 0, 255}},
				5,
			},
			{
				"red later",
				{50, 50},
				proc(step, x, y: int) -> [4]u8 {
					return step > 9 && step % 2 == 0 ? RED : {0, 148, 0, 255}
				},
				14,
			},
			{
				"blue and green of the same brightness",
				{50, 50},
				proc(step, x, y: int) -> [4]u8 {
					return step % 2 == 0 ? {0, 0, 255, 255} : {0, 78, 0, 255}
				},
				-1,
			},
			{
				// Red is 77 % of the first and 81 % of the second. Each beside a green as bright.
				"a red that is not strong",
				{50, 50},
				proc(step, x, y: int) -> [4]u8 {
					return step % 2 == 0 ? {255, 0, 149, 255} : {0, 155, 0, 255}
				},
				-1,
			},
			{
				"a red that is just strong enough",
				{50, 50},
				proc(step, x, y: int) -> [4]u8 {
					return step % 2 == 0 ? {255, 0, 134, 255} : {0, 153, 0, 255}
				},
				5,
			},
			{
				"nothing and the gray behind it",
				{50, 50},
				proc(step, x, y: int) -> [4]u8 {
					return step % 2 == 0 ? {255, 0, 0, 0} : {0x75, 0x75, 0x75, 255}
				},
				-1,
			},
			{
				"nothing and white",
				{50, 50},
				proc(step, x, y: int) -> [4]u8 {return step % 2 == 0 ? {} : WHITE},
				5,
			},
			{
				"a little darker",
				{50, 50},
				proc(step, x, y: int) -> [4]u8 {return gray(step % 2 == 0 ? 120 : 140)},
				-1,
			},
			{
				"just much darker",
				{50, 50},
				proc(step, x, y: int) -> [4]u8 {return gray(step % 2 == 0 ? 0 : 0x5a)},
				5,
			},
			{
				"both bright",
				{50, 50},
				proc(step, x, y: int) -> [4]u8 {return gray(step % 2 == 0 ? 232 : 255)},
				-1,
			},
			{
				"one of them just not bright",
				{50, 50},
				proc(step, x, y: int) -> [4]u8 {return gray(step % 2 == 0 ? 231 : 255)},
				5,
			},
			{
				// Something that moves across, as in most GIFs.
				"a white ball on black",
				{50, 50},
				proc(step, x, y: int) -> [4]u8 {
					off := [2]int{x - step * 8 % 341, y - 128}
					return off.x * off.x + off.y * off.y < 1600 ? WHITE : BLACK
				},
				-1,
			},
			{
				// A line of text with the next one below it, as fast as somebody can read it.
				"lines that scroll by a pixel",
				{50, 50},
				proc(step, x, y: int) -> [4]u8 {
					return (y + step) % 19 < 13 && x / 3 % 4 == 0 ? BLACK : WHITE
				},
				-1,
			},
			{
				// Every pixel changes by an eighth of the brightest, but always the same way.
				"from black to white in eight pictures",
				{50, 50},
				proc(step, x, y: int) -> [4]u8 {return lit(f32(min(step, 8)) / 8)},
				-1,
			},
			{
				// Down by an eighth, up by half of that, and so on: only the way down counts.
				"a fade to black that shivers",
				{50, 50},
				proc(step, x, y: int) -> [4]u8 {
					last := min(step, 20)
					return step == 0 ? BLACK : lit(0.9 - 0.03 * f32(last + last % 2 * 3))
				},
				-1,
			},
			{
				"a fade to white that shivers",
				{50, 50},
				proc(step, x, y: int) -> [4]u8 {
					last := min(step, 20)
					return step == 0 ? WHITE : lit(0.1 + 0.03 * f32(last + last % 2 * 3))
				},
				-1,
			},
			{
				// Fine and balanced: WCAG leaves it out.
				"a checkerboard of pixels",
				{50, 50},
				proc(step, x, y: int) -> [4]u8 {return (x + y + step) % 2 == 0 ? WHITE : BLACK},
				-1,
			},
			{
				// A quarter of the pixels, and then three quarters.
				"dots that become more and fewer",
				{50, 50},
				proc(step, x, y: int) -> [4]u8 {
					dot := (x % 2 + y % 2 * 2 + step / 2) % 4
					return dot < (step % 2 == 0 ? 1 : 3) ? WHITE : BLACK
				},
				5,
			},
			{
				// By a tenth, a quarter of the pixels by four tenths.
				"weak dots",
				{50, 50},
				proc(step, x, y: int) -> [4]u8 {
					return x % 2 + y % 2 == 0 && step % 2 == 0 ? gray(170) : BLACK
				},
				5,
			},
			{
				"red dots",
				{50, 50},
				proc(step, x, y: int) -> [4]u8 {
					dot := (x % 2 + y % 2 * 2 + step / 2) % 4
					return dot < (step % 2 == 0 ? 1 : 3) ? DARK_RED : BLACK
				},
				5,
			},
			{
				// Two more columns of each bar follow a picture later, and only with them is it a
				// quarter. The mean changes too little at the edges.
				"weak bars that grow",
				{50, 50},
				proc(step, x, y: int) -> [4]u8 {
					at := x % 22
					return at < 4 && step % 3 > 0 || at < 6 && step % 3 == 2 ? lit(0.32) : lit(0.2)
				},
				11,
			},
			{
				// Weak squares that are just not fine flash together with an area of dots, each on
				// less than a quarter.
				"small squares and dots",
				{50, 50},
				proc(step, x, y: int) -> [4]u8 {
					switch {
					case x < 65:
						dot := (x % 2 + y % 2 * 2 + step / 2) % 4
						return dot < (step % 2 == 0 ? 1 : 3) ? WHITE : BLACK
					case x >= 72 && x < 200 && (x / 4 + y / 4) % 2 == 0:
						return lit(step % 2 == 0 ? 0.2 : 0.33)
					}
					return lit(0.2)
				},
				7,
			},
			{
				// Fine bars, and the ones between them become bright two pictures later. By the
				// means the edges of these would change with the others, too early for the flash
				// that they make.
				"bars that follow the ones beside them",
				{99, 99},
				proc(step, x, y: int) -> [4]u8 {
					at := step % 5
					return at == 4 || at >= 2 && x / 4 % 2 == 0 ? WHITE : BLACK
				},
				12,
			},
			{
				"red bars that follow the ones beside them",
				{99, 99},
				proc(step, x, y: int) -> [4]u8 {
					at := step % 5
					return at == 4 || at >= 2 && x / 4 % 2 == 0 ? DARK_RED : BLACK
				},
				12,
			},
		}) {
		stopsAt := testStopsAt(item.paint, item.delay)
		testing.expectf(t, stopsAt == item.stopsAt, "%s: stops at %d", item.name, stopsAt)
		stopsAt = testStopsAt(item.paint, item.delay, without = OTHERS)
		alone := item.stopsAt
		switch item.name {
		case "two halves in turn", "weak bars that grow", "small squares and dots":
			alone += 1
		case "a quarter in four groups",
		     "a quarter in four groups of dots",
		     "three groups at 3.1 a second",
		     "three groups at 3.1 a second that end at once":
			// Four of these flashes take slightly longer than a second.
			alone = -1
		}
		testing.expectf(t, stopsAt == alone, "%s: stops alone at %d", item.name, stopsAt)
	}
}

// ── Where, when and how large ────────────────────────────────────

// A picture of one gray, in which these rectangles (left, top, right, bottom) become brighter and
// darker again all the time. A field is 341 x 256 points, and a quarter of it 21824 square points.
@(test)
testFlashesInOneField :: proc(t: ^testing.T) {
	Rectangle :: [4]int
	for item in ([]struct {
			at:    [2]Rectangle,
			top:   f32,
			stops: bool,
		} {
			// Exactly a quarter, wherever the tiles lie, and less than that with a point more on
			// each side, where the means change with it.
			{{{100, 100, 276, 224}, {}}, 0, true},
			{{{103, 101, 279, 225}, {}}, -3, true},
			{{{284, 196, 460, 320}, {}}, 5, true},
			{{{100, 100, 274, 221}, {}}, 0, false},
			{{{99, 97, 273, 218}, {}}, 5, false},
			// Two parts of it that lie within one field, and two tiles farther apart.
			{{{0, 0, 88, 124}, {253, 132, 341, 256}}, 0, true},
			{{{7, 5, 95, 129}, {260, 137, 348, 261}}, 2, true},
			{{{6, 5, 94, 129}, {259, 137, 347, 261}}, -1, true},
			{{{119, 64, 207, 188}, {372, 196, 460, 320}}, -3, true},
			{{{0, 0, 88, 124}, {269, 132, 357, 256}}, 0, false},
			{{{0, 0, 88, 124}, {253, 148, 341, 272}}, 0, false},
		}) {
		W :: 460
		H :: 320
		// All at once, and one after the other: by both counts of the window, and by each pixel's
		// own changes. Of the weak ones the means beside them do not change.
		for delay in ([]int{34, 100}) {
			for grays, index in ([][2]u8{{0, 255}, {124, 170}, {0, 255}, {124, 170}}) {
				window := Window {
					without = index < 2 ? {} : OTHERS,
					bounds  = FAR,
				}
				defer Window_destroy(&window)
				pixels := make([][4]u8, W * H, context.temp_allocator)
				start := time.tick_now()
				stops := false
				for step in 0 ..< 12 {
					slice.fill(pixels, gray(grays[0]))
					for part in item.at {
						for y in part[1] ..< part[3] {
							row := pixels[y * W:][part[0]:part[2]]
							slice.fill(row, gray(grays[step % 2]))
						}
					}
					Window_nextFrame(
						&window,
						time.tick_add(start, time.Duration(step * delay) * time.Millisecond),
					)
					bytes := slice.to_bytes(pixels)
					stops ||= Window_show(&window, 1, bytes, W, H, {W, H}, item.top)
				}
				good := stops == item.stops
				without := window.without
				testing.expectf(t, good, "%v, %d ms, %v: %v", item, delay, grays, stops, without)
			}
		}
	}
}

// Two groups of bars flash in turn, just large enough, and all of them are in one field only. Four
// of these flashes just fit into a second. In the picture there is also something that changes
// whenever they do. It is outside of that field, and that no flash can use its changes twice must
// not matter.
@(test)
testFlashesBesideAField :: proc(t: ^testing.T) {
	// Where the four bars of each group begin and end along the field.
	COLUMNS :: [8][2]int {
		{0, 21}, {21, 42}, {253, 275}, {275, 297},
		{42, 63}, {63, 84}, {297, 319}, {319, 341},
	}
	ROWS :: [8][2]int {
		{0, 16}, {16, 32}, {192, 208}, {208, 224},
		{32, 48}, {48, 64}, {224, 240}, {240, 256},
	}
	for item in ([]struct {
			size:   [2]int,
			axis:   int,
			bars:   [8][2]int,
			begins: int, // the field
			beside: [2]int,
			across: int, // how large that is the other way
		} {
			{{460, 256}, 0, COLUMNS, 0, {400, 431}, 256},
			{{480, 256}, 0, COLUMNS, 127, {112, 120}, 64},
			{{341, 460}, 1, ROWS, 0, {300, 330}, 341},
			{{341, 400}, 1, ROWS, 127, {112, 120}, 64},
		}) {
		window := Window {
			bounds = FAR,
		}
		defer Window_destroy(&window)
		size := item.size
		pixels := make([][4]u8, size.x * size.y, context.temp_allocator)
		stopsAt := -1
		start := time.tick_now()
		for step in 0 ..< 40 {
			for &pixel, index in pixels {
				at, across := index % size.x, index / size.x
				if item.axis == 1 {
					at, across = across, at
				}
				beside := at >= item.beside[0] && at < item.beside[1] && across < item.across
				bright := beside && (step + 5) / 6 % 2 == 1
				for bar, kind in item.bars {
					if at - item.begins >= bar[0] && at - item.begins < bar[1] {
						// Half of each group becomes bright and the other half dark, half of each
						// a picture later, and all of them go back at once.
						since := (step + 11 - kind / 4 * 6) % 12
						bright = (since < 6 && since >= kind / 2 % 2) != (kind % 2 == 1)
					}
				}
				pixel = gray(bright ? 170 : 124)
			}
			now := time.tick_add(start, time.Duration(step) * 40 * time.Millisecond)
			Window_nextFrame(&window, now)
			drawn := [2]f32{f32(size.x), f32(size.y)}
			if Window_show(&window, 1, slice.to_bytes(pixels), size.x, size.y, drawn, 0) {
				stopsAt = step
				break
			}
		}
		testing.expectf(t, stopsAt == 25, "%v: stops at %d", item, stopsAt)
		free_all(context.temp_allocator)
	}
}

// What several GIFs show at the same time is added up, by each of the counts.
@(test)
testSeveralGIFs :: proc(t: ^testing.T) {
	blinks :: proc(step, x, y: int) -> [4]u8 {return step % 2 == 0 ? BLACK : WHITE}
	// Each is an eighth of a field, in four groups with 3.7 flashes a second. When one of them
	// ended more than a second before, the other one may go on.
	often :: proc(step, x, y: int) -> [4]u8 {
		return (step + 3 - x / 11 % 4) / 4 % 2 == 1 ? WHITE : BLACK
	}
	EIGHTH :: [2]int{341, 32}
	both := []TestGIF{{paint = often, size = EIGHTH}, {paint = often, size = EIGHTH, top = 100}}
	testing.expect_value(t, testWindowStopsAt(both, {34, 34}, 60), 28)
	both[0].last, both[1].first = 40, 71
	testing.expect_value(t, testWindowStopsAt(both, {34, 34}, 120), -1)

	// Three groups in turn, a part of each in each GIF.
	groups :: proc(step, x, y: int) -> [4]u8 {
		at := (step + 11 - x / 16 % 3 * 4) % 12
		return at < 4 ? WHITE : BLACK
	}
	halves := []TestGIF {
		{paint = groups, size = {341, 128}},
		{paint = groups, size = {341, 128}, top = 128},
	}
	testing.expect_value(t, testWindowStopsAt(halves, {80, 80}), 29)

	// They blink twice a second. Each flash is large enough, but not without the changes of the
	// one before.
	THREE_EIGHTHS :: [2]int{341, 48}
	slow := []TestGIF {
		{paint = blinks, size = THREE_EIGHTHS},
		{paint = blinks, size = THREE_EIGHTHS, top = 100},
	}
	testing.expect_value(t, testWindowStopsAt(slow, {240, 240}), -1)

	// Two groups in turn. The upper GIF has the second one and the first lines of the first one,
	// whose last lines are in the lower GIF. They are just in one field, that begins in the middle
	// of a tile.
	upper :: proc(step, x, y: int) -> [4]u8 {
		return gray(y >= 7 && (step + (y < 41 ? 1 : 0)) / 2 % 2 == 1 ? 170 : 124)
	}
	lower :: proc(step, x, y: int) -> [4]u8 {
		return gray(y < 30 && (step + 1) / 2 % 2 == 1 ? 170 : 124)
	}
	field := []TestGIF {
		{paint = upper, size = {341, 105}, top = 7},
		{paint = lower, size = {341, 60}, top = 240},
	}
	testing.expect_value(t, testWindowStopsAt(field, {80, 80}), 8)
	field[1].top += 16
	testing.expect_value(t, testWindowStopsAt(field, {80, 80}), 13)
}

// How the exact count shares out the changes of the pixels, each pattern in rows of an eighth of a
// field.
@(test)
testChangesAreSharedOut :: proc(t: ^testing.T) {
	Case :: struct {
		name:    string,
		delay:   [2]int,
		// b for bright and m for half as bright, picture by picture, and the last one goes on.
		rows:    [8]string,
		stopsAt: int,
	}
	for item in ([]Case {
			{
				// The first flash is all that ends with the third picture and the second one all
				// that ends with the fourth. The first rows are in both, with the same change, and
				// the next ones in the second and the third. So those three have two between them.
				"four flashes with too few changes for three of them",
				{100, 100},
				{"-b-b", "-b-b", "--b-b", "--b-b", "-----b-", "-----b-", "", ""},
				-1,
			},
			{
				// With as much more there is enough for each.
				"four flashes with just enough changes",
				{100, 100},
				{"-b-b", "-b-b", "--b-b", "--b-b", "-----b-", "-----b-", "--b-", "--b-"},
				6,
			},
			{
				// The first row blinks all the time. The others are bright together with it, or
				// when it is dark. So it is in each flash, and has a change of its own for each,
				// because it has gone back and forth again since.
				"a part that has changed again before the next flash",
				{95, 95},
				{"-b-b-b-b-b-b", "-b-----b----", "----b-----b-", "", "", "", "", ""},
				11,
			},
			{
				// The same, but without that.
				"a part that has not changed again",
				{95, 95},
				{"-b----b-----b", "-b-----b----", "----b-----b-", "", "", "", "", ""},
				-1,
			},
			{
				// The first row is in between with the third picture, so it is darker than those
				// around it, and brighter too. It becomes bright with the end of the first flash
				// and the beginning of the second one. But in the first one it can be brighter,
				// and that needs no change of the second one.
				"a part that is brighter and darker",
				{100, 100},
				{"-bm-b-", "--bb--", "----b-", "------b-b-", "------b-b-", "", "", ""},
				9,
			},
			{
				// For the first flash there are two moments, after the first change and after the
				// second one. With what is away at the earlier one there is too little for the
				// flashes after it. With the later one there is enough.
				"a flash that has to be found at its other moment",
				{100, 100},
				{
					"-b-----b-",
					"-bb--b",
					"---bb-",
					"---bb--b",
					"-----bb-",
					"--b----b-",
					"--b-",
					"",
				},
				8,
			},
		}) {
		for without in ([]bit_set[Count]{{}, OTHERS}) {
			window := Window {
				without = without,
				bounds  = FAR,
			}
			defer Window_destroy(&window)
			pixels := make([][4]u8, 341 * 256)
			defer delete(pixels)
			start := time.tick_now()
			stopsAt := -1
			for step in 0 ..< 13 {
				for &pixel, index in pixels {
					row := item.rows[index / 341 / 32]
					pixel = BLACK
					switch row != "" ? row[min(step, len(row) - 1)] : '-' {
					case 'b':
						pixel = WHITE
					case 'm':
						pixel = lit(0.5)
					}
				}
				testFrame(&window, start, step * item.delay[0])
				if Window_show(&window, 1, slice.to_bytes(pixels), 341, 256, {341, 256}, 0) {
					stopsAt = step
					break
				}
			}
			testing.expectf(t, stopsAt == item.stopsAt, "%s, %v: %d", item.name, without, stopsAt)
		}
	}
}

// Two GIFs of which neither shows enough, and which never change in the same frame.
@(test)
testGIFsOutOfStep :: proc(t: ^testing.T) {
	window := Window {
		without = OTHERS,
		bounds  = FAR,
	}
	defer Window_destroy(&window)
	start := time.tick_now()
	stopsAt := -1
	for step in 0 ..< 40 {
		testFrame(&window, start, step * 40)
		level, top := u8(step / 2 % 2 * 255), f32(step % 2 * 100)
		if testShow(&window, u64(step % 2), level, {341, 40}, top) {
			stopsAt = step
			break
		}
	}
	// Both are away together from the third picture on, in every second frame.
	testing.expect_value(t, stopsAt, 17)
}

// A flash counts all of its changes, also from a picture that was there for longer than a second.
@(test)
testFlashesAfterAPause :: proc(t: ^testing.T) {
	window := Window {
		without = OTHERS,
		bounds  = FAR,
	}
	defer Window_destroy(&window)
	start := time.tick_now()
	testFrame(&window, start, 0)
	testing.expect(t, !testShow(&window, 1, 0, {341, 128}))
	stopsAt := -1
	for step in 1 ..< 12 {
		testFrame(&window, start, 1100 + step * 200)
		if testShow(&window, 1, u8(step % 2 * 255), {341, 128}) {
			stopsAt = step
			break
		}
	}
	testing.expect_value(t, stopsAt, 5)
}

// What inSquares leaves, cell by cell.
@(test)
testSquares :: proc(t: ^testing.T) {
	for _ in 0 ..< 400 {
		size := [2]int{1 + rand.int_max(40), 1 + rand.int_max(12)}
		flashes: Flashes
		defer Flashes_destroy(&flashes)
		drawn := [2]f32{f32(size.x), f32(size.y)} * rand.choice([]f32{0.4, 0.7, 1, 1.5, 2, 4})
		pixels := make([]u8, size.x * size.y * 4, context.temp_allocator)
		_ = Flashes_add(&flashes, pixels, size.x, size.y, drawn, 1)
		columns, rows, square := flashes.columns, flashes.rows, flashes.square
		set := make([]bool, columns * rows, context.temp_allocator)
		cells := make([]u16, len(flashes.near), context.temp_allocator)
		often := rand.choice([]f32{0.5, 0.8, 0.95})
		for &one, index in set {
			one = rand.float32() < often
			at := index / columns * flashes.stride + index % columns
			cells[at / LANES] |= u16(one) << uint(at % LANES)
		}
		expected := make([]bool, len(set), context.temp_allocator)
		for top in 0 ..= rows - square {
			for left in 0 ..= columns - square {
				all := true
				for index in 0 ..< square * square {
					all &&= set[(top + index / square) * columns + left + index % square]
				}
				for index in 0 ..< square * square {
					expected[(top + index / square) * columns + left + index % square] ||= all
				}
			}
		}
		inSquares(&flashes, cells)
		for index in 0 ..< flashes.stride * rows {
			row, column := index / flashes.stride, index % flashes.stride
			is := cells[index / LANES] >> uint(index % LANES) & 1 == 1
			good := is == (column < columns && expected[row * columns + column])
			testing.expectf(t, good, "%v, squares of %d: %d, %d", size, square, column, row)
		}
	}
}

// The means, one by one.
@(test)
testMeans :: proc(t: ^testing.T) {
	for size in ([][2]int{{1, 1}, {2, 3}, {16, 5}, {17, 4}, {18, 1}, {50, 7}}) {
		flashes: Flashes
		defer Flashes_destroy(&flashes)
		pixels := make([][4]u8, size.x * size.y, context.temp_allocator)
		for &pixel in pixels {
			pixel = gray(u8(rand.int_max(256)))
		}
		drawn := [2]f32{f32(size.x), f32(size.y)}
		_ = Flashes_add(&flashes, slice.to_bytes(pixels), size.x, size.y, drawn, 1)
		cells := flashes.pictures[0].cells[.Brightness]
		for y in 0 ..< size.y {
			for x in 0 ..< size.x {
				total := 0
				for weightY, atY in ([]int{1, 2, 1}) {
					for weightX, atX in ([]int{1, 2, 1}) {
						column := clamp(x + atX - 1, 0, size.x - 1)
						row := clamp(y + atY - 1, 0, size.y - 1)
						value := cells[.Own][row * flashes.stride + column]
						total += int(value) * weightX * weightY
					}
				}
				mean := int(cells[.Mean][y * flashes.stride + x])
				testing.expectf(t, mean == total / 16, "%v at %d, %d: %d", size, x, y, mean)
			}
		}
	}
}

// Squares of a tenth of a degree or more flash, however weak they are and however the picture is
// scaled, and finer ones do not.
@(test)
testFineSquares :: proc(t: ^testing.T) {
	// Pixels for each point.
	for scale in ([]f32{1, 1.25, 1.5, 1.75, 2, 3}) {
		for side in 1 ..= int(7 * scale) {
			for light in ([]f32{0.12, 0.7}) {
				size := [2]int{int(240 * scale), int(160 * scale)}
				window: Window
				defer Window_destroy(&window)
				picture := make([][4]u8, size.x * size.y, context.temp_allocator)
				start := time.tick_now()
				stops := false
				for step in 0 ..< 8 {
					for &pixel, index in picture {
						square := index % size.x / side + index / size.x / side
						pixel = lit((square + step) % 2 == 0 ? 0.2 : 0.2 + light)
					}
					now := time.tick_add(start, time.Duration(step) * 100 * time.Millisecond)
					Window_nextFrame(&window, now)
					bytes := slice.to_bytes(picture)
					stops ||= Window_show(&window, 1, bytes, size.x, size.y, {240, 160}, 0)
				}
				// Slightly finer ones may stop too, and below a scale of 2 all with 3 pixels each
				// way. Of the strong ones the means change.
				points := f32(side) / scale
				finest := scale < 2 ? 2.9 / scale : 2.9
				good := stops ? points > (light < 0.5 ? finest : 1) : points < FINE
				testing.expectf(t, good, "%d of %v, %v: stops %v", side, scale, light, stops)
				free_all(context.temp_allocator)
			}
		}
	}
}

// Shapes of a tenth of a degree or more that do not stand upright: slanted stripes and diamonds
// that change places, on a little more than a quarter of a field.
@(test)
testShapesThatAreNotUpright :: proc(t: ^testing.T) {
	SIZE :: [2]int{341, 256}
	for diamonds in ([]bool{false, true}) {
		for width in 5 ..= 8 { 	// along a row, so 3.5 points to 5.7 across
			for light in ([]f32{0.105, 0.12, 0.14}) {
				window: Window
				defer Window_destroy(&window)
				picture := make([][4]u8, SIZE.x * SIZE.y)
				defer delete(picture)
				slice.fill(picture, lit(0.2))
				start := time.tick_now()
				stops := false
				for step in 0 ..< 14 {
					for &pixel, index in picture {
						x, y := index % SIZE.x, index / SIZE.x
						if x < SIZE.x / 3 {
							shape := (x + y) / width
							shape += diamonds ? (x - y + 100 * width) / width : 0
							pixel = lit((shape + step) % 2 == 0 ? 0.2 : 0.2 + light)
						}
					}
					testFrame(&window, start, step * 100)
					bytes := slice.to_bytes(picture)
					stops ||= Window_show(&window, 1, bytes, SIZE.x, SIZE.y, {341, 256}, 0)
				}
				testing.expectf(t, stops, "diamonds %v, %d, %v", diamonds, width, light)
			}
		}
	}
}

// Down to a single pixel, and one that is not drawn at all. The last cells of a row or column can
// have fewer pixels.
@(test)
testPicturesOfEachSize :: proc(t: ^testing.T) {
	blinks :: proc(step, x, y: int) -> [4]u8 {return step % 2 == 0 ? BLACK : WHITE}
	for size in ([][2]int{{1, 1}, {1, 300}, {15, 3}, {17, 16}, {33, 2}, {1361, 1023}}) {
		for drawn in ([][2]f32{{341, 256}, {150, 150}, {140, 150}}) {
			stops := testStopsAt(blinks, {50, 50}, size, drawn, 12) >= 0
			area := drawn.x * drawn.y
			testing.expectf(t, stops == (area >= AREA), "%v as %v: %v", size, drawn, stops)
		}
		testing.expect_value(t, testStopsAt(blinks, {50, 50}, size, {0.001, 0}, 12), -1)
	}
}

// Shows all of a GIF in one gray.
@(private = "file")
testShow :: proc(
	window: ^Window,
	id: u64,
	level: u8,
	size := [2]int{341, 256},
	top := f32(0),
) -> bool {
	pixels := make([]u8, size.x * size.y * 4, context.temp_allocator)
	slice.fill(slice.reinterpret([][4]u8, pixels), gray(level))
	return Window_show(window, id, pixels, size.x, size.y, {f32(size.x), f32(size.y)}, top)
}

// A quarter of a field.
@(private = "file")
QUARTER :: [2]int{341, 64}

@(private = "file")
testFrame :: proc(window: ^Window, start: time.Tick, milliseconds: int) {
	free_all(context.temp_allocator)
	Window_nextFrame(window, time.tick_add(start, time.Duration(milliseconds) * time.Millisecond))
}

// Four flashes in less than a second, with all changes of all four, by when the pictures came on
// screen. Two of eight bands make each flash: one becomes bright, the other dark a little later,
// and both go back when the next flash begins. The simpler count never sees that.
@(test)
testFlashesInASecond :: proc(t: ^testing.T) {
	for item in ([]struct {
			between: int, // ms, from one flash to the next
			late:    int, // how long after it was asked the first of these pictures came
			bright:  [4]u8,
			stops:   bool,
		} {
			{249, 0, WHITE, true},
			{249, 0, DARK_RED, true},
			{250, 0, WHITE, false},
			{260, 0, WHITE, false},
			{260, 39, WHITE, false},
			{260, 41, WHITE, true},
		}) {
		window: Window
		defer Window_destroy(&window)
		start := time.tick_now()
		bands := [8][4]u8 {
			0 ..< 8 = BLACK,
		}
		for flash in 0 ..< 4 {
			bands[flash * 2 + 1] = item.bright
		}
		show :: proc(window: ^Window, bands: [8][4]u8) -> bool {
			W :: 341
			pixels := make([][4]u8, W * 256, context.temp_allocator)
			for &pixel, index in pixels {
				pixel = bands[index / W / 32]
			}
			return Window_show(window, 1, slice.to_bytes(pixels), W, 256, {W, 256}, 0)
		}
		testFrame(&window, start, -100)
		stops := show(&window, bands)
		for flash in 0 ..= 4 {
			if flash > 0 {
				bands[flash * 2 - 2] = BLACK
				bands[flash * 2 - 1] = item.bright
			}
			if flash < 4 {
				bands[flash * 2] = item.bright
			}
			testFrame(&window, start, flash * item.between)
			stops ||= show(&window, bands)
			if flash == 0 {
				late := time.Duration(item.late) * time.Millisecond
				Window_shownAt(&window, time.tick_add(start, late))
			}
			if flash < 4 {
				bands[flash * 2 + 1] = BLACK
				testFrame(&window, start, flash * item.between + 50)
				stops ||= show(&window, bands)
			}
		}
		testing.expectf(t, stops == item.stops, "%v: %v", item, stops)
	}
}

// What a GIF has shown counts for a second after it has ended, and the picture that was refused
// was never seen.
@(test)
testGIFsThatHaveEnded :: proc(t: ^testing.T) {
	start := time.tick_now()
	for forgets in ([]bool{true, false}) {
		window: Window
		defer Window_destroy(&window)
		stopsAt := -1
		for step in 0 ..< 12 {
			if step == 4 && forgets {
				Window_forget(&window, 1)
			}
			testFrame(&window, start, step * 50)
			id := u64(forgets && step >= 4 ? 2 : 1)
			if testShow(&window, id, u8(step % 2 * 255), QUARTER) {
				stopsAt = step
				break
			}
		}
		// One alone stops with its seventh change. The first one has flashed once before it ended,
		// so the third flash of the second is the fourth.
		testing.expect_value(t, stopsAt, forgets ? 10 : 7)

		refused := window.firstMoment + len(window.moments) - 1
		for part in window.parts {
			testing.expect(t, part.to < refused, "expected nothing of the refused picture")
		}
		for gif in window.gifs {
			testing.expect(t, gif.ended && gif.flashes.pictures[0].moment < refused)
		}
		testing.expect(t, !window.moments[len(window.moments) - 1].flashed)

		// None of it is kept for longer than that, also when nothing else plays.
		later := time.tick_add(start, 1550 * time.Millisecond)
		testing.expect(t, Window_forgetOld(&window, time.tick_add(later, -time.Second)))
		testing.expect(t, !Window_forgetOld(&window, later) && len(window.gifs) == 0)

		// Another one may flash three times once all of that is more than a second ago.
		for flash in 0 ..< 3 {
			testFrame(&window, start, 1550 + flash * 100)
			testing.expect(t, !testShow(&window, 3, 0, QUARTER), "expected three flashes")
			testFrame(&window, start, 1600 + flash * 100)
			testing.expect(t, !testShow(&window, 3, 255, QUARTER), "expected three flashes")
		}
		testFrame(&window, start, 1850)
		testing.expect(t, !testShow(&window, 3, 0, QUARTER), "expected three flashes")
		testFrame(&window, start, 1900)
		testing.expect(t, testShow(&window, 3, 255, QUARTER), "expected the fourth stopped")
	}
}

// One that moves in the window while it flashes, and frames that are closer together than any the
// client draws. While it moves, each change counts for the flash before it and for the one after.
@(test)
testFlashesInManyFrames :: proc(t: ^testing.T) {
	window: Window
	defer Window_destroy(&window)
	start := time.tick_now()
	stopsAt := -1
	for step in 0 ..< 100 {
		testFrame(&window, start, step * 10)
		testing.expect(t, !testShow(&window, 1, 100, {20, 20}, 300))
		if step % 5 == 0 && testShow(&window, 2, u8(step / 5 % 2 * 255), QUARTER, f32(-step)) {
			stopsAt = step
			break
		}
		testing.expect(t, len(window.moments) <= MOMENTS_MAX)
	}
	testing.expect_value(t, stopsAt, 25)
	for step in 100 ..< 300 {
		testFrame(&window, start, step * 10)
		testing.expect(t, !testShow(&window, 1, 100, {20, 20}, 300))
		testing.expect(t, len(window.moments) <= MOMENTS_MAX)
	}
	testing.expect_value(t, len(window.parts), 0)
}

// However a sender makes a GIF, the count has bounds that it does not go beyond, and a GIF for
// which they are not enough stops. These are in the largest box, change with nearly every picture
// and come close to four flashes again and again: small squares of which each has a beat of its
// own.
@(test)
testCountHasBounds :: proc(t: ^testing.T) {
	W :: 460
	H :: 320
	// A number of its own for each square of 4 points.
	own :: proc(x, y: int) -> int {
		number := u32(x / 4 * 7919 + y / 4 * 104729) * 2654435761
		return int(number >> 16)
	}
	// What the pictures of a second and what is known of each cell take, and the counts of tiles.
	KEPT_MAX :: 32 << 20 + BOUNDS.partBytes
	reachedWork := false
	for paint, number in ([]TestPaint {
			// Waves of all grays.
			proc(step, x, y: int) -> [4]u8 {
				at := f32(step) / 12 + f32(own(x, y) % 256) / 256
				return gray(u8(127 + 127 * math.sin(math.TAU * at)))
			},
			// Black and white, with four of 9 pictures bright, or three in five squares four of 12.
			proc(step, x, y: int) -> [4]u8 {
				return (step + own(x, y)) % 9 < 4 ? WHITE : BLACK
			},
			proc(step, x, y: int) -> [4]u8 {
				return own(x, y) % 5 < 3 && (step + own(y, x)) % 12 < 4 ? WHITE : BLACK
			},
			// The same twice, in brightness and in red.
			proc(step, x, y: int) -> [4]u8 {
				at := f32(step) / 12 + f32(own(x, y) % 256) / 256
				return {u8(127 + 127 * math.sin(math.TAU * at)), 0, 0, 255}
			},
		}) {
		kept, passing: mem.Tracking_Allocator
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
		defer mem.dynamic_arena_destroy(&arena)
		mem.tracking_allocator_init(&kept, context.allocator, context.allocator)
		defer mem.tracking_allocator_destroy(&kept)
		mem.tracking_allocator_init(
			&passing,
			mem.dynamic_arena_allocator(&arena),
			context.allocator,
		)
		defer mem.tracking_allocator_destroy(&passing)

		pixels := make([][4]u8, W * H)
		defer delete(pixels)
		window: Window
		stops := false
		start := time.tick_now()
		slowest: time.Duration
		for step in 0 ..< 60 {
			for &pixel, at in pixels {
				pixel = paint(step, at % W, at / W)
			}
			context.allocator = mem.tracking_allocator(&kept)
			context.temp_allocator = mem.tracking_allocator(&passing)
			now := time.tick_add(start, time.Duration(step * 33) * time.Millisecond)
			Window_nextFrame(&window, now)
			before := time.tick_now()
			stops = Window_show(&window, 1, slice.to_bytes(pixels), W, H, {W, H}, 0)
			slowest = max(slowest, time.tick_since(before))
			free_all(context.temp_allocator)
			// It is asked before each two flashes, so what these take can come on top.
			testing.expect(t, window.search.work <= BOUNDS.work * 3 / 2)
			reachedWork ||= window.search.work > BOUNDS.work
			if stops {
				break
			}
		}
		testing.expectf(t, stops, "%d: expected it to stop", number)
		{
			context.allocator = mem.tracking_allocator(&kept)
			// A second later nothing is left of it.
			Window_forgetOld(&window, time.tick_add(start, time.Minute))
			left := kept.current_memory_allocated
			testing.expectf(t, left < 4 << 10, "%d: %d bytes are left", number, left)
			Window_destroy(&window)
		}
		// A tenth of that on a PC, with -o:speed.
		testing.expectf(t, slowest < 2 * time.Second, "slowest: %v", slowest)
		most := int(kept.peak_memory_allocated)
		testing.expectf(t, most < KEPT_MAX, "kept: %v", most)
		most = int(passing.peak_memory_allocated)
		testing.expectf(t, most < BOUNDS.searchBytes * 5 / 4, "passing: %v", most)
	}
	testing.expect(t, reachedWork, "expected one that needs too much work")
}

// How fast something may blink: three times a second, and twice where it fills half of a field or
// more, because then one half of it can flash while the other half goes back.
@(test)
testHowFastItMayBlink :: proc(t: ^testing.T) {
	for item in ([]struct {
			size:  [2]int,
			every: int, // ms, each of the two pictures
			stops: bool,
		} {
			{QUARTER, 166, true},
			{QUARTER, 167, false},
			{{341, 124}, 167, false},
			{{341, 128}, 249, true},
			{{341, 128}, 250, false},
			{{460, 320}, 249, true},
			{{460, 320}, 250, false},
		}) {
		window: Window
		defer Window_destroy(&window)
		start := time.tick_now()
		stops := false
		for step in 0 ..< 16 {
			testFrame(&window, start, step * item.every)
			stops ||= testShow(&window, 1, u8(step % 2 * 255), item.size)
		}
		testing.expectf(t, stops == item.stops, "%v: %v", item, stops)
	}
}

// Each of the bounds stops a GIF by itself: here one that blinks over a quarter and a half of a
// field, too slowly to be stopped, which only the exact search can tell.
@(test)
testEachBoundStops :: proc(t: ^testing.T) {
	enough := BOUNDS
	for bounds, which in ([]Maybe(Bounds) {
			nil,
			enough,
			Bounds{enough.kinds, 0, enough.searchBytes, enough.work},
			Bounds{enough.kinds, enough.partBytes, 0, enough.work},
			Bounds{enough.kinds, enough.partBytes, enough.searchBytes, 0},
		}) {
		window := Window {
			bounds = bounds,
		}
		defer Window_destroy(&window)
		start := time.tick_now()
		stops := false
		for step in 0 ..< 12 {
			testFrame(&window, start, step * 210)
			stops ||= testShow(&window, 1, u8(step % 2 * 255), {341, 96})
		}
		testing.expectf(t, stops == (which >= 2), "%v: %v", bounds, stops)
	}
}
