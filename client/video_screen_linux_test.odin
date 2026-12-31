#+build linux
package client

// The Linux screen sources as video sources (#210): screen:x11 on a private Xvfb display
// through conversion and the VP9 loopback, and screen:portal's open path against the mock
// portal (client/screencast/portalmock; the PipeWire stream itself is proved by
// dev/screencast-pipewire-check.sh in a container with a private PipeWire). Without Xvfb,
// dbus-daemon or the screen capture wrapper these skip, unless
// HAYCHAT_REQUIRE_SCREENCAST_TESTS=1 (check.sh) makes that a failure.

import "base:runtime"
import "core:c"
import "core:dynlib"
import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "dbusload/silentbus"
import "screencast"
import "screencast/monitormock"
import "screencast/portalmock"
import "vpx"

@(private = "file")
SCREEN_TEST_REQUIRE_ENV :: "HAYCHAT_REQUIRE_SCREENCAST_TESTS"

@(private = "file")
screenTestPrerequisite :: proc(t: ^testing.T, available: bool, what: string) -> bool {
	if available {
		return true
	}
	if os.get_env(SCREEN_TEST_REQUIRE_ENV, context.temp_allocator) == "1" {
		testing.fail_now(t, fmt.tprintf("%s is required (%s=1)", what, SCREEN_TEST_REQUIRE_ENV))
	}
	log.warnf(
		"skipped: %s is not available (set %s=1 to require it)",
		what,
		SCREEN_TEST_REQUIRE_ENV,
	)
	return false
}

@(private = "file")
ScreenTestX :: struct {
	OpenDisplay:   proc "c" (name: cstring) -> rawptr,
	CloseDisplay:  proc "c" (display: rawptr) -> c.int,
	DefaultScreen: proc "c" (display: rawptr) -> c.int,
	RootWindow:    proc "c" (display: rawptr, screen: c.int) -> c.ulong,
	CreateGC:      proc "c" (
		display: rawptr,
		drawable: c.ulong,
		mask: c.ulong,
		values: rawptr,
	) -> rawptr,
	FreeGC:        proc "c" (display: rawptr, gc: rawptr) -> c.int,
	SetForeground: proc "c" (display: rawptr, gc: rawptr, pixel: c.ulong) -> c.int,
	FillRectangle: proc "c" (
		display: rawptr,
		drawable: c.ulong,
		gc: rawptr,
		x, y: c.int,
		width, height: c.uint,
	) -> c.int,
	Sync:          proc "c" (display: rawptr, discard: b32) -> c.int,
	__handle:      dynlib.Library,
}

@(private = "file")
ScreenTestDisplay :: struct {
	xvfb:    os.Process,
	name:    string,
	x:       ScreenTestX,
	display: rawptr,
	root:    c.ulong,
}

@(private = "file")
screenTestStartXvfb :: proc(t: ^testing.T, test: ^ScreenTestDisplay) -> bool {
	_, x11OK := dynlib.initialize_symbols(&test.x, "libX11.so.6", "X")
	available := os.exists("/usr/bin/Xvfb") && x11OK && screencast.x11Available()
	if !screenTestPrerequisite(t, available, "Xvfb with libX11 and libXext") {
		if test.x.__handle != nil {
			_ = dynlib.unload_library(test.x.__handle)
		}
		return false
	}
	@(static) counter: int
	first := 200 + (sync.atomic_add(&counter, 1) * 7 + os.get_pid()) % 40
	number := 0
	for candidate in first ..< 249 {
		if !os.exists(fmt.tprintf("/tmp/.X%d-lock", candidate)) &&
		   !os.exists(fmt.tprintf("/tmp/.X11-unix/X%d", candidate)) {
			number = candidate
			break
		}
	}
	assert(number != 0, "no free X display number between :200 and :248")
	test.name = fmt.aprintf(":%d", number)
	process, err := os.process_start(
		{
			command = {
				"/usr/bin/Xvfb",
				test.name,
				"-screen",
				"0",
				"640x480x24",
				"-nolisten",
				"tcp",
				"-noreset",
			},
		},
	)
	assert(err == nil, "Xvfb did not start")
	test.xvfb = process
	nameC := strings.clone_to_cstring(test.name, context.temp_allocator)
	start := time.tick_now()
	for test.display == nil && time.tick_since(start) < 3 * time.Second {
		test.display = test.x.OpenDisplay(nameC)
		if test.display == nil {
			time.sleep(20 * time.Millisecond)
		}
	}
	assert(test.display != nil, fmt.tprintf("cannot open Xvfb display %s", test.name))
	test.root = test.x.RootWindow(test.display, test.x.DefaultScreen(test.display))
	return true
}

