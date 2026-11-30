package client

// Synthetic video sources for measurements (#212, dev/video-measure.sh). The test pattern is
// flat colour bars, which VP9 codes in a few hundred bytes a frame; these cost the encoder about
// what real content does, and arrive in the pixel formats real sources deliver, so the capture
// thread's conversion to I420 is measured too.
//
//   synthetic:camera[:WxH[@FPS]]  YUY2, like a webcam: a detailed still background (shelves and
//                                 texture), a textured ellipse drifting across it (the person),
//                                 and sensor grain on every pixel of every frame
//   synthetic:screen[:WxH[@FPS]]  BGRx, like a desktop capture: a wallpaper and windows of
//                                 text-like glyphs, a terminal whose text scrolls by
//                                 VIDEO_SYNTHETIC_SCROLL_LINES_PER_SECOND lines a second, and
//                                 a moving pointer
// Default size 1280x720 (camera) or 1920x1080 (screen), 30 fps.
//
// Both carry two grids of luma blocks in the top-left corner (the marks): the frame index and
// the capture time, the low 32 bits of the monotonic clock in microseconds when the picture was
// drawn, each 32 bits and 16 check bits like the pattern's grid. videoSyntheticReadMarks reads
// them back from a decoded picture, so a receiver on the same host (one monotonic clock) knows
// each picture's capture-to-decode latency. Everything is drawn from a fixed seed, so two runs
// send the same pictures. The marks are small (VIDEO_SYNTHETIC_MARK_COLUMNS_PER_WIDTH), so a
// picture the sender scaled down below about 640 pixels wide may not read back.

import "core:math"
import "core:mem"
import "core:strings"
import "core:time"
import "vpx"

VIDEO_SYNTHETIC_SPEC_KIND :: "synthetic"
VIDEO_SYNTHETIC_CAMERA_DEFAULT_WIDTH :: 1280
VIDEO_SYNTHETIC_CAMERA_DEFAULT_HEIGHT :: 720
VIDEO_SYNTHETIC_SCREEN_DEFAULT_WIDTH :: 1920
VIDEO_SYNTHETIC_SCREEN_DEFAULT_HEIGHT :: 1080
// A mark block is width / 80 by height / 54 pixels: 16x13 at 1280x720, 24x20 at 1920x1080.
VIDEO_SYNTHETIC_MARK_COLUMNS_PER_WIDTH :: 80
VIDEO_SYNTHETIC_MARK_ROWS_PER_HEIGHT :: 54
// The smallest picture the marks fit in with blocks of at least 4x4 pixels.
VIDEO_SYNTHETIC_MIN_WIDTH :: 4 * VIDEO_SYNTHETIC_MARK_COLUMNS_PER_WIDTH
VIDEO_SYNTHETIC_MIN_HEIGHT :: 4 * VIDEO_SYNTHETIC_MARK_ROWS_PER_HEIGHT
// Sensor grain: every luma sample moves by up to this much, a triangular distribution.
VIDEO_SYNTHETIC_GRAIN :: 3
VIDEO_SYNTHETIC_SCROLL_LINES_PER_SECOND :: 4

@(private = "file")
VIDEO_SYNTHETIC_NOISE_SIZE :: 1 << 16
@(private = "file")
VIDEO_SYNTHETIC_GLYPHS :: 64
@(private = "file")
VIDEO_SYNTHETIC_GLYPH_WIDTH :: 7
@(private = "file")
VIDEO_SYNTHETIC_GLYPH_HEIGHT :: 11
@(private = "file")
VIDEO_SYNTHETIC_CELL_WIDTH :: 9
@(private = "file")
VIDEO_SYNTHETIC_LINE_HEIGHT :: 16
@(private = "file")
VIDEO_SYNTHETIC_POINTER_WIDTH :: 12
@(private = "file")
VIDEO_SYNTHETIC_POINTER_HEIGHT :: 19

