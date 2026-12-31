package client

// Video sources (#89 design 8.2, #206): what a send pipeline captures from. A source is pulled:
// the capture thread calls nextFrame, which waits (up to a timeout) until the next picture is
// due or has arrived, and lends it until the next call or close. Sources that capture on their
// own thread (the SDL camera, a PipeWire stream, DXGI duplication: V-F, V-G, V-H) hand their
// newest frame over inside nextFrame the same way.
//
// Specs, parsed by videoParseSourceSpec for the harness and tests:
//   pattern[:WxH[@FPS]]     moving colour bars with the frame index written in large luma
//                           blocks that survive compression (videoPatternReadFrameNumber reads
//                           it back from a decoded picture); default 1280x720@30
//   file:WxH[@FPS]:PATH     raw I420 frames of that size, looped
//   screen:portal[@FPS]     Linux: the Wayland screen sharing portal (video_screen_linux.odin)
//   screen:x11[:INDEX][@FPS]  Linux: XShm of monitor INDEX (default the primary one)
//   screen:dxgi[:INDEX][@FPS] Windows: DXGI Desktop Duplication of SDL display INDEX (default
//                           the primary one; video_screen_dxgi.odin)
//   camera[:NAME]           an SDL camera by name, the default one without (video_camera.odin);
//                           the wanted size and rate come from the settings, not the spec
//   synthetic:camera|screen[:WxH[@FPS]]  measurement content in a camera's or a desktop's
//                           pixel format, with the frame index and capture time readable back
//                           (video_synthetic.odin)
// Strings in a parsed spec are borrowed from the spec text.

import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import "../common"
import "vpx"

VIDEO_PATTERN_DEFAULT_WIDTH :: 1280
VIDEO_PATTERN_DEFAULT_HEIGHT :: 720
VIDEO_SOURCE_DEFAULT_FPS :: 30
VIDEO_SOURCE_MAX_FPS :: 120

VideoSourceKind :: enum {
	Pattern,
	File,
	ScreenPortal,
	ScreenX11,
	Camera,
	ScreenDXGI,
	// synthetic:camera and synthetic:screen (video_synthetic.odin, #212).
	SyntheticCamera,
	SyntheticScreen,
}

VideoSourceSpec :: struct {
	kind:    VideoSourceKind,
	width:   int,
	height:  int,
	fps:     int,
	// File sources: borrowed from the spec text.
	path:    string,
	// Screen sources: the index in videoScreenMonitors (-1: the primary display).
	display: int,
	// screen:x11 from the monitor picker: VideoScreenMonitor.output, instead of the index.
	output:  uint,
	// Camera sources: the device name, empty for the default; borrowed from the spec text.
	device:  string,
}

// One captured picture, borrowed from the source until its next nextFrame or close.
VideoSourceFrame :: struct {
	format:    vpx.PixelFormat,
	width:     int,
	height:    int,
	planes:    [3][^]u8,
	strides:   [3]int,
	// The capture clock at common.VIDEO_TIMESTAMP_RATE, from the start of the source.
	timestamp: i64,
	// Counts the source's pictures from 0.
	index:     u64,
}

VideoSourceResult :: enum {
	Frame,
	// Nothing within the timeout; call again.
	NoFrame,
	EndOfStream,
	Error,
}

// The source interface. data is the source's own state; close frees it. A source is used by
// one thread at a time (the capture thread, or a test).
VideoSource :: struct {
	data:      rawptr,
	nextFrame: proc(data: rawptr, frame: ^VideoSourceFrame, timeoutMS: int) -> VideoSourceResult,
	close:     proc(data: rawptr),
	lastError: proc(data: rawptr) -> string,
	// What the source delivers, as far as it knows before the first frame.
	width:     int,
	height:    int,
	fps:       int,
}

VideoSource_nextFrame :: proc(
	source: ^VideoSource,
	frame: ^VideoSourceFrame,
	timeoutMS: int,
) -> VideoSourceResult {
	if source.nextFrame == nil {
		return .Error
	}
	return source.nextFrame(source.data, frame, timeoutMS)
}

VideoSource_lastError :: proc(source: ^VideoSource) -> string {
	if source.lastError == nil || source.data == nil {
		return ""
	}
	return source.lastError(source.data)
}

VideoSource_close :: proc(source: ^VideoSource) {
	if source.close != nil && source.data != nil {
		source.close(source.data)
	}
	source^ = {}
}

