package client

// `client --camera-probe` (#209): a diagnostic for agents and manual tests that lists the
// cameras SDL sees with their modes and, with --open, opens a camera spec through the same
// source the engine uses, grabs frames and prints each frame's format, size and time as JSON
// lines on stdout, optionally writing one frame as a BMP. No window, no network, no profile:
// it never reads or writes config.json. See docs/video-manual-test.md.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import "vpx"
import SDL "vendor:sdl3"

CAMERA_PROBE_FLAG :: "--camera-probe"
CAMERA_PROBE_DEFAULT_FRAMES :: 30
CAMERA_PROBE_MAX_FRAMES :: 100_000
CAMERA_PROBE_DEFAULT_TIMEOUT_MS :: 15_000

CAMERA_PROBE_USAGE ::
	"usage: client --camera-probe [--open [SPEC]] [--frames N] [--resolution 360p|480p|720p]\n" +
	"                             [--fps 15|30] [--bmp PATH] [--timeout-ms MS]\n" +
	"  (no --open)      list the cameras and their modes, marking the one the source picks\n" +
	"  --open [SPEC]    open camera[:NAME] (default: camera) and grab frames\n" +
	"  --frames N       frames to grab (default 30)\n" +
	"  --resolution R   the wanted size, as video_camera_resolution (default 720p)\n" +
	"  --fps N          the wanted rate, as video_camera_fps (default 30)\n" +
	"  --bmp PATH       write the last frame as a 24-bit BMP (needs libhaychat-video)\n" +
	"  --timeout-ms MS  give up after this long without all the frames (default 15000)\n" +
	"  SDL_CAMERA_DRIVER picks the driver (v4l2, pipewire, mediafoundation).\n" +
	"  Exit status: 0 done, 1 failed (an \"error\" line says why), 2 usage."

cameraProbeRequested :: proc(args: []string) -> bool {
	for arg in args {
		if arg == CAMERA_PROBE_FLAG {
			return true
		}
	}
	return false
}

CameraProbeOptions :: struct {
	open:       bool,
	spec:       string,
	frames:     int,
	resolution: VideoCameraResolution,
	fps:        int,
	bmpPath:    string,
	timeoutMS:  int,
}

cameraProbeParse :: proc(args: []string) -> (options: CameraProbeOptions, ok: bool) {
	options = {
		spec       = VIDEO_CAMERA_SPEC_KIND,
		frames     = CAMERA_PROBE_DEFAULT_FRAMES,
		resolution = VIDEO_CAMERA_DEFAULT_RESOLUTION,
		fps        = VIDEO_CAMERA_DEFAULT_FPS,
		timeoutMS  = CAMERA_PROBE_DEFAULT_TIMEOUT_MS,
	}
	for index := 0; index < len(args); index += 1 {
		arg := args[index]
		hasValue := index + 1 < len(args) && !strings.has_prefix(args[index + 1], "--")
		value := hasValue ? args[index + 1] : ""
		switch arg {
		case CAMERA_PROBE_FLAG:
		case "--open":
			options.open = true
			if hasValue {
				options.spec = value
				index += 1
			}
		case "--frames":
			frames, parsed := strconv.parse_int(value, 10)
			if !hasValue || !parsed || frames < 1 || frames > CAMERA_PROBE_MAX_FRAMES {
				return {}, false
			}
			options.frames = frames
			index += 1
		case "--resolution":
			resolution, known := videoCameraResolutionFromConfigValue(value)
			if !known {
				return {}, false
			}
			options.resolution = resolution
			index += 1
		case "--fps":
			fps, parsed := strconv.parse_int(value, 10)
			if !parsed || (fps != VIDEO_CAMERA_FPS_LOW && fps != VIDEO_CAMERA_DEFAULT_FPS) {
				return {}, false
			}
			options.fps = fps
			index += 1
		case "--bmp":
			if !hasValue {
				return {}, false
			}
			options.bmpPath = value
			index += 1
		case "--timeout-ms":
			timeoutMS, parsed := strconv.parse_int(value, 10)
			if !parsed || timeoutMS < 1 {
				return {}, false
			}
			options.timeoutMS = timeoutMS
			index += 1
		case:
			return {}, false
		}
	}
	return options, true
}

@(private = "file")
cameraProbeLine :: proc(value: any) {
	data, err := json.marshal(value, allocator = context.temp_allocator)
	if err != nil {
		return
	}
	fmt.println(string(data))
}

@(private = "file")
cameraProbeError :: proc(message: string) -> int {
	cameraProbeLine(struct {
			event:   string,
			message: string,
		}{"error", message})
	return 1
}

