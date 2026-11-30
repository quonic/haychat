package client

// `client --video-capture-check`: a hidden diagnostic for video sources (#211), with no
// window, no server and no network. It lists the monitors (SDL's displays, and on Windows the
// DXGI outputs in SDL's order), opens a source spec (screen:dxgi:N, or any other spec
// videoParseSourceSpec takes), grabs frames from it on this thread and prints their size,
// format, frame rate and timings, with each frame converted to I420 by libhaychat-video when
// it loads (the capture thread's conversion), and can write the last frame as a BMP. See
// "Screen capture on Windows" in docs/video-manual-test.md.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:time"
import sdl "vendor:sdl3"
import "vpx"

VIDEO_CAPTURE_CHECK_FLAG :: "--video-capture-check"
VIDEO_CAPTURE_CHECK_DEFAULT_FRAMES :: 60
VIDEO_CAPTURE_CHECK_MAX_FRAMES :: 100_000
VIDEO_CAPTURE_CHECK_DEFAULT_SECONDS :: 30
VIDEO_CAPTURE_CHECK_USAGE ::
	"usage: client --video-capture-check [--list] [--source SPEC] [--frames N] [--seconds N]\n" +
	"                                    [--bmp PATH] [--sdl]\n" +
	"  --list         list the monitors (SDL's displays; on Windows also the DXGI outputs)\n" +
	"  --source SPEC  a video source spec, e.g. screen:dxgi:1@30 or pattern:640x360@30\n" +
	"  --frames N     how many frames to grab (default 60)\n" +
	"  --seconds N    give up after this long (default 30)\n" +
	"  --bmp PATH     write the last frame as a 32-bit BMP (BGRx, RGBx and I420 frames)\n" +
	"  --sdl          start SDL's video subsystem first, as the window does (screen:dxgi then\n" +
	"                 finds the display through SDL instead of Windows' own list)\n" +
	"Prints one line per frame and a JSON summary on stdout; exits 1 when the source fails."

videoCaptureCheckRequested :: proc(args: []string) -> bool {
	for arg in args {
		if arg == VIDEO_CAPTURE_CHECK_FLAG {
			return true
		}
	}
	return false
}

@(private = "file")
VideoCaptureCheckOptions :: struct {
	list:    bool,
	spec:    string,
	frames:  int,
	seconds: int,
	bmpPath: string,
	sdl:     bool,
}

@(private = "file")
videoCaptureCheckParse :: proc(args: []string) -> (options: VideoCaptureCheckOptions, ok: bool) {
	options = {
		frames  = VIDEO_CAPTURE_CHECK_DEFAULT_FRAMES,
		seconds = VIDEO_CAPTURE_CHECK_DEFAULT_SECONDS,
	}
	for index := 0; index < len(args); index += 1 {
		arg := args[index]
		switch arg {
		case VIDEO_CAPTURE_CHECK_FLAG:
			continue
		case "--list":
			options.list = true
			continue
		case "--sdl":
			options.sdl = true
			continue
		}
		if index + 1 >= len(args) {
			return options, false
		}
		value := args[index + 1]
		index += 1
		switch arg {
		case "--source":
			options.spec = value
		case "--bmp":
			options.bmpPath = value
		case "--frames":
			parsed, parsedOK := strconv.parse_int(value, 10)
			if !parsedOK || parsed < 1 || parsed > VIDEO_CAPTURE_CHECK_MAX_FRAMES {
				return options, false
			}
			options.frames = parsed
		case "--seconds":
			parsed, parsedOK := strconv.parse_int(value, 10)
			if !parsedOK || parsed < 1 || parsed > 3600 {
				return options, false
			}
			options.seconds = parsed
		case:
			return options, false
		}
	}
	return options, options.list || options.spec != ""
}