// videoParseSize parses WxH[@FPS].
@(private = "file")
videoParseSize :: proc(text: string) -> (width, height, fps: int, ok: bool) {
	sizeText, hasFPS, fpsText := strings.partition(text, "@")
	widthText, _, heightText := strings.partition(sizeText, "x")
	widthValue, widthOK := strconv.parse_int(widthText, 10)
	heightValue, heightOK := strconv.parse_int(heightText, 10)
	if !widthOK || !heightOK {
		return
	}
	if widthValue < vpx.MIN_SIZE ||
	   widthValue > vpx.MAX_SIZE ||
	   heightValue < vpx.MIN_SIZE ||
	   heightValue > vpx.MAX_SIZE {
		return
	}
	fps = VIDEO_SOURCE_DEFAULT_FPS
	if hasFPS != "" {
		fpsValue, fpsOK := strconv.parse_int(fpsText, 10)
		if !fpsOK || fpsValue < 1 || fpsValue > VIDEO_SOURCE_MAX_FPS {
			return
		}
		fps = fpsValue
	}
	return widthValue, heightValue, fps, true
}

videoParseSourceSpec :: proc(spec: string) -> (source: VideoSourceSpec, ok: bool) {
	kind, colon, rest := strings.partition(spec, ":")
	switch kind {
	case "pattern":
		if colon == "" {
			return {
					kind = .Pattern,
					width = VIDEO_PATTERN_DEFAULT_WIDTH,
					height = VIDEO_PATTERN_DEFAULT_HEIGHT,
					fps = VIDEO_SOURCE_DEFAULT_FPS,
				},
				true
		}
		width, height, fps := videoParseSize(rest) or_return
		return {kind = .Pattern, width = width, height = height, fps = fps}, true
	case "file":
		sizeText, colon, path := strings.partition(rest, ":")
		if colon == "" || path == "" {
			return {}, false
		}
		width, height, fps := videoParseSize(sizeText) or_return
		return {kind = .File, width = width, height = height, fps = fps, path = path}, true
	case "screen":
		return videoParseScreenSpec(rest)
	case VIDEO_SYNTHETIC_SPEC_KIND:
		return videoParseSyntheticSpec(rest)
	case VIDEO_CAMERA_SPEC_KIND:
		return {kind = .Camera, device = rest}, true
	}
	return {}, false
}

// videoOpenSource opens a parsed spec. paced makes nextFrame wait for each frame's time (the
// capture thread); unpaced sources return the next frame at once (tests, file conversion).
videoOpenSource :: proc(
	spec: VideoSourceSpec,
	paced: bool,
	allocator := context.allocator,
) -> (
	source: VideoSource,
	ok: bool,
	errorText: string,
) {
	switch spec.kind {
	case .Pattern:
		return videoOpenPatternSource(spec.width, spec.height, spec.fps, paced, allocator)
	case .File:
		return videoOpenFileSource(spec.path, spec.width, spec.height, spec.fps, paced, allocator)
	case .ScreenPortal, .ScreenX11, .ScreenDXGI:
		return videoOpenScreenSpec(spec, paced, allocator)
	case .Camera:
		// Always live; videoCameraInit first, on the main thread.
		return videoOpenCameraSource(spec, allocator)
	case .SyntheticCamera, .SyntheticScreen:
		return videoOpenSyntheticSource(spec, paced, allocator)
	}
	return {}, false, "unknown video source"
}

// ── Pacing ────────────────────────────────────────────────────────

// Frame times for a paced or unpaced source: frame N is due N/fps seconds after the start.
VideoSourceClock :: struct {
	paced: bool,
	fps:   int,
	start: time.Tick,
}

VideoSourceClock_timestamp :: proc(clock: ^VideoSourceClock, index: u64) -> i64 {
	return i64(index) * common.VIDEO_TIMESTAMP_RATE / i64(clock.fps)
}

// Waits until frame index is due; false when it is not due within timeoutMS.
VideoSourceClock_wait :: proc(clock: ^VideoSourceClock, index: u64, timeoutMS: int) -> bool {
	if !clock.paced {
		return true
	}
	if index == 0 {
		clock.start = time.tick_now()
	}
	due := time.Duration(i64(index) * i64(time.Second) / i64(clock.fps))
	elapsed := time.tick_since(clock.start)
	if elapsed >= due {
		return true
	}
	wait := due - elapsed
	limit := time.Duration(timeoutMS) * time.Millisecond
	if wait > limit {
		time.sleep(limit)
		return false
	}
	time.sleep(wait)
	return true
}

// ── Test pattern ──────────────────────────────────────────────────