@(private = "file")
cameraProbePositionName :: proc(position: VideoCameraPosition) -> string {
	switch position {
	case .Unknown:
		return "unknown"
	case .FrontFacing:
		return "front"
	case .BackFacing:
		return "back"
	}
	return "unknown"
}

cameraProbeMain :: proc(args: []string) -> int {
	options, ok := cameraProbeParse(args)
	if !ok {
		fmt.eprintln(CAMERA_PROBE_USAGE)
		return 2
	}
	_ = SDL.SetAppMetadata("HayChat", nil, "chat.haychat.client")
	started, startError := videoCameraInit()
	if !started {
		return cameraProbeError(startError)
	}
	defer videoCameraShutdown()
	// The drivers list their cameras before SDL_InitSubSystem returns.
	_ = videoCameraPumpEvents()
	cameraProbeLine(struct {
			event:  string,
			driver: string,
		}{"driver", videoCameraDriver()})

	size := VIDEO_CAMERA_RESOLUTION_SIZES[options.resolution]
	devices, listed, listError := videoCameraListDevices(context.temp_allocator)
	if !listed {
		return cameraProbeError(listError)
	}
	for device in devices {
		cameraProbeLine(struct {
				event:    string,
				id:       u32,
				name:     string,
				position: string,
			}{"camera", u32(device.id), device.name, cameraProbePositionName(device.position)})
		formats := videoCameraListFormats(device.id, context.temp_allocator)
		choice, chosen := videoCameraChooseFormat(formats, size[0], size[1], options.fps)
		for format, index in formats {
			cameraProbeLine(struct {
					event:  string,
					camera: u32,
					format: string,
					width:  int,
					height: int,
					fps:    string,
					usable: bool,
					chosen: bool,
				}{
					"format",
					u32(device.id),
					videoCameraFormatName(format.pixelFormat),
					format.width,
					format.height,
					fmt.tprintf("%d/%d", format.fpsNumerator, format.fpsDenominator),
					videoCameraFormatClass(format.pixelFormat) != .Unusable,
					chosen && choice.index == index,
				})
		}
	}
	if !options.open {
		return 0
	}
	return cameraProbeOpen(options)
}

@(private = "file")
cameraProbeOpen :: proc(options: CameraProbeOptions) -> int {
	spec, parsed := videoParseSourceSpec(options.spec)
	if !parsed || spec.kind != .Camera {
		return cameraProbeError(fmt.tprintf("not a camera spec: %q", options.spec))
	}
	settings := VideoCameraSettings {
		device     = spec.device,
		resolution = options.resolution,
		fps        = options.fps,
	}
	spec = videoCameraSettingsSourceSpec(settings)
	source, opened, openError := videoOpenSource(spec, true)
	if !opened {
		return cameraProbeError(openError)
	}
	defer VideoSource_close(&source)
	cameraProbeLine(struct {
			event:  string,
			width:  int,
			height: int,
			fps:    int,
		}{"opened", source.width, source.height, source.fps})

	picture: VideoPicture
	defer VideoPicture_destroy(&picture)
	scratch: []u8
	defer delete(scratch)
	if options.bmpPath != "" && !vpx.load() {
		return cameraProbeError(fmt.tprintf("--bmp needs the video library: %s", vpx.loadError()))
	}

	openedAt := time.tick_now()
	lastStatus := VideoCameraStatus.Opening
	frames: int
	firstTimestamp, lastTimestamp: i64
	firstFrameMS: f64
	for frames < options.frames {
		elapsed := time.duration_milliseconds(time.tick_since(openedAt))
		if elapsed >= f64(options.timeoutMS) {
			return cameraProbeError(
				fmt.tprintf("timed out after %d of %d frames", frames, options.frames),
			)
		}
		_ = videoCameraPumpEvents()
		frame: VideoSourceFrame
		result := VideoSource_nextFrame(&source, &frame, 100)
		if status, isCamera := videoCameraSourceStatus(&source); isCamera && status != lastStatus {
			lastStatus = status
			cameraProbeLine(struct {
					event:  string,
					status: string,
					reason: string,
				}{"status", fmt.tprintf("%v", status), videoCameraStatusText(status)})
		}
		switch result {
		case .NoFrame:
			continue
		case .EndOfStream:
			return cameraProbeError("the camera ended")
		case .Error:
			return cameraProbeError(VideoSource_lastError(&source))
		case .Frame:
		}
		if frames == 0 {
			firstTimestamp = frame.timestamp
			firstFrameMS = time.duration_milliseconds(time.tick_since(openedAt))
		}
		lastTimestamp = frame.timestamp
		frames += 1
		cameraProbeLine(struct {
				event:     string,
				index:     u64,
				timestamp: i64,
				format:    string,
				width:     int,
				height:    int,
				stride:    int,
			}{
				"frame",
				frame.index,
				frame.timestamp,
				fmt.tprintf("%v", frame.format),
				frame.width,
				frame.height,
				frame.strides[0],
			})
		if options.bmpPath != "" && frames == options.frames {
			if errorText := cameraProbeConvert(&frame, &picture, &scratch); errorText != "" {
				return cameraProbeError(errorText)
			}
		}
	}
	measuredFPS := 0.0
	if frames > 1 && lastTimestamp > firstTimestamp {
		measuredFPS = f64(frames - 1) * 90_000 / f64(lastTimestamp - firstTimestamp)
	}
	cameraProbeLine(struct {
			event:        string,
			frames:       int,
			skipped:      u64,
			firstFrameMS: f64,
			measuredFPS:  f64,
		}{"summary", frames, videoCameraSourceSkipped(&source), firstFrameMS, measuredFPS})
	if options.bmpPath != "" {
		if !videoWriteI420BMP(options.bmpPath, &picture) {
			return cameraProbeError(fmt.tprintf("cannot write %s", options.bmpPath))
		}
		cameraProbeLine(struct {
				event:  string,
				path:   string,
				width:  int,
				height: int,
			}{"bmp", options.bmpPath, picture.width, picture.height})
	}
	return 0
}

