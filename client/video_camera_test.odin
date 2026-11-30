package client

// Camera source tests (#209). None of them starts SDL's camera subsystem or opens a device:
// the format choice and the surface layout are pure, and the source runs over a fake backend.

import "core:fmt"
import "core:log"
import "core:os"
import "core:testing"
import "core:time"
import "vpx"
import SDL "vendor:sdl3"

@(private = "file")
cameraFormat :: proc(
	format: SDL.PixelFormat,
	width, height: int,
	fps: int,
	denominator := 1,
) -> VideoCameraFormat {
	return {
		pixelFormat = format,
		width = width,
		height = height,
		fpsNumerator = fps * denominator,
		fpsDenominator = denominator,
	}
}

@(private = "file")
expectChoice :: proc(
	formats: []VideoCameraFormat,
	wantWidth, wantHeight, wantFPS: int,
	expected: int,
	message: string,
	loc := #caller_location,
) {
	choice, ok := videoCameraChooseFormat(formats, wantWidth, wantHeight, wantFPS)
	assert(
		ok && choice.index == expected,
		fmt.tprintf("%s: expected format %d, got %d (ok %v)", message, expected, choice.index,
			ok),
		loc,
	)
}

@(test)
testVideoCameraChooseFormatSkipsMJPGAndFitsSizeAndRate :: proc(t: ^testing.T) {
	onlyMJPG := [?]VideoCameraFormat {
		cameraFormat(.MJPG, 1280, 720, 30),
		cameraFormat(.MJPG, 640, 480, 30),
	}
	_, ok := videoCameraChooseFormat(onlyMJPG[:], 1280, 720, 30)
	assert(!ok, "expected a camera with only MJPG to have no usable format")
	_, ok = videoCameraChooseFormat(nil, 1280, 720, 30)
	assert(!ok, "expected an empty list to have no usable format")
	unusable := [?]VideoCameraFormat {
		cameraFormat(.P010, 1280, 720, 30),
		cameraFormat(.UNKNOWN, 1280, 720, 30),
		cameraFormat(.NV12, 8, 8, 30),
	}
	_, ok = videoCameraChooseFormat(unusable[:], 1280, 720, 30)
	assert(!ok, "expected P010, an unknown format and an 8x8 mode to be skipped")

	// A typical USB webcam: MJPG up to 1080p30, YUY2 at full rate only up to 640x480.
	webcam := [?]VideoCameraFormat {
		cameraFormat(.MJPG, 1920, 1080, 30),
		cameraFormat(.MJPG, 1280, 720, 30),
		cameraFormat(.YUY2, 1920, 1080, 5),
		cameraFormat(.YUY2, 1280, 720, 10),
		cameraFormat(.YUY2, 640, 480, 30),
		cameraFormat(.YUY2, 640, 360, 30),
		cameraFormat(.YUY2, 320, 240, 30),
	}
	expectChoice(webcam[:], 1280, 720, 30, 4, "720p30 on a USB2 webcam takes 640x480 at 30")
	// Two thirds of 15 is 10: 1280x720@10 reaches a 15 fps want.
	expectChoice(webcam[:], 1280, 720, 15, 3, "720p15 takes 1280x720@10")
	expectChoice(webcam[:], 854, 480, 30, 4, "480p takes 640x480")
	expectChoice(webcam[:], 640, 360, 30, 5, "360p takes 640x360")
	// At 10 fps wanted (not a setting, but the rule): 1280x720@10 reaches it and fits.
	expectChoice(webcam[:], 1280, 720, 10, 3, "a 10 fps want takes 1280x720@10")

	sizes := [?]VideoCameraFormat {
		cameraFormat(.NV12, 1920, 1080, 30),
		cameraFormat(.NV12, 1280, 720, 30),
		cameraFormat(.NV12, 640, 360, 30),
	}
	expectChoice(sizes[:], 1280, 720, 30, 1, "the exact size")
	expectChoice(sizes[:], 854, 480, 30, 2, "the largest size within 480p")
	expectChoice(sizes[:], 320, 180, 30, 2, "the smallest size above a want below every mode")

	tooLarge := [?]VideoCameraFormat {
		cameraFormat(.NV12, 3840, 2160, 30),
		cameraFormat(.NV12, 1920, 1080, 30),
		cameraFormat(.NV12, 1920, 1080, 5),
	}
	expectChoice(tooLarge[:], 1280, 720, 30, 1, "the smallest oversize mode at full rate")
	tooSlow := [?]VideoCameraFormat {
		cameraFormat(.YUY2, 320, 240, 5),
		cameraFormat(.YUY2, 640, 360, 5),
		cameraFormat(.YUY2, 640, 360, 7),
	}
	expectChoice(tooSlow[:], 1280, 720, 30, 2, "the largest fitting mode, then the higher rate")

	rates := [?]VideoCameraFormat {
		cameraFormat(.NV12, 1280, 720, 60),
		cameraFormat(.NV12, 1280, 720, 30),
		cameraFormat(.NV12, 1280, 720, 15),
	}
	expectChoice(rates[:], 1280, 720, 30, 1, "30 over 60 when 30 is wanted")
	expectChoice(rates[:], 1280, 720, 15, 2, "15 over 30 and 60 when 15 is wanted")
	expectChoice(rates[:1], 1280, 720, 30, 0, "60 fps when it is all there is")
	ntsc := [?]VideoCameraFormat {
		{pixelFormat = .NV12, width = 1280, height = 720, fpsNumerator = 30000,
			fpsDenominator = 1001},
		cameraFormat(.NV12, 640, 360, 30),
	}
	expectChoice(ntsc[:], 1280, 720, 30, 0, "29.97 fps reaches the 30 fps floor")
	unknownRate := [?]VideoCameraFormat {
		{pixelFormat = .NV12, width = 1280, height = 720},
		cameraFormat(.NV12, 640, 360, 30),
	}
	expectChoice(unknownRate[:], 1280, 720, 30, 0, "an unknown rate counts as the wanted one")

	formats := [?]VideoCameraFormat {
		cameraFormat(.UYVY, 1280, 720, 30),
		cameraFormat(.BGRX32, 1280, 720, 30),
		cameraFormat(.YV12, 1280, 720, 30),
		cameraFormat(.IYUV, 1280, 720, 30),
		cameraFormat(.YUY2, 1280, 720, 30),
		cameraFormat(.NV12, 1280, 720, 30),
	}
	expectChoice(formats[:], 1280, 720, 30, 5, "NV12 first at the same mode")
	expectChoice(formats[:5], 1280, 720, 30, 4, "then YUY2")
	expectChoice(formats[:4], 1280, 720, 30, 3, "then I420")
	expectChoice(formats[:3], 1280, 720, 30, 2, "then YV12")
	expectChoice(formats[:2], 1280, 720, 30, 1, "then RGB")
	choice, converted := videoCameraChooseFormat(formats[:1], 1280, 720, 30)
	assert(
		converted && choice.class == .Converted && choice.outputFormat == .NV12,
		fmt.tprintf("expected UYVY to open converted to NV12, got %v", choice),
	)
	direct, _ := videoCameraChooseFormat(formats[:], 1280, 720, 30)
	assert(direct.outputFormat == .NV12 && direct.class == .YUV, "expected NV12 as it is")
	// A better mode wins over a cheaper format.
	mixed := [?]VideoCameraFormat {
		cameraFormat(.NV12, 640, 360, 30),
		cameraFormat(.UYVY, 1280, 720, 30),
	}
	expectChoice(mixed[:], 1280, 720, 30, 1, "a fitting larger mode SDL converts")
	_ = t
}