// videoParseSyntheticSpec parses what follows "synthetic:": camera|screen[:WxH[@FPS]].
videoParseSyntheticSpec :: proc(text: string) -> (spec: VideoSourceSpec, ok: bool) {
	kindText, colon, sizeText := strings.partition(text, ":")
	switch kindText {
	case "camera":
		spec = {
			kind   = .SyntheticCamera,
			width  = VIDEO_SYNTHETIC_CAMERA_DEFAULT_WIDTH,
			height = VIDEO_SYNTHETIC_CAMERA_DEFAULT_HEIGHT,
			fps    = VIDEO_SOURCE_DEFAULT_FPS,
		}
	case "screen":
		spec = {
			kind   = .SyntheticScreen,
			width  = VIDEO_SYNTHETIC_SCREEN_DEFAULT_WIDTH,
			height = VIDEO_SYNTHETIC_SCREEN_DEFAULT_HEIGHT,
			fps    = VIDEO_SOURCE_DEFAULT_FPS,
		}
	case:
		return {}, false
	}
	if colon != "" {
		patternText := strings.concatenate({"pattern:", sizeText}, context.temp_allocator)
		pattern := videoParseSourceSpec(patternText) or_return
		spec.width = pattern.width
		spec.height = pattern.height
		spec.fps = pattern.fps
	}
	// YUY2 pairs pixels; the marks need room.
	if spec.width % 2 != 0 ||
	   spec.width < VIDEO_SYNTHETIC_MIN_WIDTH ||
	   spec.height < VIDEO_SYNTHETIC_MIN_HEIGHT {
		return {}, false
	}
	return spec, true
}

// The marks' block size and where the time grid starts (one block right of the index grid).
videoSyntheticMarkGeometry :: proc(
	width, height: int,
) -> (
	blockWidth, blockHeight, timeOriginX: int,
) {
	blockWidth = max(width / VIDEO_SYNTHETIC_MARK_COLUMNS_PER_WIDTH, 1)
	blockHeight = max(height / VIDEO_SYNTHETIC_MARK_ROWS_PER_HEIGHT, 1)
	timeOriginX = (VIDEO_PATTERN_COLUMNS + 1) * blockWidth
	return
}

// The capture clock the marks carry: the monotonic clock's microseconds, low 32 bits (it wraps
// every 71 minutes; differences are taken modulo 2^32).
videoSyntheticClockUS :: proc() -> u32 {
	return u32(u64(time.tick_now()._nsec / 1000) & u64(max(u32)))
}

// videoSyntheticReadMarks reads the frame index and capture time from a picture's luma plane.
videoSyntheticReadMarks :: proc(
	luma: [^]u8,
	stride, width, height: int,
) -> (
	index: u32,
	captureUS: u32,
	ok: bool,
) {
	if luma == nil || width < VIDEO_SYNTHETIC_MIN_WIDTH || height < VIDEO_SYNTHETIC_MIN_HEIGHT {
		return 0, 0, false
	}
	blockWidth, blockHeight, timeOriginX := videoSyntheticMarkGeometry(width, height)
	index = videoPatternReadGrid(luma, stride, 0, 0, blockWidth, blockHeight) or_return
	captureUS = videoPatternReadGrid(
		luma,
		stride,
		timeOriginX,
		0,
		blockWidth,
		blockHeight,
	) or_return
	return index, captureUS, true
}

videoSyntheticReadPicture :: proc(
	picture: ^VideoPicture,
) -> (
	index: u32,
	captureUS: u32,
	ok: bool,
) {
	return videoSyntheticReadMarks(
		raw_data(picture.planes[0]),
		picture.strides[0],
		picture.width,
		picture.height,
	)
}

// xorshift32: the generator's own random numbers, from a fixed seed.
@(private = "file")
videoSyntheticRandom :: proc(seed: ^u32) -> u32 {
	x := seed^
	x ~= x << 13
	x ~= x >> 17
	x ~= x << 5
	seed^ = x
	return x
}

@(private = "file")
videoSyntheticClamp :: proc(value: int) -> u8 {
	return u8(clamp(value, 0, 255))
}