// Converts a borrowed frame to I420 at its own size, the way the capture thread does.
@(private = "file")
cameraProbeConvert :: proc(
	frame: ^VideoSourceFrame,
	picture: ^VideoPicture,
	scratch: ^[]u8,
) -> string {
	width := max(frame.width &~ 1, vpx.MIN_SIZE)
	height := max(frame.height &~ 1, vpx.MIN_SIZE)
	if !VideoPicture_resize(picture, width, height) {
		return "out of memory"
	}
	needed := vpx.convertScratchSize(frame.width, frame.height)
	if len(scratch^) < needed {
		delete(scratch^)
		scratch^ = make([]u8, needed)
	}
	source := vpx.SourceImage {
		format  = frame.format,
		width   = i32(frame.width),
		height  = i32(frame.height),
		planes  = frame.planes,
		strides = {i32(frame.strides[0]), i32(frame.strides[1]), i32(frame.strides[2])},
	}
	if !vpx.convertToI420(source, VideoPicture_buffer(picture), scratch^) {
		return "converting the frame to I420 failed"
	}
	return ""
}

// videoI420ToBMP encodes an I420 picture (BT.601 limited range) as a bottom-up 24-bit BMP.
videoI420ToBMP :: proc(picture: ^VideoPicture, allocator := context.allocator) -> []u8 {
	width := picture.width
	height := picture.height
	rowSize := (width * 3 + 3) &~ 3
	HEADER_SIZE :: 54
	data := make([]u8, HEADER_SIZE + rowSize * height, allocator)
	putU16 :: proc(data: []u8, offset: int, value: int) {
		data[offset] = u8(value)
		data[offset + 1] = u8(value >> 8)
	}
	putU32 :: proc(data: []u8, offset: int, value: int) {
		putU16(data, offset, value & 0xffff)
		putU16(data, offset + 2, (value >> 16) & 0xffff)
	}
	data[0] = 'B'
	data[1] = 'M'
	putU32(data, 2, len(data))
	putU32(data, 10, HEADER_SIZE)
	putU32(data, 14, 40)
	putU32(data, 18, width)
	putU32(data, 22, height)
	putU16(data, 26, 1)
	putU16(data, 28, 24)
	putU32(data, 34, rowSize * height)
	chromaStride := picture.strides[1]
	for y in 0 ..< height {
		row := data[HEADER_SIZE + (height - 1 - y) * rowSize:]
		for x in 0 ..< width {
			luma := (int(picture.planes[0][y * picture.strides[0] + x]) - 16) * 298
			chroma := (y / 2) * chromaStride + x / 2
			u := int(picture.planes[1][chroma]) - 128
			v := int(picture.planes[2][chroma]) - 128
			row[x * 3 + 0] = u8(clamp((luma + 516 * u + 128) >> 8, 0, 255))
			row[x * 3 + 1] = u8(clamp((luma - 100 * u - 208 * v + 128) >> 8, 0, 255))
			row[x * 3 + 2] = u8(clamp((luma + 409 * v + 128) >> 8, 0, 255))
		}
	}
	return data
}

videoWriteI420BMP :: proc(path: string, picture: ^VideoPicture) -> bool {
	if picture.width <= 0 || picture.height <= 0 {
		return false
	}
	data := videoI420ToBMP(picture)
	defer delete(data)
	return os.write_entire_file_from_bytes(path, data) == nil
}