@(test)
testVideoCameraFormatClassesAndNames :: proc(t: ^testing.T) {
	engine := [?]struct {
		sdl:    SDL.PixelFormat,
		engine: vpx.PixelFormat,
		name:   string,
	} {
		{.NV12, .NV12, "NV12"},
		{.YUY2, .YUY2, "YUY2"},
		{.IYUV, .I420, "I420"},
		{.YV12, .I420, "YV12"},
		{.BGRA32, .BGRA, "BGRA"},
		{.RGBA32, .RGBA, "RGBA"},
		{.BGRX32, .BGRX, "BGRX"},
		{.RGBX32, .RGBX, "RGBX"},
	}
	for entry in engine {
		format, ok := videoCameraEngineFormat(entry.sdl)
		assert(ok && format == entry.engine, fmt.tprintf("expected %s as %v", entry.name,
			entry.engine))
		assert(videoCameraFormatName(entry.sdl) == entry.name, fmt.tprintf("expected %s",
			entry.name))
		assert(videoCameraFormatClass(entry.sdl) != .Unusable, fmt.tprintf("expected %s usable",
			entry.name))
	}
	for format in ([?]SDL.PixelFormat{.MJPG, .UYVY, .NV21, .RGB24, .P010}) {
		_, ok := videoCameraEngineFormat(format)
		assert(!ok, fmt.tprintf("expected %v not to reach the engine as it is", format))
	}
	assert(videoCameraFormatClass(.MJPG) == .Unusable, "expected MJPG unusable")
	assert(videoCameraFormatClass(.P010) == .Unusable, "expected P010 unusable")
	assert(videoCameraFormatClass(.RGB24) == .Converted, "expected RGB24 converted by SDL")
	assert(videoCameraFormatClass(.NV21) == .Converted, "expected NV21 converted by SDL")
	assert(videoCameraFormatName(.MJPG) == "MJPG", "expected MJPG's name")
	_ = t
}