@(private = "file")
VideoSyntheticSource :: struct {
	kind:          VideoSourceKind,
	width:         int,
	height:        int,
	clock:         VideoSourceClock,
	next:          u64,
	seed:          u32,
	// What nextFrame lends: YUY2 (camera) or BGRx (screen), width × height.
	frame:         []u8,
	stride:        int,
	// Camera: the still background (luma, then U and V at half width), the person's texture
	// (luma over its bounding box) and the grain table.
	background:    []u8,
	backgroundU:   []u8,
	backgroundV:   []u8,
	person:        []u8,
	personWidth:   int,
	personHeight:  int,
	noise:         []i8,
	lumaRow:       []u8,
	// Screen: the glyph atlas, the terminal's rectangle and lines scrolled so far, the pointer
	// and the pixels under it.
	glyphs:        [VIDEO_SYNTHETIC_GLYPHS][VIDEO_SYNTHETIC_GLYPH_HEIGHT]u8,
	terminal:      [4]int,
	scrolled:      u64,
	pointerX:      int,
	pointerY:      int,
	pointerSaved:  bool,
	pointerPixels: [VIDEO_SYNTHETIC_POINTER_WIDTH * VIDEO_SYNTHETIC_POINTER_HEIGHT]u32,
	allocator:     mem.Allocator,
}

videoOpenSyntheticSource :: proc(
	spec: VideoSourceSpec,
	paced: bool,
	allocator := context.allocator,
) -> (
	source: VideoSource,
	ok: bool,
	errorText: string,
) {
	if spec.width % 2 != 0 ||
	   spec.width < VIDEO_SYNTHETIC_MIN_WIDTH ||
	   spec.height < VIDEO_SYNTHETIC_MIN_HEIGHT ||
	   spec.width > vpx.MAX_SIZE ||
	   spec.height > vpx.MAX_SIZE ||
	   spec.fps < 1 ||
	   spec.fps > VIDEO_SOURCE_MAX_FPS {
		return {}, false, "invalid synthetic source size or frame rate"
	}
	state := new(VideoSyntheticSource, allocator)
	state.allocator = allocator
	state.kind = spec.kind
	state.width = spec.width
	state.height = spec.height
	state.clock = {paced = paced, fps = spec.fps}
	state.seed = 0x2545f491
	if spec.kind == .SyntheticCamera {
		state.stride = spec.width * 2
		state.frame = make([]u8, state.stride * spec.height, allocator)
		videoSyntheticCameraInit(state)
	} else {
		state.stride = spec.width * 4
		state.frame = make([]u8, state.stride * spec.height, allocator)
		videoSyntheticScreenInit(state)
	}
	source = {
		data      = state,
		nextFrame = videoSyntheticNextFrame,
		close     = videoSyntheticClose,
		lastError = videoSyntheticLastError,
		width     = spec.width,
		height    = spec.height,
		fps       = spec.fps,
	}
	return source, true, ""
}

@(private = "file")
videoSyntheticNextFrame :: proc(
	data: rawptr,
	frame: ^VideoSourceFrame,
	timeoutMS: int,
) -> VideoSourceResult {
	state := (^VideoSyntheticSource)(data)
	if !VideoSourceClock_wait(&state.clock, state.next, timeoutMS) {
		return .NoFrame
	}
	index := state.next
	state.next += 1
	format: vpx.PixelFormat
	if state.kind == .SyntheticCamera {
		videoSyntheticCameraDraw(state, index)
		format = .YUY2
	} else {
		videoSyntheticScreenDraw(state, index)
		format = .BGRX
	}
	// The capture time last, just before the picture is handed over.
	videoSyntheticDrawMarks(state, u32(index & u64(max(u32))), videoSyntheticClockUS())
	frame^ = {
		format    = format,
		width     = state.width,
		height    = state.height,
		planes    = {raw_data(state.frame), nil, nil},
		strides   = {state.stride, 0, 0},
		timestamp = VideoSourceClock_timestamp(&state.clock, index),
		index     = index,
	}
	return .Frame
}

@(private = "file")
videoSyntheticClose :: proc(data: rawptr) {
	state := (^VideoSyntheticSource)(data)
	allocator := state.allocator
	delete(state.frame, allocator)
	delete(state.background, allocator)
	delete(state.backgroundU, allocator)
	delete(state.backgroundV, allocator)
	delete(state.person, allocator)
	delete(state.noise, allocator)
	delete(state.lumaRow, allocator)
	free(state, allocator)
}