@(private = "file")
screenTestStopXvfb :: proc(test: ^ScreenTestDisplay) {
	if test.display != nil {
		_ = test.x.CloseDisplay(test.display)
	}
	if test.x.__handle != nil {
		_ = dynlib.unload_library(test.x.__handle)
	}
	if test.xvfb != {} {
		// Asked to end, Xvfb takes its lock file and socket in /tmp with it. Killed, it leaves
		// them, and screenTestStartXvfb never uses that display number again.
		_ = os.process_terminate(test.xvfb)
		if _, err := os.process_wait(test.xvfb, 5 * time.Second); err != nil {
			_ = os.process_kill(test.xvfb)
			_, _ = os.process_wait(test.xvfb)
		}
	}
	delete(test.name)
}

@(private = "file")
screenTestFill :: proc(test: ^ScreenTestDisplay, color: c.ulong, x, y, width, height: int) {
	gc := test.x.CreateGC(test.display, test.root, 0, nil)
	_ = test.x.SetForeground(test.display, gc, color)
	_ = test.x.FillRectangle(
		test.display,
		test.root,
		gc,
		c.int(x),
		c.int(y),
		c.uint(width),
		c.uint(height),
	)
	_ = test.x.FreeGC(test.display, gc)
	_ = test.x.Sync(test.display, false)
}