@(test)
testVideoCameraPickDevice :: proc(t: ^testing.T) {
	devices := [?]VideoCameraDevice {
		{id = 4, name = "Rear", position = .BackFacing},
		{id = 5, name = "USB Camera", position = .Unknown},
		{id = 6, name = "Integrated Camera", position = .FrontFacing},
		{id = 7, name = "usb camera", position = .Unknown},
	}
	assert(videoCameraPickDevice(nil, "") == -1, "expected no camera without devices")
	assert(videoCameraPickDevice(devices[:], "") == 2, "expected the front-facing default")
	assert(videoCameraPickDevice(devices[:2], "") == 0, "expected the first without a front one")
	assert(videoCameraPickDevice(devices[:], "usb camera") == 3, "expected the exact name first")
	assert(videoCameraPickDevice(devices[:], "USB CAMERA") == 1, "expected a match in any case")
	assert(videoCameraPickDevice(devices[:], "Webcam") == -1, "expected no match for Webcam")
	_ = t
}

@(test)
testVideoCameraClockMapsToNinetyKilohertz :: proc(t: ^testing.T) {
	clock: VideoCameraClock
	base := u64(5_000_000_000)
	assert(VideoCameraClock_timestamp(&clock, base, base) == 0, "expected the first frame at 0")
	second := VideoCameraClock_timestamp(&clock, base + 33_333_333, base)
	assert(second == 2999, fmt.tprintf("expected 1/30 s as 2999 ticks, got %d", second))
	third := VideoCameraClock_timestamp(&clock, base + 1_000_000_000, base)
	assert(third == 90_000, fmt.tprintf("expected 1 s as 90000 ticks, got %d", third))
	// A repeated or older time: the current time instead, and never backwards.
	repeated := VideoCameraClock_timestamp(&clock, base + 1_000_000_000, base + 1_500_000_000)
	assert(repeated == 135_000, fmt.tprintf("expected the current time, got %d", repeated))
	stale := VideoCameraClock_timestamp(&clock, base, base)
	assert(stale == 135_001, fmt.tprintf("expected one tick on, got %d", stale))
	missing := VideoCameraClock_timestamp(&clock, 0, base + 2_000_000_000)
	assert(missing == 180_000, fmt.tprintf("expected the current time for 0, got %d", missing))
	hours := VideoCameraClock_timestamp(&clock, base + 3 * 3600 * 1_000_000_000, 0)
	assert(hours == 3 * 3600 * 90_000, fmt.tprintf("expected three hours, got %d", hours))
	_ = t
}

@(test)
testVideoCameraSurfaceFrameLayouts :: proc(t: ^testing.T) {
	pixels: [64 * 48 * 2]u8
	base := raw_data(pixels[:])
	frame: VideoSourceFrame
	surface := SDL.Surface {
		format = .NV12,
		w      = 60,
		h      = 46,
		pitch  = 64,
		pixels = base,
	}
	assert(videoCameraSurfaceFrame(&surface, &frame), "expected NV12")
	assert(
		frame.format == .NV12 && frame.width == 60 && frame.height == 46 &&
		frame.planes[0] == base && frame.planes[1] == base[64 * 46:] &&
		frame.strides == {64, 64, 0},
		fmt.tprintf("expected NV12's chroma after the luma, got %v", frame),
	)
	surface.format = .IYUV
	surface.pitch = 61
	surface.h = 45
	assert(videoCameraSurfaceFrame(&surface, &frame), "expected I420")
	assert(
		frame.format == .I420 && frame.planes[1] == base[61 * 45:] &&
		frame.planes[2] == base[61 * 45 + 31 * 23:] && frame.strides == {61, 31, 31},
		fmt.tprintf("expected I420's planes at SDL's offsets, got %v", frame),
	)
	surface.format = .YV12
	assert(videoCameraSurfaceFrame(&surface, &frame), "expected YV12")
	assert(
		frame.format == .I420 && frame.planes[2] == base[61 * 45:] &&
		frame.planes[1] == base[61 * 45 + 31 * 23:],
		"expected YV12's V plane first, swapped into I420's order",
	)
	surface.format = .YUY2
	surface.pitch = 128
	assert(videoCameraSurfaceFrame(&surface, &frame), "expected YUY2")
	assert(
		frame.format == .YUY2 && frame.planes[1] == nil && frame.strides == {128, 0, 0},
		"expected YUY2 as one plane",
	)
	surface.format = .MJPG
	assert(!videoCameraSurfaceFrame(&surface, &frame), "expected MJPG refused")
	surface.format = .NV12
	surface.pixels = nil
	assert(!videoCameraSurfaceFrame(&surface, &frame), "expected a surface without pixels refused")
	assert(!videoCameraSurfaceFrame(nil, &frame), "expected no surface refused")
	_ = t
}