// The frame number grid: VIDEO_PATTERN_COLUMNS × VIDEO_PATTERN_ROWS blocks in the top-left
// quarter-ish of the picture, as fractions of the picture size so a scaled picture reads the
// same. 32 bits of the number, then 16 check bits.
VIDEO_PATTERN_COLUMNS :: 8
VIDEO_PATTERN_ROWS :: 6
VIDEO_PATTERN_NUMBER_BITS :: 32
VIDEO_PATTERN_LUMA_ONE :: 235
VIDEO_PATTERN_LUMA_ZERO :: 16

// The grid covers half the width and 40% of the height.
@(private = "file")
videoPatternGrid :: proc(width, height: int) -> (blockWidth, blockHeight: int) {
	blockWidth = max(width / (2 * VIDEO_PATTERN_COLUMNS), 1)
	blockHeight = max(height * 2 / (5 * VIDEO_PATTERN_ROWS), 1)
	return
}

videoPatternCheck :: proc(number: u32) -> u16 {
	return ~(u16(number) ~ u16(number >> 16)) ~ 0x5a3c
}

// Bit of a grid: the number's 32 bits, then its 16 check bits (the synthetic sources' marks too).
videoPatternBit :: proc(number: u32, bit: int) -> bool {
	if bit < VIDEO_PATTERN_NUMBER_BITS {
		return number & (1 << uint(bit)) != 0
	}
	return videoPatternCheck(number) & (1 << uint(bit - VIDEO_PATTERN_NUMBER_BITS)) != 0
}

// BT.601 limited-range colour bars: white, yellow, cyan, green, magenta, red, blue, black.
@(private = "file")
VIDEO_PATTERN_BARS := [8][3]u8 {
	{235, 128, 128},
	{210, 16, 146},
	{170, 166, 16},
	{145, 54, 34},
	{106, 202, 222},
	{81, 90, 240},
	{41, 240, 110},
	{16, 128, 128},
}

// videoPatternDraw draws pattern frame number into an I420 picture: colour bars that move a
// few pixels per frame, with the number's grid on top.
videoPatternDraw :: proc(picture: ^VideoPicture, number: u32) {
	width := picture.width
	height := picture.height
	barWidth := max(width / len(VIDEO_PATTERN_BARS), 2)
	shift := int(number) * 4
	chromaWidth := picture.strides[1]
	chromaHeight := (height + 1) / 2
	// The bars: one row of each plane, then copied down.
	for x in 0 ..< width {
		bar := ((x + shift) / barWidth) % len(VIDEO_PATTERN_BARS)
		picture.planes[0][x] = VIDEO_PATTERN_BARS[bar][0]
	}
	for x in 0 ..< chromaWidth {
		bar := ((2 * x + shift) / barWidth) % len(VIDEO_PATTERN_BARS)
		picture.planes[1][x] = VIDEO_PATTERN_BARS[bar][1]
		picture.planes[2][x] = VIDEO_PATTERN_BARS[bar][2]
	}
	for row in 1 ..< height {
		copy(picture.planes[0][row * width:][:width], picture.planes[0][:width])
	}
	for row in 1 ..< chromaHeight {
		copy(picture.planes[1][row * chromaWidth:][:chromaWidth], picture.planes[1][:chromaWidth])
		copy(picture.planes[2][row * chromaWidth:][:chromaWidth], picture.planes[2][:chromaWidth])
	}
	// The grid: luma blocks on neutral chroma.
	blockWidth, blockHeight := videoPatternGrid(width, height)
	gridWidth := blockWidth * VIDEO_PATTERN_COLUMNS
	gridHeight := blockHeight * VIDEO_PATTERN_ROWS
	for row in 0 ..< min(gridHeight, height) {
		line := picture.planes[0][row * width:]
		for column in 0 ..< VIDEO_PATTERN_COLUMNS {
			bit := (row / blockHeight) * VIDEO_PATTERN_COLUMNS + column
			value := u8(VIDEO_PATTERN_LUMA_ZERO)
			if videoPatternBit(number, bit) {
				value = VIDEO_PATTERN_LUMA_ONE
			}
			start := column * blockWidth
			mem.set(&line[start], value, min(blockWidth, width - start))
		}
	}
	chromaGridWidth := min((gridWidth + 1) / 2, chromaWidth)
	for row in 0 ..< min((gridHeight + 1) / 2, chromaHeight) {
		mem.set(&picture.planes[1][row * chromaWidth], 128, chromaGridWidth)
		mem.set(&picture.planes[2][row * chromaWidth], 128, chromaGridWidth)
	}
}