// screen:x11 as a paced source: the monitor's BGRx frames at the requested rate, converted to
// I420 with the right colours, and encoded and decoded by the VP9 loopback.
@(test)
testVideoScreenX11SourceFeedsTheEncoder :: proc(t: ^testing.T) {
	test: ScreenTestDisplay
	if !screenTestStartXvfb(t, &test) {
		return
	}
	defer screenTestStopXvfb(&test)
	// The "monitor": the right half, blue with a red band at the top.
	screenTestFill(&test, 0x00ff00, 0, 0, 320, 480)
	screenTestFill(&test, 0x0000ff, 320, 0, 320, 480)
	screenTestFill(&test, 0xff0000, 320, 0, 320, 64)

	result: VideoScreenOpenResult
	source, ok := videoOpenScreenX11(
		{displayName = test.name, rect = {320, 0, 320, 480}, fps = 30, paced = true},
		&result,
	)
	assert(
		ok,
		fmt.tprintf(
			"expected the X11 source, got %v: %s",
			result.status,
			VideoScreenOpenResult_error(&result),
		),
	)
	assert(
		source.width == 320 && source.height == 480 && source.fps == 30,
		"the monitor's size and rate",
	)
	assert(result.sourceType == .Monitor && !result.cursorEmbedded, "a monitor, no cursor asked")

	frame: VideoSourceFrame
	started := time.tick_now()
	lastTimestamp := i64(-1)
	for index in 0 ..< 6 {
		assert(VideoSource_nextFrame(&source, &frame, 500) == .Frame, "a frame within 500 ms")
		assert(frame.format == .BGRX, fmt.tprintf("want BGRx, got %v", frame.format))
		assert(frame.width == 320 && frame.height == 480, "the monitor's size")
		assert(frame.index == u64(index), "frames count from 0")
		assert(frame.timestamp > lastTimestamp, "timestamps increase")
		lastTimestamp = frame.timestamp
	}
	elapsed := time.duration_milliseconds(time.tick_since(started))
	// Six frames at 30 fps: five intervals of 33 ms after the first.
	assert(elapsed >= 140, fmt.tprintf("paced at 30 fps, six frames took %.0f ms", elapsed))
	stats, statsOK := videoScreenSourceStats(&source)
	assert(statsOK && stats.frames == 6 && stats.usesShm, fmt.tprintf("stats: %v", stats))

	defer VideoSource_close(&source)
	if !vpx.load() {
		if os.get_env("HAYCHAT_REQUIRE_VIDEO_TESTS", context.temp_allocator) == "1" {
			testing.fail_now(t, fmt.tprintf("the video codec is required: %s", vpx.loadError()))
		}
		log.warnf("skipping the codec part: %s", vpx.loadError())
		return
	}
	// Conversion: BT.601 limited-range luma of blue (41) and red (81).
	picture: VideoPicture
	defer VideoPicture_destroy(&picture)
	assert(VideoPicture_resize(&picture, 320, 480), "a picture")
	scratch := make([]u8, max(vpx.convertScratchSize(320, 480), 1))
	defer delete(scratch)
	image := vpx.SourceImage {
		format  = frame.format,
		width   = i32(frame.width),
		height  = i32(frame.height),
		planes  = frame.planes,
		strides = {i32(frame.strides[0]), 0, 0},
	}
	assert(vpx.convertToI420(image, VideoPicture_buffer(&picture), scratch), "BGRx converts")
	blue := int(picture.planes[0][300 * 320 + 100])
	red := int(picture.planes[0][20 * 320 + 100])
	assert(abs(blue - 41) <= 3, fmt.tprintf("want blue's luma near 41, got %d", blue))
	assert(abs(red - 81) <= 3, fmt.tprintf("want red's luma near 81, got %d", red))

	// The loopback takes an unpaced source of the same monitor and encodes and decodes it.
	unpaced, unpacedOK := videoOpenScreenX11(
		{displayName = test.name, rect = {320, 0, 320, 480}, fps = 30},
		&result,
	)
	assert(
		unpacedOK,
		fmt.tprintf("expected the unpaced source: %s", VideoScreenOpenResult_error(&result)),
	)
	store: VideoFrameStore
	VideoFrameStore_init(&store)
	defer VideoFrameStore_destroy(&store)
	key := VideoStreamKey{roomID = 1, userID = 1, kind = .Screen}
	loopback: VideoLoopback
	assert(
		VideoLoopback_open(
			&loopback,
			{kind = .Screen, targetKbps = 800, threads = 1},
			unpaced,
			&store,
			key,
		),
		"expected the loopback",
	)
	defer VideoLoopback_close(&loopback)
	encoded := 0
	for _ in 0 ..< 10 {
		if VideoLoopback_step(&loopback) == .Encoded {
			encoded += 1
		}
	}
	assert(encoded >= 5, fmt.tprintf("expected frames encoded, got %d", encoded))
	reader := VideoFrameStore_acquire(&store, key)
	assert(reader != nil, "a decoded picture in the store")
	defer VideoFrameSlot_release(reader)
	decoded, _ := VideoFrameSlot_latest(reader)
	assert(
		decoded != nil && decoded.width == 320 && decoded.height == 480,
		"decoded at the monitor's size",
	)
	decodedBlue := int(decoded.planes[0][300 * decoded.strides[0] + 100])
	assert(
		abs(decodedBlue - 41) <= 8,
		fmt.tprintf("want blue through VP9, got luma %d", decodedBlue),
	)
}

@(test)
testVideoScreenX11SourceRefusesAMonitorOffTheScreen :: proc(t: ^testing.T) {
	test: ScreenTestDisplay
	if !screenTestStartXvfb(t, &test) {
		return
	}
	defer screenTestStopXvfb(&test)
	result: VideoScreenOpenResult
	_, ok := videoOpenScreenX11(
		{displayName = test.name, rect = {400, 0, 640, 480}, fps = 15},
		&result,
	)
	assert(!ok && result.status == .Failed, "a rectangle past the screen is refused")
	assert(
		strings.contains(VideoScreenOpenResult_error(&result), "outside"),
		fmt.tprintf("want the reason, got %q", VideoScreenOpenResult_error(&result)),
	)
}