@(private = "file")
videoSyntheticLastError :: proc(data: rawptr) -> string {
	return ""
}

// ── Marks ─────────────────────────────────────────────────────────

@(private = "file")
videoSyntheticDrawMarks :: proc(state: ^VideoSyntheticSource, index, captureUS: u32) {
	blockWidth, blockHeight, timeOriginX := videoSyntheticMarkGeometry(state.width, state.height)
	videoSyntheticDrawGrid(state, 0, blockWidth, blockHeight, index)
	videoSyntheticDrawGrid(state, timeOriginX, blockWidth, blockHeight, captureUS)
}

@(private = "file")
videoSyntheticDrawGrid :: proc(
	state: ^VideoSyntheticSource,
	originX, blockWidth, blockHeight: int,
	number: u32,
) {
	for bit in 0 ..< VIDEO_PATTERN_COLUMNS * VIDEO_PATTERN_ROWS {
		x0 := originX + (bit % VIDEO_PATTERN_COLUMNS) * blockWidth
		y0 := (bit / VIDEO_PATTERN_COLUMNS) * blockHeight
		one := videoPatternBit(number, bit)
		for y in y0 ..< y0 + blockHeight {
			row := state.frame[y * state.stride:]
			if state.kind == .SyntheticCamera {
				// YUY2: Y U Y V per pixel pair, neutral chroma (blocks start on even pixels
				// only when blockWidth is even; a stray U or V of a block edge stays neutral).
				for x in x0 ..< x0 + blockWidth {
					row[2 * x] = one ? VIDEO_PATTERN_LUMA_ONE : VIDEO_PATTERN_LUMA_ZERO
					row[2 * x + 1] = 128
				}
			} else {
				// BGRx white and black are BT.601 luma 235 and 16.
				value: u8 = one ? 255 : 0
				mem.set(&row[4 * x0], value, 4 * blockWidth)
			}
		}
	}
}

// ── Camera ────────────────────────────────────────────────────────

@(private = "file")
videoSyntheticCameraInit :: proc(state: ^VideoSyntheticSource) {
	width := state.width
	height := state.height
	allocator := state.allocator
	chromaWidth := width / 2
	state.background = make([]u8, width * height, allocator)
	state.backgroundU = make([]u8, chromaWidth * height, allocator)
	state.backgroundV = make([]u8, chromaWidth * height, allocator)
	state.lumaRow = make([]u8, width, allocator)
	// The room: large soft shapes, fine texture on the right (a bookshelf), a lamp's gradient.
	for y in 0 ..< height {
		for x in 0 ..< width {
			fx := f32(x)
			fy := f32(y)
			value := 110 + 45 * math.sin(fx * 0.021 + 0.7 * math.sin(fy * 0.013)) *
				math.cos(fy * 0.017)
			if x > width * 2 / 3 {
				value += 22 * math.sin(fx * 0.31) * math.sin(fy * 0.27)
			}
			value += 30 * (1 - fy / f32(height))
			state.background[y * width + x] = videoSyntheticClamp(int(value))
		}
		for x in 0 ..< chromaWidth {
			fx := f32(2 * x)
			fy := f32(y)
			u := 128 + 18 * math.sin(fx * 0.004 + fy * 0.006)
			v := 134 + 14 * math.cos(fx * 0.005 - fy * 0.003)
			state.backgroundU[y * chromaWidth + x] = videoSyntheticClamp(int(u))
			state.backgroundV[y * chromaWidth + x] = videoSyntheticClamp(int(v))
		}
	}
	// Shelves, frames and books: rectangles with a dark edge.
	for _ in 0 ..< 48 {
		x0 := int(videoSyntheticRandom(&state.seed) % u32(width))
		y0 := int(videoSyntheticRandom(&state.seed) % u32(height))
		w := 16 + int(videoSyntheticRandom(&state.seed) % u32(max(width / 8, 1)))
		h := 16 + int(videoSyntheticRandom(&state.seed) % u32(max(height / 6, 1)))
		shade := int(videoSyntheticRandom(&state.seed) % 80) - 40
		for y in y0 ..< min(y0 + h, height) {
			for x in x0 ..< min(x0 + w, width) {
				edge := y == y0 || x == x0 || y == y0 + h - 1 || x == x0 + w - 1
				at := y * width + x
				if edge {
					state.background[at] = 30
				} else {
					state.background[at] = videoSyntheticClamp(int(state.background[at]) + shade)
				}
			}
		}
	}
	// The person: an ellipse with shading and texture (hair, a striped shirt).
	state.personWidth = max(width / 3, 4)
	state.personHeight = max(height / 2, 4)
	state.person = make([]u8, state.personWidth * state.personHeight, allocator)
	for y in 0 ..< state.personHeight {
		for x in 0 ..< state.personWidth {
			fx := f32(x)
			fy := f32(y)
			value :=
				150 + 40 * (0.5 - fx / f32(state.personWidth)) - 30 * fy / f32(state.personHeight)
			if y < state.personHeight / 5 {
				value = 50 + 15 * math.sin(fx * 0.9) * math.sin(fy * 0.4)
			} else if y > state.personHeight * 3 / 5 {
				value += 35 * math.sin(fy * 0.35)
			} else {
				value += 6 * math.sin(fx * 0.5) * math.sin(fy * 0.45)
			}
			state.person[y * state.personWidth + x] = videoSyntheticClamp(int(value))
		}
	}
	// Grain: a triangular distribution in [-GRAIN, GRAIN], read from a random place per row.
	state.noise = make([]i8, VIDEO_SYNTHETIC_NOISE_SIZE + width, allocator)
	for &sample in state.noise {
		a := int(videoSyntheticRandom(&state.seed) % (VIDEO_SYNTHETIC_GRAIN + 1))
		b := int(videoSyntheticRandom(&state.seed) % (VIDEO_SYNTHETIC_GRAIN + 1))
		sample = i8(a + b - VIDEO_SYNTHETIC_GRAIN)
	}
}