@(private = "file")
videoCaptureCheckListMonitors :: proc() {
	if monitors, ok := videoListScreenMonitors(); ok {
		defer videoScreenMonitorsDestroy(monitors)
		for monitor in monitors {
			fmt.printfln(
				"sdl-display %d %q %dx%d at %d,%d%s",
				monitor.index,
				monitor.name,
				monitor.bounds.width,
				monitor.bounds.height,
				monitor.bounds.x,
				monitor.bounds.y,
				monitor.primary ? " primary" : "",
			)
		}
	} else {
		fmt.println("sdl-display none (SDL's video subsystem is not running; pass --sdl)")
	}
	when ODIN_OS == .Windows {
		monitors, outputs := videoDXGIListDisplays()
		defer delete(monitors)
		defer delete(outputs)
		for monitor, index in monitors {
			fmt.printfln(
				"windows-monitor %d %s %dx%d at %d,%d%s handle %p",
				index,
				videoCaptureCheckDeviceName(monitor.deviceName),
				monitor.bounds.width,
				monitor.bounds.height,
				monitor.bounds.x,
				monitor.bounds.y,
				monitor.primary ? " primary" : "",
				monitor.handle,
			)
		}
		for output in outputs {
			fmt.printfln(
				"dxgi-output adapter %d output %d %s %dx%d at %d,%d handle %p",
				output.adapter,
				output.output,
				videoCaptureCheckDeviceName(output.deviceName),
				output.bounds.width,
				output.bounds.height,
				output.bounds.x,
				output.bounds.y,
				output.handle,
			)
		}
	}
}

@(private = "file")
videoCaptureCheckDeviceName :: proc(name: [32]u16) -> string {
	buffer := make([]u8, 32, context.temp_allocator)
	count := 0
	for character in name {
		if character == 0 {
			break
		}
		buffer[count] = character < 0x80 ? u8(character) : '?'
		count += 1
	}
	return string(buffer[:count])
}