// A mode change during a share: the encoder and the viewer go on at the monitor's new size. A
// monitor that is off for a moment does not end the share; one that stays off does.
@(test)
testVideoScreenX11SourceFollowsTheMonitor :: proc(t: ^testing.T) {
	test: ScreenTestDisplay
	if !screenTestStartXvfb(t, &test) {
		return
	}
	defer screenTestStopXvfb(&test)
	monitor: monitormock.Monitor
	if !screenTestPrerequisite(t, monitormock.start(&monitor, test.name), "libXrandr") {
		return
	}
	defer monitormock.stop(&monitor)
	result: VideoScreenOpenResult
	source, ok := videoOpenScreenX11(
		{displayName = test.name, rect = {0, 0, 640, 480}, fps = 30},
		&result,
	)
	assert(ok, fmt.tprintf("the X11 source: %s", VideoScreenOpenResult_error(&result)))
	defer VideoSource_close(&source)
	frame: VideoSourceFrame
	assert(VideoSource_nextFrame(&source, &frame, 100) == .Frame, "the first mode")
	monitormock.turnOff(&monitor)
	assert(VideoSource_nextFrame(&source, &frame, 10) == .NoFrame, "off for a moment")
	monitormock.setMode(&monitor, 480, 320, {0, 0, 480, 320})
	assert(
		VideoSource_nextFrame(&source, &frame, 100) == .Frame &&
		frame.width == 480 &&
		frame.height == 320,
		fmt.tprintf("want 480x320, got %dx%d", frame.width, frame.height),
	)

	if vpx.load() {
		screenTestLoopbackThroughAModeChange(&test, &monitor)
	} else if os.get_env("HAYCHAT_REQUIRE_VIDEO_TESTS", context.temp_allocator) == "1" {
		testing.fail_now(t, fmt.tprintf("the video codec is required: %s", vpx.loadError()))
	}

	monitormock.turnOff(&monitor)
	started := time.tick_now()
	ended := VideoSourceResult.NoFrame
	for ended == .NoFrame && time.tick_since(started) < 10 * time.Second {
		ended = VideoSource_nextFrame(&source, &frame, 100)
	}
	gone := time.duration_milliseconds(time.tick_since(started))
	assert(ended == .EndOfStream, fmt.tprintf("want the end, got %v", ended))
	assert(gone >= VIDEO_X11_MONITOR_GONE_MS, fmt.tprintf("ended after %.0f ms", gone))
	assert(
		strings.contains(VideoSource_lastError(&source), "turned off or disconnected, or kept changing"),
		fmt.tprintf("want the reason, got %q", VideoSource_lastError(&source)),
	)
}

// A share of the monitor picker: the monitor moved after the list was made, and the share is of
// that monitor, not of what is at its old place.
@(test)
testVideoScreenX11SourceOpensTheListedMonitor :: proc(t: ^testing.T) {
	test: ScreenTestDisplay
	if !screenTestStartXvfb(t, &test) {
		return
	}
	defer screenTestStopXvfb(&test)
	monitor: monitormock.Monitor
	if !screenTestPrerequisite(t, monitormock.start(&monitor, test.name), "libXrandr") {
		return
	}
	defer monitormock.stop(&monitor)
	monitormock.setMode(&monitor, 640, 480, {320, 0, 320, 240})
	monitors, known, listed := videoScreenX11Monitors(test.name, context.temp_allocator)
	assert(known && listed && len(monitors) == 1, fmt.tprintf("got %v", monitors))
	chosen := monitors[0]
	assert(chosen.x == 320 && chosen.width == 320 && chosen.primary && chosen.output != 0, "it")

	monitormock.setMode(&monitor, 640, 480, {0, 0, 400, 300})
	screenTestFill(&test, 0xff0000, 0, 0, 640, 480)
	screenTestFill(&test, 0x0000ff, 0, 0, 400, 300)
	result: VideoScreenOpenResult
	source, ok := videoOpenScreenX11(
		{displayName = test.name, output = chosen.output, fps = 30},
		&result,
	)
	assert(ok, fmt.tprintf("the X11 source: %s", VideoScreenOpenResult_error(&result)))
	defer VideoSource_close(&source)
	frame: VideoSourceFrame
	assert(VideoSource_nextFrame(&source, &frame, 100) == .Frame, "a picture")
	last := frame.planes[0][299 * frame.strides[0] + 399 * 4:][:4]
	assert(
		frame.width == 400 && frame.height == 300 && last[0] == 0xff && last[2] == 0,
		fmt.tprintf("want the blue 400x300, got %dx%d %v", frame.width, frame.height, last),
	)
}