@(private = "file")
videoSyntheticCameraDraw :: proc(state: ^VideoSyntheticSource, index: u64) {
	width := state.width
	height := state.height
	chromaWidth := width / 2
	seconds := f64(index) / f64(state.clock.fps)
	// The person drifts and bobs, as someone in a call does.
	centreX := f64(width) * (0.5 + 0.18 * math.sin(2 * math.PI * seconds / 7))
	centreY := f64(height) * (0.58 + 0.05 * math.sin(2 * math.PI * seconds / 3.1))
	left := int(centreX) - state.personWidth / 2
	top := int(centreY) - state.personHeight / 2
	radiusX := f64(state.personWidth) / 2
	radiusY := f64(state.personHeight) / 2
	for y in 0 ..< height {
		copy(state.lumaRow, state.background[y * width:][:width])
		spanStart, spanEnd := 0, 0
		personY := y - top
		if personY >= 0 && personY < state.personHeight {
			dy := (f64(personY) + 0.5 - radiusY) / radiusY
			half := radiusX * math.sqrt(max(1 - dy * dy, 0))
			spanStart = max(int(centreX - half), 0)
			spanEnd = min(int(centreX + half), width)
			texture := state.person[personY * state.personWidth:]
			for x in spanStart ..< spanEnd {
				state.lumaRow[x] = texture[clamp(x - left, 0, state.personWidth - 1)]
			}
		}
		noise := state.noise[videoSyntheticRandom(&state.seed) % VIDEO_SYNTHETIC_NOISE_SIZE:]
		row := state.frame[y * state.stride:]
		chromaU := state.backgroundU[y * chromaWidth:]
		chromaV := state.backgroundV[y * chromaWidth:]
		for pair in 0 ..< chromaWidth {
			x := 2 * pair
			u := chromaU[pair]
			v := chromaV[pair]
			if x >= spanStart && x < spanEnd {
				// Skin and shirt tones.
				u, v = 112, 150
			}
			row[4 * pair] = videoSyntheticClamp(int(state.lumaRow[x]) + int(noise[x]))
			row[4 * pair + 1] = u
			row[4 * pair + 2] = videoSyntheticClamp(int(state.lumaRow[x + 1]) + int(noise[x + 1]))
			row[4 * pair + 3] = v
		}
	}
}