videoCaptureCheckMain :: proc(args: []string) -> int {
	options, ok := videoCaptureCheckParse(args)
	if !ok {
		fmt.eprintln(VIDEO_CAPTURE_CHECK_USAGE)
		return 2
	}
	if options.sdl || options.list {
		if !sdl.Init({.VIDEO}) {
			fmt.eprintfln("[Warn] SDL video did not start: %s", sdl.GetError())
		}
	}
	defer sdl.Quit()
	if options.list {
		videoCaptureCheckListMonitors()
	}
	if options.spec == "" {
		return 0
	}
	spec, specOK := videoParseSourceSpec(options.spec)
	if !specOK {
		fmt.eprintfln("[Error] bad source spec: %s", options.spec)
		return 2
	}
	opened := time.tick_now()
	source, openOK, openError := videoOpenSource(spec, true)
	if !openOK {
		fmt.eprintfln("[Error] opening %s failed: %s", options.spec, openError)
		return 1
	}
	defer VideoSource_close(&source)
	fmt.printfln(
		"opened %s in %.1f ms: %dx%d at %d fps",
		options.spec,
		time.duration_milliseconds(time.tick_since(opened)),
		source.width,
		source.height,
		source.fps,
	)

	converting := vpx.load()
	if !converting {
		fmt.eprintfln("[Warn] no conversion timings: %s", vpx.loadError())
	}
	picture: VideoPicture
	defer VideoPicture_destroy(&picture)
	scratch: []u8
	defer delete(scratch)

	frames, noFrames: int
	firstAt, lastAt: time.Tick
	gapMin, gapMax, gapTotal: time.Duration
	waitMax, convertTotal, convertMax: time.Duration
	last: VideoSourceFrame
	result := VideoSourceResult.Frame
	deadline := time.tick_add(time.tick_now(), time.Duration(options.seconds) * time.Second)
	for frames < options.frames && time.tick_diff(time.tick_now(), deadline) > 0 {
		frame: VideoSourceFrame
		asked := time.tick_now()
		result = VideoSource_nextFrame(&source, &frame, 1000)
		got := time.tick_now()
		if result == .NoFrame {
			noFrames += 1
			continue
		}
		if result != .Frame {
			break
		}
		waitMax = max(waitMax, time.tick_diff(asked, got))
		if frames == 0 {
			firstAt = got
		} else {
			gap := time.tick_diff(lastAt, got)
			gapMin = frames == 1 ? gap : min(gapMin, gap)
			gapMax = max(gapMax, gap)
			gapTotal += gap
		}
		lastAt = got
		convertTime: time.Duration
		if converting && VideoPicture_resize(&picture, frame.width, frame.height) {
			needed := vpx.convertScratchSize(frame.width, frame.height)
			if len(scratch) < needed {
				delete(scratch)
				scratch = make([]u8, needed)
			}
			started := time.tick_now()
			image := vpx.SourceImage {
				format  = frame.format,
				width   = i32(frame.width),
				height  = i32(frame.height),
				planes  = frame.planes,
				strides = {i32(frame.strides[0]), i32(frame.strides[1]), i32(frame.strides[2])},
			}
			if vpx.convertToI420(image, VideoPicture_buffer(&picture), scratch) {
				convertTime = time.tick_since(started)
				convertTotal += convertTime
				convertMax = max(convertMax, convertTime)
			}
		}
		fmt.printfln(
			"frame %d %dx%d %v timestamp %d at %.1f ms convert %.2f ms",
			frame.index,
			frame.width,
			frame.height,
			frame.format,
			frame.timestamp,
			time.duration_milliseconds(time.tick_diff(firstAt, got)),
			time.duration_milliseconds(convertTime),
		)
		last = frame
		frames += 1
	}
	if result == .Error || result == .EndOfStream {
		fmt.eprintfln("[Error] the source ended (%v): %s", result, VideoSource_lastError(&source))
	}
	bmpWritten := false
	if options.bmpPath != "" && frames > 0 {
		bmpWritten = videoWriteFrameBMP(options.bmpPath, last)
		if !bmpWritten {
			fmt.eprintfln(
				"[Error] could not write %s from a %v frame",
				options.bmpPath,
				last.format,
			)
		}
	}
	fps, gapMean: f64
	if frames > 1 {
		gapMean = time.duration_milliseconds(gapTotal) / f64(frames - 1)
		fps = f64(frames - 1) / time.duration_seconds(time.tick_diff(firstAt, lastAt))
	}
	convertMean: f64
	if frames > 0 && converting {
		convertMean = time.duration_milliseconds(convertTotal) / f64(frames)
	}
	fmt.printf(
		`{{"result":"video-capture-check","source":%q,"frames":%d,"noFrame":%d,` +
		`"width":%d,"height":%d,"format":"%v","fps":%.2f,"gapMinMS":%.2f,"gapMeanMS":%.2f,` +
		`"gapMaxMS":%.2f,"waitMaxMS":%.2f,"convertMeanMS":%.2f,"convertMaxMS":%.2f,` +
		`"bmp":%v,"error":%q`,
		options.spec,
		frames,
		noFrames,
		last.width,
		last.height,
		last.format,
		fps,
		time.duration_milliseconds(gapMin),
		gapMean,
		time.duration_milliseconds(gapMax),
		time.duration_milliseconds(waitMax),
		convertMean,
		time.duration_milliseconds(convertMax),
		bmpWritten,
		VideoSource_lastError(&source),
	)
	when ODIN_OS == .Windows {
		if stats, isDXGI := videoDXGISourceStats(&source); isDXGI {
			copyMean: f64
			if stats.desktopUpdates > 0 {
				copyMean = f64(stats.copyTotalUS) / f64(stats.desktopUpdates) / 1000
			}
			fmt.printf(
				`,"dxgi":{{"adapter":%d,"output":%d,"duplicateOutput1":%v,"systemMemory":%v,` +
				`"rotation":"%v","acquired":%d,"desktopUpdates":%d,"pointerUpdates":%d,` +
				`"timeouts":%d,"delivered":%d,"repeated":%d,"accessLost":%d,"recreated":%d,` +
				`"copyMeanMS":%.2f,"copyMaxMS":%.2f}}`,
				stats.adapter,
				stats.output,
				stats.duplicateOutput1,
				stats.systemMemory,
				stats.rotation,
				stats.framesAcquired,
				stats.desktopUpdates,
				stats.pointerUpdates,
				stats.acquireTimeouts,
				stats.framesDelivered,
				stats.framesRepeated,
				stats.accessLost,
				stats.recreated,
				copyMean,
				f64(stats.copyMaxUS) / 1000,
			)
		}
	}
	fmt.println("}")
	if frames == 0 || result == .Error || result == .EndOfStream {
		return 1
	}
	return 0
}