@(private = "file")
screenTestLoopbackThroughAModeChange :: proc(
	test: ^ScreenTestDisplay,
	monitor: ^monitormock.Monitor,
) {
	result: VideoScreenOpenResult
	source, ok := videoOpenScreenX11(
		{displayName = test.name, rect = {0, 0, 480, 320}, fps = 30},
		&result,
	)
	assert(ok, fmt.tprintf("the X11 source: %s", VideoScreenOpenResult_error(&result)))
	store: VideoFrameStore
	VideoFrameStore_init(&store)
	defer VideoFrameStore_destroy(&store)
	key := VideoStreamKey{roomID = 1, userID = 1, kind = .Screen}
	loopback: VideoLoopback
	assert(
		VideoLoopback_open(
			&loopback,
			{kind = .Screen, targetKbps = 800, threads = 1},
			source,
			&store,
			key,
		),
		"expected the loopback",
	)
	defer VideoLoopback_close(&loopback)
	// Smaller and then larger than the size the encoder opened with.
	for size in ([?][2]int{{480, 320}, {320, 240}, {640, 480}}) {
		monitormock.setMode(monitor, size.x, size.y, {0, 0, size.x, size.y})
		encoded := 0
		for _ in 0 ..< 6 {
			if VideoLoopback_step(&loopback) == .Encoded {
				encoded += 1
			}
		}
		reader := VideoFrameStore_acquire(&store, key)
		assert(encoded > 0 && reader != nil, fmt.tprintf("%v: nothing encoded", size))
		defer VideoFrameSlot_release(reader)
		decoded, _ := VideoFrameSlot_latest(reader)
		assert(
			decoded != nil && decoded.width == size.x && decoded.height == size.y,
			fmt.tprintf("%v: the viewer has another size", size),
		)
	}
}

@(private = "file")
screenTestPortalReady :: proc(t: ^testing.T) -> bool {
	if !screenTestPrerequisite(t, portalmock.available(), "dbus-daemon with libdbus-1") {
		return false
	}
	loaded := screencast.pipewireLoad()
	if !loaded {
		log.warnf("screen capture wrapper: %s", screencast.pipewireLoadError())
	}
	what := "libhaychat-screencast.so (HAYCHAT_SCREENCAST_LIBRARY)"
	return screenTestPrerequisite(t, loaded, what)
}