// videoPatternReadFrameNumber reads the number back from a picture's luma plane (any size the
// pattern was scaled to): the average of each block's middle half, against mid grey, and the
// check bits must match.
videoPatternReadFrameNumber :: proc(
	luma: [^]u8,
	stride, width, height: int,
) -> (
	number: u32,
	ok: bool,
) {
	if luma == nil || width < VIDEO_PATTERN_COLUMNS * 2 || height < VIDEO_PATTERN_ROWS * 2 {
		return 0, false
	}
	blockWidth, blockHeight := videoPatternGrid(width, height)
	return videoPatternReadGrid(luma, stride, 0, 0, blockWidth, blockHeight)
}

// videoPatternReadGrid reads one grid of VIDEO_PATTERN_COLUMNS × VIDEO_PATTERN_ROWS blocks of
// blockWidth × blockHeight luma samples whose top-left corner is at (originX, originY): the
// average of each block's middle half, against mid grey, and the check bits must match. The
// caller keeps the grid inside the picture.
videoPatternReadGrid :: proc(
	luma: [^]u8,
	stride, originX, originY, blockWidth, blockHeight: int,
) -> (
	number: u32,
	ok: bool,
) {
	check: u16
	for bit in 0 ..< VIDEO_PATTERN_COLUMNS * VIDEO_PATTERN_ROWS {
		row := bit / VIDEO_PATTERN_COLUMNS
		column := bit % VIDEO_PATTERN_COLUMNS
		x0 := originX + column * blockWidth + blockWidth / 4
		y0 := originY + row * blockHeight + blockHeight / 4
		x1 := max(originX + column * blockWidth + blockWidth * 3 / 4, x0 + 1)
		y1 := max(originY + row * blockHeight + blockHeight * 3 / 4, y0 + 1)
		sum, count: int
		for y in y0 ..< y1 {
			for x in x0 ..< x1 {
				sum += int(luma[y * stride + x])
				count += 1
			}
		}
		one := sum > count * (VIDEO_PATTERN_LUMA_ONE + VIDEO_PATTERN_LUMA_ZERO) / 2
		if !one {
			continue
		}
		if bit < VIDEO_PATTERN_NUMBER_BITS {
			number |= 1 << uint(bit)
		} else {
			check |= 1 << uint(bit - VIDEO_PATTERN_NUMBER_BITS)
		}
	}
	return number, check == videoPatternCheck(number)
}

// videoPatternReadPicture reads the number from an owned picture.
videoPatternReadPicture :: proc(picture: ^VideoPicture) -> (number: u32, ok: bool) {
	return videoPatternReadFrameNumber(
		raw_data(picture.planes[0]),
		picture.strides[0],
		picture.width,
		picture.height,
	)
}

@(private = "file")
VideoPatternSource :: struct {
	picture:   VideoPicture,
	clock:     VideoSourceClock,
	next:      u64,
	allocator: mem.Allocator,
}

videoOpenPatternSource :: proc(
	width, height, fps: int,
	paced: bool,
	allocator := context.allocator,
) -> (
	source: VideoSource,
	ok: bool,
	errorText: string,
) {
	if width < vpx.MIN_SIZE || height < vpx.MIN_SIZE || fps < 1 || fps > VIDEO_SOURCE_MAX_FPS {
		return {}, false, "invalid pattern size or frame rate"
	}
	state := new(VideoPatternSource, allocator)
	state.allocator = allocator
	state.clock = {paced = paced, fps = fps}
	if !VideoPicture_resize(&state.picture, width, height, allocator) {
		free(state, allocator)
		return {}, false, "out of memory"
	}
	source = {
		data      = state,
		nextFrame = videoPatternNextFrame,
		close     = videoPatternClose,
		lastError = videoPatternLastError,
		width     = width,
		height    = height,
		fps       = fps,
	}
	return source, true, ""
}

@(private = "file")
videoPatternNextFrame :: proc(
	data: rawptr,
	frame: ^VideoSourceFrame,
	timeoutMS: int,
) -> VideoSourceResult {
	state := (^VideoPatternSource)(data)
	if !VideoSourceClock_wait(&state.clock, state.next, timeoutMS) {
		return .NoFrame
	}
	index := state.next
	state.next += 1
	videoPatternDraw(&state.picture, u32(index & u64(max(u32))))
	picture := &state.picture
	frame^ = {
		format    = .I420,
		width     = picture.width,
		height    = picture.height,
		planes    = {
			raw_data(picture.planes[0]),
			raw_data(picture.planes[1]),
			raw_data(picture.planes[2]),
		},
		strides   = picture.strides,
		timestamp = VideoSourceClock_timestamp(&state.clock, index),
		index     = index,
	}
	return .Frame
}