// ── BMP ───────────────────────────────────────────────────────────

// videoEncodeFrameBMP writes a frame as a bottom-up 32-bit BMP (BI_RGB, BGRx), from BGRA,
// BGRx, RGBA, RGBx or I420 (BT.601 limited range); false for other formats.
videoEncodeFrameBMP :: proc(
	frame: VideoSourceFrame,
	allocator := context.allocator,
) -> (
	bytes: []u8,
	ok: bool,
) {
	#partial switch frame.format {
	case .BGRA, .BGRX, .RGBA, .RGBX, .I420:
	case:
		return nil, false
	}
	if frame.width <= 0 || frame.height <= 0 || frame.planes[0] == nil {
		return nil, false
	}
	HEADER_SIZE :: 54
	pixelBytes := frame.width * frame.height * 4
	bytes = make([]u8, HEADER_SIZE + pixelBytes, allocator)
	put16 :: proc(bytes: []u8, offset: int, value: int) {
		bytes[offset] = u8(value)
		bytes[offset + 1] = u8(value >> 8)
	}
	put32 :: proc(bytes: []u8, offset: int, value: int) {
		put16(bytes, offset, value & 0xffff)
		put16(bytes, offset + 2, (value >> 16) & 0xffff)
	}
	bytes[0], bytes[1] = 'B', 'M'
	put32(bytes, 2, len(bytes))
	put32(bytes, 10, HEADER_SIZE)
	put32(bytes, 14, 40)
	put32(bytes, 18, frame.width)
	put32(bytes, 22, frame.height)
	put16(bytes, 26, 1)
	put16(bytes, 28, 32)
	put32(bytes, 34, pixelBytes)
	for y in 0 ..< frame.height {
		out := bytes[HEADER_SIZE + (frame.height - 1 - y) * frame.width * 4:]
		for x in 0 ..< frame.width {
			pixel := out[x * 4:]
			#partial switch frame.format {
			case .BGRA, .BGRX:
				source := frame.planes[0][y * frame.strides[0] + x * 4:]
				pixel[0], pixel[1], pixel[2] = source[0], source[1], source[2]
			case .RGBA, .RGBX:
				source := frame.planes[0][y * frame.strides[0] + x * 4:]
				pixel[0], pixel[1], pixel[2] = source[2], source[1], source[0]
			case .I420:
				luma := f32(frame.planes[0][y * frame.strides[0] + x]) - 16
				u := f32(frame.planes[1][(y / 2) * frame.strides[1] + x / 2]) - 128
				v := f32(frame.planes[2][(y / 2) * frame.strides[2] + x / 2]) - 128
				pixel[0] = videoBMPChannel(1.164 * luma + 2.018 * u)
				pixel[1] = videoBMPChannel(1.164 * luma - 0.391 * u - 0.813 * v)
				pixel[2] = videoBMPChannel(1.164 * luma + 1.596 * v)
			}
			pixel[3] = 255
		}
	}
	return bytes, true
}

@(private = "file")
videoBMPChannel :: proc(value: f32) -> u8 {
	return u8(clamp(value + 0.5, 0, 255))
}

@(private = "file")
videoWriteFrameBMP :: proc(path: string, frame: VideoSourceFrame) -> bool {
	bytes, ok := videoEncodeFrameBMP(frame)
	if !ok {
		return false
	}
	defer delete(bytes)
	return os.write_entire_file_from_bytes(path, bytes) == nil
}