// screen:portal's open: the portal's answers reach the result (restore token, source type,
// cursor), the PipeWire socket goes to the stream, and a stream that never sends a picture
// fails the open with a reason instead of hanging. A cancelled picker is Cancelled.
@(test)
testVideoScreenPortalOpenReportsThePortalAndAStreamWithoutPictures :: proc(t: ^testing.T) {
	if !screenTestPortalReady(t) {
		return
	}
	config := portalmock.CONFIG_DEFAULT
	config.sourceType = 2
	bus: portalmock.Bus
	ok, reason := portalmock.start(&bus, config)
	assert(ok, fmt.tprintf("the mock portal did not start: %s", reason))
	silentbus.cleanUpAfter(t, bus.socket, bus.daemon.pid)
	defer portalmock.stop(&bus)

	result: VideoScreenOpenResult
	_, opened := videoOpenScreenPortal(
		{
			busAddress = bus.address,
			persist = true,
			restoreToken = "old-token",
			fps = 15,
			paced = true,
			firstFrameTimeoutMS = 300,
		},
		&result,
	)
	assert(!opened && result.status == .Failed, fmt.tprintf("want Failed, got %v", result.status))
	assert(
		strings.contains(VideoScreenOpenResult_error(&result), "no picture"),
		fmt.tprintf(
			"want the missing picture as the reason, got %q",
			VideoScreenOpenResult_error(&result),
		),
	)
	assert(VideoScreenOpenResult_restoreToken(&result) == "token-1", "the new token is reported")
	assert(result.sourceType == .Window && result.cursorEmbedded, "a window, cursor embedded")
	record := portalmock.snapshot(&bus)
	assert(portalmock.Record_restoreToken(&record) == "old-token", "the saved token was sent")
	assert(record.openRemoteCalls == 1, "the remote went to the stream")
	start := time.tick_now()
	for portalmock.snapshot(&bus).sessionCloseCalls == 0 &&
	    time.tick_since(start) < 3 * time.Second {
		time.sleep(5 * time.Millisecond)
	}
	assert(portalmock.snapshot(&bus).sessionCloseCalls == 1, "the failed share closes its session")
}

@(test)
testVideoScreenPortalOpenReportsACancelledPicker :: proc(t: ^testing.T) {
	if !screenTestPortalReady(t) {
		return
	}
	config := portalmock.CONFIG_DEFAULT
	config.startResponse = 1
	bus: portalmock.Bus
	ok, reason := portalmock.start(&bus, config)
	assert(ok, fmt.tprintf("the mock portal did not start: %s", reason))
	silentbus.cleanUpAfter(t, bus.socket, bus.daemon.pid)
	defer portalmock.stop(&bus)
	result: VideoScreenOpenResult
	_, opened := videoOpenScreenPortal({busAddress = bus.address, persist = true}, &result)
	assert(
		!opened && result.status == .Cancelled,
		fmt.tprintf("want Cancelled, got %v", result.status),
	)
	assert(VideoScreenOpenResult_restoreToken(&result) == "", "no token from a cancelled share")
}

@(private = "file")
ScreenTestCancel :: struct {
	address: string,
	cancel:  bool,
	result:  VideoScreenOpenResult,
	opened:  bool,
}

@(private = "file")
screenTestCancelOpen :: proc(data: rawptr) {
	temp: runtime.Default_Temp_Allocator
	runtime.default_temp_allocator_init(&temp, 4096, context.allocator)
	defer runtime.default_temp_allocator_destroy(&temp)
	context.temp_allocator = runtime.default_temp_allocator(&temp)
	run := (^ScreenTestCancel)(data)
	source: VideoSource
	source, run.opened = videoOpenScreenPortal(
		{busAddress = run.address, cancel = &run.cancel},
		&run.result,
	)
	if run.opened {
		VideoSource_close(&source)
	}
}

// Cancelling while the stream waits for its first picture ends the open as Cancelled.
@(test)
testVideoScreenPortalOpenCancelsWhileWaitingForThePicture :: proc(t: ^testing.T) {
	if !screenTestPortalReady(t) {
		return
	}
	bus: portalmock.Bus
	ok, reason := portalmock.start(&bus, portalmock.CONFIG_DEFAULT)
	assert(ok, fmt.tprintf("the mock portal did not start: %s", reason))
	silentbus.cleanUpAfter(t, bus.socket, bus.daemon.pid)
	defer portalmock.stop(&bus)
	run := new(ScreenTestCancel)
	defer free(run)
	run.address = bus.address
	worker := thread.create_and_start_with_data(run, screenTestCancelOpen, context)
	start := time.tick_now()
	for portalmock.snapshot(&bus).openRemoteCalls == 0 && time.tick_since(start) < 3 * time.Second {
		time.sleep(5 * time.Millisecond)
	}
	time.sleep(50 * time.Millisecond)
	sync.atomic_store(&run.cancel, true)
	thread.join(worker)
	thread.destroy(worker)
	assert(
		!run.opened && run.result.status == .Cancelled,
		fmt.tprintf("want Cancelled, got %v", run.result.status),
	)
}