@(private = "file")
videoPatternClose :: proc(data: rawptr) {
	state := (^VideoPatternSource)(data)
	allocator := state.allocator
	VideoPicture_destroy(&state.picture)
	free(state, allocator)
}

@(private = "file")
videoPatternLastError :: proc(data: rawptr) -> string {
	return ""
}

// ── Raw I420 file ─────────────────────────────────────────────────

@(private = "file")
VideoFileSource :: struct {
	file:       ^os.File,
	frameCount: i64,
	picture:    VideoPicture,
	clock:      VideoSourceClock,
	next:       u64,
	errorText:  [128]u8,
	errorLen:   int,
	allocator:  mem.Allocator,
}

videoOpenFileSource :: proc(
	path: string,
	width, height, fps: int,
	paced: bool,
	allocator := context.allocator,
) -> (
	source: VideoSource,
	ok: bool,
	errorText: string,
) {
	if width < vpx.MIN_SIZE || height < vpx.MIN_SIZE || fps < 1 || fps > VIDEO_SOURCE_MAX_FPS {
		return {}, false, "invalid file frame size or frame rate"
	}
	file, openErr := os.open(path)
	if openErr != nil {
		return {}, false, "cannot open the video file"
	}
	size, sizeErr := os.file_size(file)
	frameSize := i64(videoI420Size(width, height))
	if sizeErr != nil || size < frameSize {
		os.close(file)
		return {}, false, "the video file holds no whole I420 frame of that size"
	}
	state := new(VideoFileSource, allocator)
	state.allocator = allocator
	state.file = file
	state.frameCount = size / frameSize
	state.clock = {paced = paced, fps = fps}
	if !VideoPicture_resize(&state.picture, width, height, allocator) {
		os.close(file)
		free(state, allocator)
		return {}, false, "out of memory"
	}
	source = {
		data      = state,
		nextFrame = videoFileNextFrame,
		close     = videoFileClose,
		lastError = videoFileLastError,
		width     = width,
		height    = height,
		fps       = fps,
	}
	return source, true, ""
}

@(private = "file")
videoFileNextFrame :: proc(
	data: rawptr,
	frame: ^VideoSourceFrame,
	timeoutMS: int,
) -> VideoSourceResult {
	state := (^VideoFileSource)(data)
	if !VideoSourceClock_wait(&state.clock, state.next, timeoutMS) {
		return .NoFrame
	}
	index := state.next
	picture := &state.picture
	frameSize := i64(videoI420Size(picture.width, picture.height))
	offset := (i64(index) % state.frameCount) * frameSize
	buffer := picture.buffer[:frameSize]
	read, err := os.read_at(state.file, buffer, offset)
	if err != nil || i64(read) != frameSize {
		text := "reading the video file failed"
		state.errorLen = copy(state.errorText[:], text)
		return .Error
	}
	state.next += 1
	frame^ = {
		format    = .I420,
		width     = picture.width,
		height    = picture.height,
		planes    = {
			raw_data(picture.planes[0]),
			raw_data(picture.planes[1]),
			raw_data(picture.planes[2]),
		},
		strides   = picture.strides,
		timestamp = VideoSourceClock_timestamp(&state.clock, index),
		index     = index,
	}
	return .Frame
}

@(private = "file")
videoFileClose :: proc(data: rawptr) {
	state := (^VideoFileSource)(data)
	allocator := state.allocator
	os.close(state.file)
	VideoPicture_destroy(&state.picture)
	free(state, allocator)
}

@(private = "file")
videoFileLastError :: proc(data: rawptr) -> string {
	state := (^VideoFileSource)(data)
	return string(state.errorText[:state.errorLen])
}

// videoFitSize is the largest even size within maxWidth × maxHeight with the source's aspect
// ratio (never larger than the source), at least vpx.MIN_SIZE on each side. A zero limit is no
// limit.
videoFitSize :: proc(sourceWidth, sourceHeight, maxWidth, maxHeight: int) -> (width, height: int) {
	width = sourceWidth
	height = sourceHeight
	if maxWidth > 0 && width > maxWidth {
		height = height * maxWidth / width
		width = maxWidth
	}
	if maxHeight > 0 && height > maxHeight {
		width = width * maxHeight / height
		height = maxHeight
	}
	width = max(width &~ 1, vpx.MIN_SIZE)
	height = max(height &~ 1, vpx.MIN_SIZE)
	return
}