// ── Screen ────────────────────────────────────────────────────────

@(private = "file")
videoSyntheticPixel :: proc(r, g, b: u8) -> u32 {
	// BGRx in memory, little-endian.
	return u32(b) | u32(g) << 8 | u32(r) << 16
}

@(private = "file")
videoSyntheticPixels :: proc(state: ^VideoSyntheticSource) -> []u32 {
	return ([^]u32)(raw_data(state.frame))[:state.width * state.height]
}

@(private = "file")
videoSyntheticFill :: proc(state: ^VideoSyntheticSource, x0, y0, x1, y1: int, colour: u32) {
	pixels := videoSyntheticPixels(state)
	for y in max(y0, 0) ..< min(y1, state.height) {
		row := pixels[y * state.width:]
		for x in max(x0, 0) ..< min(x1, state.width) {
			row[x] = colour
		}
	}
}

// One line of words of glyphs from the atlas, starting at (x, y), until right.
@(private = "file")
videoSyntheticDrawText :: proc(
	state: ^VideoSyntheticSource,
	x, y, right: int,
	palette: []u32,
) {
	pixels := videoSyntheticPixels(state)
	cursor := x + int(videoSyntheticRandom(&state.seed) % 4) * 2 * VIDEO_SYNTHETIC_CELL_WIDTH
	end := right - int(videoSyntheticRandom(&state.seed) % u32(max((right - x) / 2, 1)))
	for cursor + VIDEO_SYNTHETIC_CELL_WIDTH <= end {
		word := 2 + int(videoSyntheticRandom(&state.seed) % 9)
		colour := palette[videoSyntheticRandom(&state.seed) % u32(len(palette))]
		for _ in 0 ..< word {
			if cursor + VIDEO_SYNTHETIC_CELL_WIDTH > end {
				break
			}
			glyph := &state.glyphs[videoSyntheticRandom(&state.seed) % VIDEO_SYNTHETIC_GLYPHS]
			for gy in 0 ..< VIDEO_SYNTHETIC_GLYPH_HEIGHT {
				py := y + gy
				if py < 0 || py >= state.height {
					continue
				}
				for gx in 0 ..< VIDEO_SYNTHETIC_GLYPH_WIDTH {
					px := cursor + gx
					if glyph[gy] & (1 << uint(gx)) != 0 && px >= 0 && px < state.width {
						pixels[py * state.width + px] = colour
					}
				}
			}
			cursor += VIDEO_SYNTHETIC_CELL_WIDTH
		}
		cursor += VIDEO_SYNTHETIC_CELL_WIDTH
	}
}