// ── A fake camera ─────────────────────────────────────────────────

// Models SDL's queue: ready frames wait to be acquired (the oldest first), and the source may
// hold more than one while it looks for the newest.
@(private = "file")
FakeCamera :: struct {
	permission:  VideoCameraPermission,
	// Frames waiting in the queue.
	ready:       int,
	// Puts a new frame in the queue whenever the source gives one back and it is empty: a
	// camera that keeps up with its reader.
	refill:      bool,
	format:      SDL.PixelFormat,
	width:       int,
	height:      int,
	pixels:      []u8,
	// Fills pixels for each acquired frame (frame number), when set.
	fill:        proc(camera: ^FakeCamera, number: int),
	surfaces:    [4]SDL.Surface,
	held:        [4]bool,
	acquired:    int,
	released:    int,
	closed:      bool,
	// Frame times: a step per frame from 1 s.
	frameStepNS: u64,
	nowNS:       u64,
}

@(private = "file")
fakeCameraHeld :: proc(camera: ^FakeCamera) -> int {
	count := 0
	for held in camera.held {
		count += held ? 1 : 0
	}
	return count
}

@(private = "file")
fakeCameraPermission :: proc(data: rawptr) -> VideoCameraPermission {
	return (^FakeCamera)(data).permission
}

@(private = "file")
fakeCameraAcquire :: proc(data: rawptr, timestampNS: ^u64) -> ^SDL.Surface {
	camera := (^FakeCamera)(data)
	if camera.ready == 0 {
		return nil
	}
	slot := camera.acquired % len(camera.surfaces)
	assert(!camera.held[slot], "the source held more frames than the fake camera has")
	camera.ready -= 1
	if camera.fill != nil {
		camera.fill(camera, camera.acquired)
	}
	timestampNS^ = 1_000_000_000 + u64(camera.acquired) * camera.frameStepNS
	camera.nowNS = timestampNS^
	camera.acquired += 1
	camera.held[slot] = true
	camera.surfaces[slot] = {
		format = camera.format,
		w      = i32(camera.width),
		h      = i32(camera.height),
		pitch  = i32(camera.format == .YUY2 ? camera.width * 2 : camera.width),
		pixels = raw_data(camera.pixels),
	}
	return &camera.surfaces[slot]
}

@(private = "file")
fakeCameraRelease :: proc(data: rawptr, surface: ^SDL.Surface) {
	camera := (^FakeCamera)(data)
	for &slot, index in camera.surfaces {
		if &slot == surface {
			assert(camera.held[index], "the source released a frame twice")
			camera.held[index] = false
			camera.released += 1
			if camera.refill && camera.ready == 0 {
				camera.ready = 1
			}
			return
		}
	}
	assert(false, "the source released a frame it did not acquire")
}

@(private = "file")
fakeCameraClose :: proc(data: rawptr) {
	camera := (^FakeCamera)(data)
	assert(fakeCameraHeld(camera) == 0, "the source closed the camera with a frame still held")
	camera.closed = true
}

@(private = "file")
fakeCameraNow :: proc(data: rawptr) -> u64 {
	return (^FakeCamera)(data).nowNS
}

@(private = "file")
fakeCameraOpen :: proc(
	camera: ^FakeCamera,
	id: SDL.CameraID,
	timeouts := VIDEO_CAMERA_DEFAULT_TIMEOUTS,
) -> VideoSource {
	if camera.width == 0 {
		camera.width = 64
		camera.height = 48
	}
	if camera.format == .UNKNOWN {
		camera.format = .NV12
	}
	if camera.frameStepNS == 0 {
		camera.frameStepNS = 33_333_333
	}
	if camera.pixels == nil {
		camera.pixels = make([]u8, camera.width * camera.height * 2)
	}
	backend := VideoCameraBackend {
		data       = camera,
		permission = fakeCameraPermission,
		acquire    = fakeCameraAcquire,
		release    = fakeCameraRelease,
		close      = fakeCameraClose,
		nowNS      = fakeCameraNow,
	}
	source, ok, errorText := videoOpenCameraBackend(
		backend,
		id,
		camera.width,
		camera.height,
		30,
		timeouts,
	)
	assert(ok, fmt.tprintf("expected the fake camera to open, got %q", errorText))
	return source
}

