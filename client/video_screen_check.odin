package client

// `client --screen-check`: a diagnostic for screen sources (#210), with no window and no
// server. It opens a screen spec (screen:portal shows the desktop's picker), grabs frames at
// the spec's rate, and prints what came: size, format, rate, size changes, repeats, the
// portal's restore token, and optionally pixels and one frame as a BMP. See
// docs/video-manual-test.md; dev/screencast-pipewire-check.sh runs it against a private
// PipeWire.

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

VIDEO_SCREEN_CHECK_FLAG :: "--screen-check"
VIDEO_SCREEN_CHECK_USAGE ::
	"usage: client --screen-check [SPEC] [--frames N] [--seconds S] [--bmp PATH]\n" +
	"                             [--probe X,Y]... [--bus ADDRESS] [--restore-token TOKEN]\n" +
	"                             [--persist]\n" +
	"                             [--monitors-only] [--no-cursor] [--list]\n" +
	"  SPEC             screen:portal[@FPS] or screen:x11[:INDEX][@FPS] (default: this\n" +
	"                   session's backend at 15 fps)\n" +
	"  --frames N       stop after N frames (default 30)\n" +
	"  --seconds S      give up after S seconds without the frames (default 30; the portal's\n" +
	"                   picker is not counted)\n" +
	"  --bmp PATH       write the last frame as a 24-bit BMP\n" +
	"  --probe X,Y      print the last frame's pixel at X,Y as RRGGBB (repeatable)\n" +
	"  --bus ADDRESS    the portal's D-Bus address (default: the session bus)\n" +
	"  --restore-token TOKEN  the portal's restore token from an earlier --persist run\n" +
	"  --persist        ask the portal to remember the choice and print the new token\n" +
	"  --monitors-only  offer monitors only in the portal's picker\n" +
	"  --no-cursor      X11: leave the cursor out\n" +
	"  --list           print the backend, its availability and SDL's displays, then exit\n" +
	"Prints a line per size change on stderr and a JSON summary on stdout. Exit status: 0 with\n" +
	"the frames, 2 cancelled, 3 the share ended early, 1 any other failure."

@(private = "file")
VIDEO_SCREEN_CHECK_MAX_PROBES :: 8

videoScreenCheckRequested :: proc(args: []string) -> bool {
	for arg in args {
		if arg == VIDEO_SCREEN_CHECK_FLAG {
			return true
		}
	}
	return false
}

@(private = "file")
VideoScreenCheckProbe :: struct {
	x:     int,
	y:     int,
	rgb:   u32,
	found: bool,
}