@(private = "file")
videoSyntheticScreenInit :: proc(state: ^VideoSyntheticSource) {
	width := state.width
	height := state.height
	pixels := videoSyntheticPixels(state)
	// Glyphs: strokes on a 7x11 grid, like letters at a distance.
	for &glyph in state.glyphs {
		for _ in 0 ..< 3 {
			switch videoSyntheticRandom(&state.seed) % 3 {
			case 0:
				column := videoSyntheticRandom(&state.seed) % VIDEO_SYNTHETIC_GLYPH_WIDTH
				for row in 2 ..< VIDEO_SYNTHETIC_GLYPH_HEIGHT {
					glyph[row] |= u8(1 << column)
				}
			case 1:
				row := 2 + videoSyntheticRandom(&state.seed) % (VIDEO_SYNTHETIC_GLYPH_HEIGHT - 2)
				glyph[row] |= 0x7f
			case 2:
				for row in 2 ..< VIDEO_SYNTHETIC_GLYPH_HEIGHT {
					glyph[row] |= u8(1 << uint((row - 2) * VIDEO_SYNTHETIC_GLYPH_WIDTH / 9))
				}
			}
		}
	}
	// Wallpaper: a vertical gradient with soft diagonal bands.
	for y in 0 ..< height {
		for x in 0 ..< width {
			band := 12 * math.sin(f32(x + y) * 0.004)
			r := 40 + 50 * f32(y) / f32(height) + band
			g := 60 + 20 * f32(x) / f32(width)
			b := 120 + 60 * f32(y) / f32(height) - band
			pixels[y * width + x] = videoSyntheticPixel(
				videoSyntheticClamp(int(r)),
				videoSyntheticClamp(int(g)),
				videoSyntheticClamp(int(b)),
			)
		}
	}
	taskbar := max(height / 27, VIDEO_SYNTHETIC_LINE_HEIGHT)
	videoSyntheticFill(state, 0, height - taskbar, width, height, videoSyntheticPixel(32, 34, 40))
	for icon in 0 ..< 8 {
		x := 12 + icon * (taskbar + 8)
		colour := videoSyntheticPixel(u8(60 + icon * 20), u8(200 - icon * 15), u8(90 + icon * 12))
		videoSyntheticFill(state, x, height - taskbar + 6, x + taskbar - 12, height - 6, colour)
	}
	code := []u32 {
		videoSyntheticPixel(40, 40, 40),
		videoSyntheticPixel(30, 80, 180),
		videoSyntheticPixel(140, 40, 150),
		videoSyntheticPixel(30, 120, 60),
	}
	// The editor: left, most of the height.
	editor := videoSyntheticWindow(
		state,
		{width * 4 / 100, height * 8 / 100, width * 58 / 100, height * 90 / 100},
		videoSyntheticPixel(252, 252, 250),
	)
	for y := editor[1] + 6;
	    y + VIDEO_SYNTHETIC_LINE_HEIGHT < editor[3];
	    y += VIDEO_SYNTHETIC_LINE_HEIGHT {
		videoSyntheticDrawText(state, editor[0] + 48, y, editor[2] - 8, code)
	}
	// A document with a picture: bottom right.
	document := videoSyntheticWindow(
		state,
		{width * 60 / 100, height * 63 / 100, width * 98 / 100, height * 90 / 100},
		videoSyntheticPixel(255, 255, 255),
	)
	pictureRight := document[0] + (document[2] - document[0]) * 2 / 5
	for y in document[1] + 8 ..< document[3] - 8 {
		for x in document[0] + 8 ..< pictureRight {
			fx := f32(x)
			fy := f32(y)
			r := 120 + 60 * math.sin(fx * 0.05) * math.cos(fy * 0.04)
			g := 140 + 50 * math.sin(fy * 0.07)
			b := 90 + 40 * math.cos((fx + fy) * 0.03)
			pixels[y * width + x] = videoSyntheticPixel(
				videoSyntheticClamp(int(r)),
				videoSyntheticClamp(int(g)),
				videoSyntheticClamp(int(b)),
			)
		}
	}
	prose := []u32{videoSyntheticPixel(30, 30, 30)}
	for y := document[1] + 8;
	    y + VIDEO_SYNTHETIC_LINE_HEIGHT < document[3];
	    y += VIDEO_SYNTHETIC_LINE_HEIGHT {
		videoSyntheticDrawText(state, pictureRight + 12, y, document[2] - 8, prose)
	}
	// The terminal: top right, dark, full of log lines; it scrolls.
	state.terminal = videoSyntheticWindow(
		state,
		{width * 60 / 100, height * 8 / 100, width * 98 / 100, height * 60 / 100},
		videoSyntheticPixel(18, 18, 20),
	)
	for y := state.terminal[1] + 4;
	    y + VIDEO_SYNTHETIC_LINE_HEIGHT < state.terminal[3];
	    y += VIDEO_SYNTHETIC_LINE_HEIGHT {
		videoSyntheticTerminalLine(state, y)
	}
}

// Draws a window (a title bar and its body) and returns the body's rectangle.
@(private = "file")
videoSyntheticWindow :: proc(state: ^VideoSyntheticSource, frame: [4]int, body: u32) -> [4]int {
	title := frame[1] + VIDEO_SYNTHETIC_LINE_HEIGHT + 10
	titleColour := videoSyntheticPixel(210, 210, 215)
	videoSyntheticFill(state, frame[0], frame[1], frame[2], title, titleColour)
	videoSyntheticFill(state, frame[0], title, frame[2], frame[3], body)
	return {frame[0], title, frame[2], frame[3]}
}