// Fake camera IDs, distinct per test because the removal registry is process-wide.
@(private = "file")
FAKE_CAMERA_ID_FRAMES :: SDL.CameraID(0x7f00_0001)
@(private = "file")
FAKE_CAMERA_ID_REMOVED :: SDL.CameraID(0x7f00_0002)
@(private = "file")
FAKE_CAMERA_ID_OTHER :: SDL.CameraID(0x7f00_0003)
@(private = "file")
FAKE_CAMERA_ID_EARLY_REMOVAL :: SDL.CameraID(0x7f00_0004)
@(private = "file")
FAKE_CAMERA_ID_DENIED :: SDL.CameraID(0x7f00_0005)
@(private = "file")
FAKE_CAMERA_ID_STALL :: SDL.CameraID(0x7f00_0006)
@(private = "file")
FAKE_CAMERA_ID_FORMAT :: SDL.CameraID(0x7f00_0007)
@(private = "file")
FAKE_CAMERA_ID_ENGINE :: SDL.CameraID(0x7f00_0008)

@(test)
testVideoCameraSourceWaitsForPermissionThenDeliversFrames :: proc(t: ^testing.T) {
	camera := FakeCamera {
		permission = .Pending,
		ready      = 1,
	}
	defer delete(camera.pixels)
	source := fakeCameraOpen(&camera, FAKE_CAMERA_ID_FRAMES)
	status, isCamera := videoCameraSourceStatus(&source)
	assert(isCamera && status == .Opening, fmt.tprintf("expected Opening, got %v", status))
	frame: VideoSourceFrame
	result := VideoSource_nextFrame(&source, &frame, 0)
	status, _ = videoCameraSourceStatus(&source)
	assert(result == .NoFrame && status == .WaitingForPermission,
		fmt.tprintf("expected no frame while pending, got %v and %v", result, status))
	assert(videoCameraStatusText(status) == VIDEO_CAMERA_WAITING_MESSAGE, "expected the reason")
	result = VideoSource_nextFrame(&source, &frame, 20)
	assert(result == .NoFrame && camera.acquired == 0, "expected nothing acquired while pending")

	camera.permission = .Approved
	for index in 0 ..< 3 {
		camera.ready = 1
		result = VideoSource_nextFrame(&source, &frame, 0)
		assert(result == .Frame, fmt.tprintf("expected frame %d, got %v", index, result))
		// 1/30 s apart, in whole microseconds at 90 kHz.
		ticks := i64(u64(index) * 33_333_333 / 1000) * 90_000 / 1_000_000
		assert(
			frame.index == u64(index) && frame.timestamp == ticks && frame.format == .NV12 &&
			frame.width == 64 && frame.height == 48,
			fmt.tprintf("expected frame %d at %d ticks, got %v", index, ticks, frame),
		)
		assert(fakeCameraHeld(&camera) == 1 && camera.released == index,
			"expected only the newest frame held")
	}
	status, _ = videoCameraSourceStatus(&source)
	assert(status == .Running && videoCameraStatusText(status) == "", "expected Running")

	// A backlog of four (SDL hands out the oldest first): only the newest reaches the engine.
	camera.ready = 4
	result = VideoSource_nextFrame(&source, &frame, 0)
	ticks := i64(u64(6) * 33_333_333 / 1000) * 90_000 / 1_000_000
	assert(
		result == .Frame && frame.index == 3 && frame.timestamp == ticks,
		fmt.tprintf("expected the newest of the backlog as frame 3 at %d, got %v", ticks, frame),
	)
	assert(
		camera.acquired == 7 && camera.released == 6 && fakeCameraHeld(&camera) == 1 &&
		videoCameraSourceSkipped(&source) == 3,
		fmt.tprintf("expected three older frames given back, released %d, skipped %d",
			camera.released, videoCameraSourceSkipped(&source)),
	)
	result = VideoSource_nextFrame(&source, &frame, 10)
	assert(result == .NoFrame && fakeCameraHeld(&camera) == 0 && camera.released == 7,
		"expected the last frame released and no new one")
	VideoSource_close(&source)
	assert(camera.closed, "expected the camera closed")
	assert(source.data == nil, "expected the source cleared")
	_, isCamera = videoCameraSourceStatus(&source)
	assert(!isCamera, "expected a closed source not to read as a camera")
	pattern, patternOK, _ := videoOpenPatternSource(64, 48, 30, false)
	assert(patternOK, "expected a pattern")
	_, isCamera = videoCameraSourceStatus(&pattern)
	assert(!isCamera, "expected a pattern source not to read as a camera")
	assert(videoCameraSourceSkipped(&pattern) == 0, "expected no skipped count on a pattern")
	VideoSource_close(&pattern)
	_ = t
}