videoScreenCheckMain :: proc(args: []string) -> int {
	specText := ""
	frameTarget := 30
	seconds := 30
	bmpPath := ""
	list := false
	portal := VideoScreenPortalOptions{paced = true}
	x11 := VideoScreenX11Options{paced = true, drawCursor = true, display = -1}
	probes: [VIDEO_SCREEN_CHECK_MAX_PROBES]VideoScreenCheckProbe
	probeCount := 0
	for index := 0; index < len(args); index += 1 {
		arg := args[index]
		value := index + 1 < len(args) ? args[index + 1] : ""
		ok := true
		switch arg {
		case VIDEO_SCREEN_CHECK_FLAG:
			continue
		case "--help", "-h":
			fmt.println(VIDEO_SCREEN_CHECK_USAGE)
			return 0
		case "--persist":
			portal.persist = true
			continue
		case "--monitors-only":
			portal.monitorsOnly = true
			continue
		case "--no-cursor":
			x11.drawCursor = false
			continue
		case "--list":
			list = true
			continue
		case "--frames":
			frameTarget, ok = strconv.parse_int(value)
			ok = ok && frameTarget >= 1 && frameTarget <= 100_000
		case "--seconds":
			seconds, ok = strconv.parse_int(value)
			ok = ok && seconds >= 1 && seconds <= 3600
		case "--bmp":
			bmpPath = value
			ok = len(value) > 0
		case "--bus":
			portal.busAddress = value
		case "--restore-token":
			portal.restoreToken = value
		case "--probe":
			xText, comma, yText := strings.partition(value, ",")
			x, xOK := strconv.parse_int(xText)
			y, yOK := strconv.parse_int(yText)
			ok = comma != "" && xOK && yOK && x >= 0 && y >= 0
			ok = ok && probeCount < VIDEO_SCREEN_CHECK_MAX_PROBES
			if ok {
				probes[probeCount] = {x = x, y = y}
				probeCount += 1
			}
		case:
			if strings.has_prefix(arg, "screen:") && specText == "" {
				specText = arg
				continue
			}
			fmt.eprintfln("screen-check: unknown argument %q\n%s", arg, VIDEO_SCREEN_CHECK_USAGE)
			return 1
		}
		if !ok {
			fmt.eprintfln("screen-check: bad value for %s\n%s", arg, VIDEO_SCREEN_CHECK_USAGE)
			return 1
		}
		index += 1
	}

	if list {
		return videoScreenCheckList()
	}
	if specText == "" {
		switch videoScreenDefaultBackend() {
		case .Portal:
			specText = "screen:portal"
		case .X11:
			specText = "screen:x11"
		case .None:
			fmt.eprintln("screen-check: no Wayland or X11 session here; pass a SPEC")
			return 1
		}
	}
	spec, specOK := videoParseSourceSpec(specText)
	if !specOK || (spec.kind != .ScreenPortal && spec.kind != .ScreenX11) {
		fmt.eprintfln("screen-check: not a screen spec: %q", specText)
		return 1
	}

	result: VideoScreenOpenResult
	source: VideoSource
	opened: bool
	if spec.kind == .ScreenPortal {
		portal.fps = spec.fps
		fmt.eprintln("screen-check: asking the desktop's portal (choose a screen or window)")
		source, opened = videoOpenScreenPortal(portal, &result)
	} else {
		x11.fps = spec.fps
		x11.display = spec.display
		source, opened = videoOpenScreenX11(x11, &result)
	}
	if !opened {
		fmt.eprintfln("screen-check: %v: %s", result.status, VideoScreenOpenResult_error(&result))
		fmt.printfln(
			`{{"opened":false,"status":"%v","error":%q}}`,
			result.status,
			VideoScreenOpenResult_error(&result),
		)
		return result.status == .Cancelled ? 2 : 1
	}
	defer VideoSource_close(&source)
	fmt.eprintfln(
		"screen-check: opened %s: %dx%d at %d fps, %v, cursor %s",
		specText,
		source.width,
		source.height,
		source.fps,
		result.sourceType,
		result.cursorEmbedded ? "drawn in" : "not drawn",
	)

	frame: VideoSourceFrame
	frames := 0
	sizes: [dynamic]string
	defer {
		for size in sizes {
			delete(size)
		}
		delete(sizes)
	}
	lastWidth, lastHeight := 0, 0
	exitCode := 0
	endReason := ""
	started := time.tick_now()
	firstAt: time.Tick
	lastAt: time.Tick
	loop: for frames < frameTarget {
		if time.tick_since(started) > time.Duration(seconds) * time.Second {
			endReason = "timed out"
			exitCode = 1
			break
		}
		switch VideoSource_nextFrame(&source, &frame, 200) {
		case .Frame:
		case .NoFrame:
			continue
		case .EndOfStream:
			endReason = strings.clone(VideoSource_lastError(&source), context.temp_allocator)
			exitCode = 3
			break loop
		case .Error:
			endReason = strings.clone(VideoSource_lastError(&source), context.temp_allocator)
			exitCode = 1
			break loop
		}
		now := time.tick_now()
		if frames == 0 {
			firstAt = now
		}
		lastAt = now
		frames += 1
		if frame.width != lastWidth || frame.height != lastHeight {
			lastWidth, lastHeight = frame.width, frame.height
			append(&sizes, fmt.aprintf("%dx%d", frame.width, frame.height))
			fmt.eprintfln(
				"screen-check: frame %d: %dx%d %v (stride %d)",
				frames,
				frame.width,
				frame.height,
				frame.format,
				frame.strides[0],
			)
		}
	}
	if frames > 0 {
		for &probe in probes[:probeCount] {
			probe.rgb, probe.found = videoScreenCheckPixel(&frame, probe.x, probe.y)
		}
		if len(bmpPath) > 0 {
			if !videoScreenCheckWriteBMP(&frame, bmpPath) {
				fmt.eprintfln("screen-check: cannot write %s", bmpPath)
				exitCode = 1
			}
		}
	}
	stats, _ := videoScreenSourceStats(&source)
	elapsed := time.duration_seconds(time.tick_diff(firstAt, lastAt))
	rate := frames > 1 && elapsed > 0 ? f64(frames - 1) / elapsed : 0
	builder := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(
		&builder,
		`{{"opened":true,"spec":%q,"frames":%d,"repeated":%d,"captured":%d,"width":%d,` +
		`"height":%d,"format":"%v","fps":%.2f,"sourceType":"%v","cursor":%v,` +
		`"formatChanges":%d,"buffers":%d,"skipped":%d,"usesShm":%v,"restoreToken":%q,"sizes":[`,
		specText,
		frames,
		stats.repeated,
		stats.captured,
		frame.width,
		frame.height,
		frame.format,
		rate,
		result.sourceType,
		result.cursorEmbedded,
		stats.formatChanges,
		stats.buffers,
		stats.skipped,
		stats.usesShm,
		VideoScreenOpenResult_restoreToken(&result),
	)
	for size, index in sizes {
		fmt.sbprintf(&builder, `%s"%s"`, index > 0 ? "," : "", size)
	}
	strings.write_string(&builder, `],"probes":[`)
	for probe, index in probes[:probeCount] {
		rgb := probe.found ? fmt.tprintf(`"%06x"`, probe.rgb) : "null"
		fmt.sbprintf(
			&builder,
			`%s{{"x":%d,"y":%d,"rgb":%s}}`,
			index > 0 ? "," : "",
			probe.x,
			probe.y,
			rgb,
		)
	}
	fmt.sbprintf(&builder, `],"ended":%q}}`, endReason)
	fmt.println(strings.to_string(builder))
	if len(endReason) > 0 {
		fmt.eprintfln("screen-check: %s after %d frames", endReason, frames)
	}
	return exitCode
}