@(private = "file")
videoSyntheticTerminalLine :: proc(state: ^VideoSyntheticSource, y: int) {
	log := []u32 {
		videoSyntheticPixel(200, 200, 200),
		videoSyntheticPixel(120, 220, 120),
		videoSyntheticPixel(230, 200, 90),
	}
	videoSyntheticDrawText(state, state.terminal[0] + 6, y, state.terminal[2] - 6, log)
}

// Scrolls the terminal by one line: its rows move up and a new line is written at the bottom.
@(private = "file")
videoSyntheticScroll :: proc(state: ^VideoSyntheticSource) {
	pixels := videoSyntheticPixels(state)
	left, top := state.terminal[0], state.terminal[1]
	right, bottom := state.terminal[2], state.terminal[3]
	lines := (bottom - top - 4) / VIDEO_SYNTHETIC_LINE_HEIGHT
	textTop := top + 4
	textBottom := textTop + lines * VIDEO_SYNTHETIC_LINE_HEIGHT
	for y in textTop ..< textBottom - VIDEO_SYNTHETIC_LINE_HEIGHT {
		copy(
			pixels[y * state.width + left:][:right - left],
			pixels[(y + VIDEO_SYNTHETIC_LINE_HEIGHT) * state.width + left:][:right - left],
		)
	}
	last := textBottom - VIDEO_SYNTHETIC_LINE_HEIGHT
	videoSyntheticFill(state, left, last, right, textBottom, videoSyntheticPixel(18, 18, 20))
	videoSyntheticTerminalLine(state, last)
}

// The arrow: a filled triangle with a dark outline, POINTER_WIDTH × POINTER_HEIGHT.
@(private = "file")
videoSyntheticPointerPixel :: proc(x, y: int) -> (inside, outline: bool) {
	// Row y covers 0 ..< y * 2 / 3 + 1 (a slanted right edge), for the first 15 rows.
	if y >= 15 || x > y * 2 / 3 {
		return false, false
	}
	return true, x == 0 || x == y * 2 / 3 || y == 14
}

@(private = "file")
videoSyntheticScreenDraw :: proc(state: ^VideoSyntheticSource, index: u64) {
	pixels := videoSyntheticPixels(state)
	// Restore what the pointer covered last frame.
	if state.pointerSaved {
		for y in 0 ..< VIDEO_SYNTHETIC_POINTER_HEIGHT {
			for x in 0 ..< VIDEO_SYNTHETIC_POINTER_WIDTH {
				px := state.pointerX + x
				py := state.pointerY + y
				if px < state.width && py < state.height {
					pixels[py * state.width + px] =
						state.pointerPixels[y * VIDEO_SYNTHETIC_POINTER_WIDTH + x]
				}
			}
		}
	}
	// The terminal follows the clock, whatever the frame rate.
	due := index * VIDEO_SYNTHETIC_SCROLL_LINES_PER_SECOND / u64(state.clock.fps)
	for state.scrolled < due {
		videoSyntheticScroll(state)
		state.scrolled += 1
	}
	// The pointer wanders over the editor.
	seconds := f64(index) / f64(state.clock.fps)
	state.pointerX = int(f64(state.width) * (0.3 + 0.2 * math.sin(2 * math.PI * seconds / 5.3)))
	state.pointerY = int(f64(state.height) * (0.5 + 0.3 * math.sin(2 * math.PI * seconds / 8.9)))
	for y in 0 ..< VIDEO_SYNTHETIC_POINTER_HEIGHT {
		for x in 0 ..< VIDEO_SYNTHETIC_POINTER_WIDTH {
			px := state.pointerX + x
			py := state.pointerY + y
			if px >= state.width || py >= state.height {
				continue
			}
			at := py * state.width + px
			state.pointerPixels[y * VIDEO_SYNTHETIC_POINTER_WIDTH + x] = pixels[at]
			inside, outline := videoSyntheticPointerPixel(x, y)
			if outline {
				pixels[at] = videoSyntheticPixel(0, 0, 0)
			} else if inside {
				pixels[at] = videoSyntheticPixel(255, 255, 255)
			}
		}
	}
	state.pointerSaved = true
}