@(test)
testVideoCameraSourceEndsWhenTheCameraIsRemoved :: proc(t: ^testing.T) {
	camera := FakeCamera {
		permission = .Approved,
		ready      = 1,
		refill     = true,
	}
	defer delete(camera.pixels)
	source := fakeCameraOpen(&camera, FAKE_CAMERA_ID_REMOVED)
	defer VideoSource_close(&source)
	frame: VideoSourceFrame
	assert(VideoSource_nextFrame(&source, &frame, 0) == .Frame, "expected a first frame")
	version := videoCameraDeviceListVersion()

	other := SDL.Event{}
	other.type = .CAMERA_DEVICE_REMOVED
	other.cdevice.which = FAKE_CAMERA_ID_OTHER
	assert(videoCameraHandleEvent(&other), "expected a camera event handled")
	assert(videoCameraDeviceListVersion() > version, "expected the device list version to move")
	assert(
		VideoSource_nextFrame(&source, &frame, 0) == .Frame,
		"expected another camera's removal ignored",
	)

	keyboard := SDL.Event{}
	keyboard.type = .KEY_DOWN
	assert(!videoCameraHandleEvent(&keyboard), "expected a key event left alone")

	removed := SDL.Event{}
	removed.type = .CAMERA_DEVICE_REMOVED
	removed.cdevice.which = FAKE_CAMERA_ID_REMOVED
	assert(videoCameraHandleEvent(&removed), "expected the removal handled")
	// SDL's zombie camera keeps delivering black frames; the source ends anyway.
	result := VideoSource_nextFrame(&source, &frame, 0)
	assert(result == .Error, fmt.tprintf("expected the removal to end the source, got %v", result))
	assert(
		VideoSource_lastError(&source) == VIDEO_CAMERA_DISCONNECTED_MESSAGE,
		fmt.tprintf("expected the disconnect reason, got %q", VideoSource_lastError(&source)),
	)
	status, _ := videoCameraSourceStatus(&source)
	assert(status == .Disconnected, fmt.tprintf("expected Disconnected, got %v", status))
	assert(fakeCameraHeld(&camera) == 0, "expected the held frame released when it ended")
	assert(VideoSource_nextFrame(&source, &frame, 0) == .Error, "expected the end to stay")
	_ = t
}

// A removal handled between the open's enumeration and its registration still ends the source.
@(test)
testVideoCameraSourceOpenedAfterItsRemovalEnds :: proc(t: ^testing.T) {
	removed := SDL.Event{}
	removed.type = .CAMERA_DEVICE_REMOVED
	removed.cdevice.which = FAKE_CAMERA_ID_EARLY_REMOVAL
	_ = videoCameraHandleEvent(&removed)
	camera := FakeCamera {
		permission = .Approved,
		ready      = 1,
	}
	defer delete(camera.pixels)
	source := fakeCameraOpen(&camera, FAKE_CAMERA_ID_EARLY_REMOVAL)
	defer VideoSource_close(&source)
	frame: VideoSourceFrame
	assert(VideoSource_nextFrame(&source, &frame, 0) == .Error, "expected the removed camera ended")
	assert(camera.acquired == 0, "expected no frame from a removed camera")
	_ = t
}

@(test)
testVideoCameraSourceDeniedEnds :: proc(t: ^testing.T) {
	camera := FakeCamera {
		permission = .Pending,
		ready      = 1,
	}
	defer delete(camera.pixels)
	source := fakeCameraOpen(&camera, FAKE_CAMERA_ID_DENIED)
	defer VideoSource_close(&source)
	frame: VideoSourceFrame
	assert(VideoSource_nextFrame(&source, &frame, 0) == .NoFrame, "expected a wait")
	camera.permission = .Denied
	assert(VideoSource_nextFrame(&source, &frame, 0) == .Error, "expected the denial to end it")
	assert(VideoSource_lastError(&source) == VIDEO_CAMERA_DENIED_MESSAGE, "expected the reason")
	status, _ := videoCameraSourceStatus(&source)
	assert(status == .Denied && videoCameraStatusText(status) == VIDEO_CAMERA_DENIED_MESSAGE,
		"expected Denied")
	_ = t
}