@(private = "file")
videoScreenCheckList :: proc() -> int {
	backend := videoScreenDefaultBackend()
	portalOK, portalReason := videoScreenPortalAvailable()
	x11OK, x11Reason := videoScreenX11Available()
	fmt.printfln(`{{"backend":"%v","portal":%v,"portalReason":%q,"x11":%v,"x11Reason":%q}}`,
		backend, portalOK, portalReason, x11OK, x11Reason)
	monitors, driver, listed := videoScreenMonitors(context.temp_allocator)
	if !listed {
		fmt.eprintln("screen-check: SDL lists no displays")
		return 0
	}
	fmt.printfln(`{{"sdlVideoDriver":%q}}`, driver)
	for &monitor in monitors {
		fmt.printfln(
			`{{"index":%d,"name":%q,"x":%d,"y":%d,"width":%d,"height":%d,"primary":%v}}`,
			monitor.index,
			VideoScreenMonitor_name(&monitor),
			monitor.x,
			monitor.y,
			monitor.width,
			monitor.height,
			monitor.primary,
		)
	}
	return 0
}

// The pixel at x, y of a packed or NV12 frame as 0xRRGGBB (NV12: luma as grey).
@(private = "file")
videoScreenCheckPixel :: proc(frame: ^VideoSourceFrame, x, y: int) -> (u32, bool) {
	if x >= frame.width || y >= frame.height || frame.planes[0] == nil {
		return 0, false
	}
	#partial switch frame.format {
	case .BGRA, .BGRX:
		pixel := frame.planes[0][y * frame.strides[0] + x * 4:]
		return u32(pixel[2]) << 16 | u32(pixel[1]) << 8 | u32(pixel[0]), true
	case .RGBA, .RGBX:
		pixel := frame.planes[0][y * frame.strides[0] + x * 4:]
		return u32(pixel[0]) << 16 | u32(pixel[1]) << 8 | u32(pixel[2]), true
	case .NV12, .I420:
		luma := u32(frame.planes[0][y * frame.strides[0] + x])
		return luma << 16 | luma << 8 | luma, true
	}
	return 0, false
}

// Writes the frame as a bottom-up 24-bit BMP.
@(private = "file")
videoScreenCheckWriteBMP :: proc(frame: ^VideoSourceFrame, path: string) -> bool {
	rowBytes := (frame.width * 3 + 3) &~ 3
	imageSize := rowBytes * frame.height
	data := make([]u8, 54 + imageSize)
	defer delete(data)
	putU32 :: proc(buffer: []u8, offset: int, value: u32) {
		buffer[offset] = u8(value)
		buffer[offset + 1] = u8(value >> 8)
		buffer[offset + 2] = u8(value >> 16)
		buffer[offset + 3] = u8(value >> 24)
	}
	data[0] = 'B'
	data[1] = 'M'
	putU32(data, 2, u32(len(data)))
	putU32(data, 10, 54)
	putU32(data, 14, 40)
	putU32(data, 18, u32(frame.width))
	putU32(data, 22, u32(frame.height))
	data[26] = 1
	data[28] = 24
	putU32(data, 34, u32(imageSize))
	for y in 0 ..< frame.height {
		row := data[54 + (frame.height - 1 - y) * rowBytes:]
		for x in 0 ..< frame.width {
			rgb, _ := videoScreenCheckPixel(frame, x, y)
			row[x * 3] = u8(rgb)
			row[x * 3 + 1] = u8(rgb >> 8)
			row[x * 3 + 2] = u8(rgb >> 16)
		}
	}
	return os.write_entire_file(path, data) == nil
}