@(test)
testVideoCameraSourceStallsWithoutFrames :: proc(t: ^testing.T) {
	camera := FakeCamera {
		permission = .Approved,
		ready      = 1,
	}
	defer delete(camera.pixels)
	timeouts := VideoCameraTimeouts {
		firstFrameMS = 60,
		stallMS      = 40,
		pollMS       = 2,
	}
	source := fakeCameraOpen(&camera, FAKE_CAMERA_ID_STALL, timeouts)
	defer VideoSource_close(&source)
	frame: VideoSourceFrame
	assert(VideoSource_nextFrame(&source, &frame, 0) == .Frame, "expected the one frame")
	started := time.tick_now()
	result := VideoSourceResult.NoFrame
	for result == .NoFrame && time.tick_since(started) < 2 * time.Second {
		result = VideoSource_nextFrame(&source, &frame, 15)
	}
	waited := time.duration_milliseconds(time.tick_since(started))
	assert(result == .Error, fmt.tprintf("expected the stall to end the source, got %v", result))
	assert(waited >= 40, fmt.tprintf("expected at least the stall timeout, waited %.0f ms", waited))
	assert(VideoSource_lastError(&source) == VIDEO_CAMERA_STALLED_MESSAGE, "expected the reason")

	// Before the first frame the longer timeout applies.
	silent := FakeCamera {
		permission = .Approved,
	}
	defer delete(silent.pixels)
	silentSource := fakeCameraOpen(&silent, FAKE_CAMERA_ID_STALL, timeouts)
	defer VideoSource_close(&silentSource)
	assert(VideoSource_nextFrame(&silentSource, &frame, 45) == .NoFrame,
		"expected the first-frame timeout to outlast the stall timeout")
	status, _ := videoCameraSourceStatus(&silentSource)
	assert(status == .Starting, fmt.tprintf("expected Starting, got %v", status))
	assert(VideoSource_nextFrame(&silentSource, &frame, 200) == .Error,
		"expected the first-frame timeout to end it")
	_ = t
}

@(test)
testVideoCameraSourceRefusesAnUnreadableFrameFormat :: proc(t: ^testing.T) {
	camera := FakeCamera {
		permission = .Approved,
		ready      = 1,
		format     = .MJPG,
	}
	defer delete(camera.pixels)
	source := fakeCameraOpen(&camera, FAKE_CAMERA_ID_FORMAT)
	defer VideoSource_close(&source)
	frame: VideoSourceFrame
	assert(VideoSource_nextFrame(&source, &frame, 0) == .Error, "expected MJPG frames refused")
	text := VideoSource_lastError(&source)
	assert(text == "The camera sent pictures in a format HayChat cannot read (MJPG)",
		fmt.tprintf("expected the format named, got %q", text))
	assert(fakeCameraHeld(&camera) == 0 && camera.released == 1,
		"expected the refused frame released")
	_ = t
}

@(test)
testVideoCameraSpecParses :: proc(t: ^testing.T) {
	spec, ok := videoParseSourceSpec("camera")
	assert(ok && spec.kind == .Camera && spec.device == "", "expected the default camera")
	spec, ok = videoParseSourceSpec("camera:HD Pro Webcam C920: Video")
	assert(
		ok && spec.kind == .Camera && spec.device == "HD Pro Webcam C920: Video",
		fmt.tprintf("expected the name with its colon, got %v", spec),
	)
	assert(spec.width == 0 && spec.height == 0 && spec.fps == 0, "expected no size in the spec")
	_ = t
}

// ── Through the engine (needs libhaychat-video) ───────────────────

// Packs pattern frame number into the fake camera's YUY2 pixels.
@(private = "file")
fakeCameraFillYUY2Pattern :: proc(camera: ^FakeCamera, number: int) {
	picture: VideoPicture
	defer VideoPicture_destroy(&picture)
	assert(VideoPicture_resize(&picture, camera.width, camera.height), "expected a picture")
	videoPatternDraw(&picture, u32(number))
	chromaWidth := picture.strides[1]
	for y in 0 ..< camera.height {
		row := camera.pixels[y * camera.width * 2:]
		for x := 0; x < camera.width; x += 2 {
			chroma := (y / 2) * chromaWidth + x / 2
			row[x * 2 + 0] = picture.planes[0][y * camera.width + x]
			row[x * 2 + 1] = picture.planes[1][chroma]
			row[x * 2 + 2] = picture.planes[0][y * camera.width + x + 1]
			row[x * 2 + 3] = picture.planes[2][chroma]
		}
	}
}

@(private = "file")
CameraEngineDecoded :: struct {
	numbers: [dynamic]u32,
}

@(private = "file")
cameraEngineReadDecoded :: proc(userdata: rawptr, key: VideoStreamKey, picture: ^VideoPicture) {
	decoded := (^CameraEngineDecoded)(userdata)
	if number, ok := videoPatternReadPicture(picture); ok {
		append(&decoded.numbers, number)
	}
}

// A YUY2 camera through the send pipeline: converted on the capture path, encoded, decoded,
// and the pattern's frame numbers read back in order, at the engine's limits.
@(test)
testVideoCameraSourceThroughTheEngine :: proc(t: ^testing.T) {
	if !vpx.load() {
		if os.get_env("HAYCHAT_REQUIRE_VIDEO_TESTS", context.temp_allocator) == "1" {
			testing.fail_now(t, fmt.tprintf("the video codec is required: %s", vpx.loadError()))
		}
		log.warnf("skipping: %s", vpx.loadError())
		return
	}
	camera := FakeCamera {
		permission = .Approved,
		ready      = 1,
		refill     = true,
		format     = .YUY2,
		width      = 640,
		height     = 360,
		fill       = fakeCameraFillYUY2Pattern,
	}
	camera.pixels = make([]u8, camera.width * camera.height * 2)
	defer delete(camera.pixels)
	source := fakeCameraOpen(&camera, FAKE_CAMERA_ID_ENGINE)
	decoded: CameraEngineDecoded
	defer delete(decoded.numbers)
	config := VideoSenderConfig {
		kind       = .Camera,
		targetKbps = 600,
		maxWidth   = 320,
		maxHeight  = 180,
		threads    = 2,
	}
	key := VideoStreamKey{roomID = 1, userID = 2, kind = .Camera}
	loopback: VideoLoopback
	assert(VideoLoopback_open(&loopback, config, source, nil, key), "expected the loopback")
	defer VideoLoopback_close(&loopback)
	loopback.decoder.onPicture = cameraEngineReadDecoded
	loopback.decoder.onPictureUserdata = &decoded
	FRAMES :: 12
	for _ in 0 ..< FRAMES {
		result := VideoLoopback_step(&loopback)
		assert(result == .Encoded, fmt.tprintf("expected each camera frame encoded, got %v (%s)",
			result, VideoSender_lastError(&loopback.sender)))
	}
	assert(len(decoded.numbers) == FRAMES, fmt.tprintf("expected %d pictures read back, got %d",
		FRAMES, len(decoded.numbers)))
	for number, index in decoded.numbers {
		assert(number == u32(index), fmt.tprintf("expected pattern %d, read %d", index, number))
	}
	assert(
		loopback.decoder.stats.width == 320 && loopback.decoder.stats.height == 180,
		fmt.tprintf("expected the caps' 320x180, got %dx%d", loopback.decoder.stats.width,
			loopback.decoder.stats.height),
	)
	_ = t
}

@(test)
testVideoCameraProbeArguments :: proc(t: ^testing.T) {
	options, ok := cameraProbeParse({"--camera-probe"})
	assert(ok && !options.open && options.spec == "camera" && options.frames == 30,
		fmt.tprintf("expected the list default, got %v", options))
	options, ok = cameraProbeParse({"--camera-probe", "--open", "--frames", "5"})
	assert(ok && options.open && options.spec == "camera" && options.frames == 5,
		fmt.tprintf("expected the default camera opened for 5 frames, got %v", options))
	args := []string {
		"--camera-probe",
		"--open",
		"camera:Test Camera",
		"--resolution",
		"360p",
		"--fps",
		"15",
		"--bmp",
		"/tmp/x.bmp",
		"--timeout-ms",
		"500",
	}
	options, ok = cameraProbeParse(args)
	assert(
		ok && options.spec == "camera:Test Camera" && options.resolution == .P360 &&
		options.fps == 15 && options.bmpPath == "/tmp/x.bmp" && options.timeoutMS == 500,
		fmt.tprintf("expected every option read, got %v", options),
	)
	bad := [?][]string {
		{"--camera-probe", "--frames"},
		{"--camera-probe", "--frames", "0"},
		{"--camera-probe", "--fps", "60"},
		{"--camera-probe", "--resolution", "1080p"},
		{"--camera-probe", "--bmp"},
		{"--camera-probe", "--shout"},
	}
	for badArgs in bad {
		_, badOK := cameraProbeParse(badArgs)
		assert(!badOK, fmt.tprintf("expected %v refused", badArgs))
	}
	_ = t
}

@(test)
testVideoI420ToBMP :: proc(t: ^testing.T) {
	picture: VideoPicture
	defer VideoPicture_destroy(&picture)
	assert(VideoPicture_resize(&picture, 18, 16), "expected a picture")
	// Left half white, right half black (BT.601 limited range), neutral chroma.
	for y in 0 ..< 16 {
		for x in 0 ..< 18 {
			picture.planes[0][y * picture.strides[0] + x] = x < 9 ? 235 : 16
		}
	}
	for index in 0 ..< len(picture.planes[1]) {
		picture.planes[1][index] = 128
		picture.planes[2][index] = 128
	}
	data := videoI420ToBMP(&picture)
	defer delete(data)
	rowSize := (18 * 3 + 3) &~ 3
	assert(len(data) == 54 + rowSize * 16, fmt.tprintf("expected %d bytes, got %d",
		54 + rowSize * 16, len(data)))
	assert(data[0] == 'B' && data[1] == 'M' && data[18] == 18 && data[22] == 16 && data[28] == 24,
		"expected a 24-bit 18x16 BMP header")
	assert(data[54] == 255 && data[55] == 255 && data[56] == 255, "expected white on the left")
	right := 54 + 17 * 3
	assert(data[right] == 0 && data[right + 1] == 0 && data[right + 2] == 0,
		"expected black on the right")
	_ = t
}
