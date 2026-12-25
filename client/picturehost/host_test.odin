#+build linux amd64, windows amd64
#+test
package picturehost

// The client's side of the pipe with real processes, on Linux and Windows. What only one of them
// has, and its lock-down, is in host_*_test.odin. The decoders are in the folder that
// HAYCHAT_PICTURE_TEST_DECODERS names:
//   haychat-picture-decoder   the ordinary one
//   test-attempts             misbehaves when a "picture" asks for it
//                             (picture-decoder/attempts.odin)
//   test-no-lockdown          Linux: never locks itself down
// On Linux check.sh builds them. On Windows nothing runs these tests by itself:
// dev/windows-picture-check.sh does, in the virtual machine.
//
// Without the folder, or for WebP without libwebp, the tests skip; HAYCHAT_REQUIRE_PICTURE_TESTS=1
// makes that a failure.

import decoder "../../picture-decoder"
import "../picture"
import "core:compress/deflate"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

@(private)
PROGRAM_SUFFIX :: ".exe" when ODIN_OS == .Windows else ""

@(private)
DECODERS_ENV :: "HAYCHAT_PICTURE_TEST_DECODERS"
@(private)
ORDINARY :: picture.PROGRAM_NAME
@(private)
ATTEMPTS :: "test-attempts"
@(private)
NO_LOCKDOWN :: "test-no-lockdown"

// Long enough for a decoder on a busy machine.
@(private)
PATIENCE :: 60 * time.Second

@(private)
testsAreRequired :: proc() -> bool {
	return os.get_env("HAYCHAT_REQUIRE_PICTURE_TESTS", context.temp_allocator) == "1"
}

@(private)
decoderFor :: proc(t: ^testing.T, name: string) -> (path: string, ok: bool) {
	folder := os.get_env(DECODERS_ENV, context.temp_allocator)
	if folder == "" {
		testing.expect(t, !testsAreRequired(), DECODERS_ENV + " is not set")
		return "", false
	}
	file := strings.concatenate({name, PROGRAM_SUFFIX}, context.temp_allocator)
	path, _ = os.join_path({folder, file}, context.temp_allocator)
	return path, true
}

@(private)
TestHost :: struct {
	using host: Host,
	woken:      sync.Sema,
}

@(private)
TestHost_init :: proc(test: ^TestHost, decoderPath: string, deadline := PATIENCE) {
	Host_init(
		&test.host,
		{
			wake = proc(userdata: rawptr) {
				sync.sema_post((^sync.Sema)(userdata))
			},
			wakeUserdata = &test.woken,
			measure = true,
			decoderPath = decoderPath,
			deadline = deadline,
		},
	)
}

@(private)
TestHost_result :: proc(t: ^testing.T, test: ^TestHost, loc := #caller_location) -> Result {
	started := time.tick_now()
	for time.tick_since(started) < PATIENCE {
		if result, ok := Host_take(&test.host); ok {
			return result
		}
		_ = sync.sema_wait_with_timeout(&test.woken, time.Second)
	}
	testing.expect(t, false, "no result came", loc = loc)
	return {outcome = .Unavailable}
}

@(private)
TestHost_show :: proc(
	t: ^testing.T,
	test: ^TestHost,
	file: []u8,
	box := 100,
	loc := #caller_location,
) -> Result {
	id := Host_submit(&test.host, {mode = .Show, file = file, boxWidth = box, boxHeight = box})
	result := TestHost_result(t, test, loc)
	testing.expect(t, result.id == id, "expected this job's result", loc = loc)
	return result
}

@(private)
TestHost_expectOwnPictures :: proc(t: ^testing.T, test: ^TestHost, loc := #caller_location) {
	file: []u8 = #load("../../picture-decoder/testdata/png-rgba.png")
	expected: []u8 = #load("../../picture-decoder/testdata/png-rgba.rgba")
	result := TestHost_show(t, test, file, loc = loc)
	defer delete(result.pixels)
	testing.expectf(t, result.outcome == .Shown, "own picture: %v", result.outcome, loc = loc)
	testing.expect(t, slice.equal(result.pixels, expected), "expected its pixels", loc = loc)
}

@(private)
attemptFile :: proc(attempt: decoder.Attempt, length := decoder.ATTEMPT_BYTES) -> []u8 {
	file := make([]u8, length, context.temp_allocator)
	copy(file, decoder.ATTEMPT_PREFIX)
	file[len(decoder.ATTEMPT_PREFIX)] = u8(attempt)
	return file
}

// A copy of a decoder under a name that only this test of this run has, so that it can count
// its processes. The kernel keeps 15 bytes of a name.
@(private)
ownDecoder :: proc(t: ^testing.T, kind, use: string) -> (path, name: string, ok: bool) {
	original := decoderFor(t, kind) or_return
	folder, err := os.make_directory_temp("", "haychat-picture-test-*", context.temp_allocator)
	testing.expect(t, err == nil, "expected a folder of its own")
	name = fmt.tprintf("hc%d%s%s", os.get_pid(), use, PROGRAM_SUFFIX)
	path, _ = os.join_path({folder, name}, context.temp_allocator)
	copyProgram(t, original, path)
	return path, name, true
}

@(private)
removeDecoder :: proc(path: string) {
	folder, _ := os.split_path(path)
	_ = os.remove(path)
	_ = os.remove(strings.trim_right(folder, "/\\"))
}

@(test)
testShowsPicturesInAProcess :: proc(t: ^testing.T) {
	path, ok := decoderFor(t, ORDINARY)
	if !ok {
		return
	}
	test: TestHost
	TestHost_init(&test, path)
	defer Host_destroy(&test.host)
	TestHost_expectOwnPictures(t, &test)
	status, webP := Host_status(&test.host)
	testing.expectf(t, status == .Ready, "status %v", status)
	testing.expect(t, webP != 0 || !testsAreRequired(), "libwebp.so.7 is missing")

	file: []u8 = #load("../../picture-decoder/testdata/webp-lossy.webp")
	if webP == 0 {
		result := TestHost_show(t, &test, file)
		testing.expectf(t, result.outcome == .MissingLibrary, "without it: %v", result.outcome)
		file = #load("../../picture-decoder/testdata/png-rgb.png")
	}
	result := TestHost_show(t, &test, file, 16)
	format := webP == 0 ? picture.Format.PNG : .WebP
	testing.expectf(t, result.outcome == .Shown && result.format == format, "%v", result.outcome)
	testing.expect(t, result.realWidth == 32 && result.realHeight == 24, "expected 32 x 24")
	testing.expect(t, result.width == 16 && result.height == 12, "expected 16 x 12")
	testing.expect(t, len(result.pixels) == 16 * 12 * 4, "expected all pixels")
	testing.expect(t, result.usage.memoryBytes > 0, "expected the memory in use")
	delete(result.pixels)

	result = TestHost_show(t, &test, transmute([]u8)string("<svg/>"))
	testing.expectf(t, result.outcome == .NotAPicture, "SVG: %v", result.outcome)
	result = TestHost_show(t, &test, nil)
	testing.expectf(t, result.outcome == .Failed, "nothing: %v", result.outcome)
}

// Windows still lists a process for a millisecond or two after its end.
@(private)
processesLeft :: proc(t: ^testing.T, name: string, loc := #caller_location) -> (count: int) {
	for _ in 0 ..< 20 {
		count = countProcesses(t, name, loc)
		if count == 0 {
			return
		}
		time.sleep(10 * time.Millisecond)
	}
	return
}

// The rest of section 3's table: every ending is quick, leaves no process, and the next
// picture shows.
@(test)
testMisbehavingDecoderHarmsOnlyItsPicture :: proc(t: ^testing.T) {
	path, name, ok := ownDecoder(t, ATTEMPTS, "m")
	if !ok {
		return
	}
	defer removeDecoder(path)
	SHORT :: 700 * time.Millisecond
	test: TestHost
	TestHost_init(&test, path, SHORT)
	defer Host_destroy(&test.host)
	expected := [?]struct {
		attempt: decoder.Attempt,
		outcome: Outcome,
	} {
		{.Call32Bit, .Crashed},
		{.BadWrite, .Crashed},
		{.IndexOutOfBounds, .Crashed},
		{.EndlessRecursion, .Crashed},
		{.EndWhileFileIsWritten, .Crashed},
		{.Flood, .Crashed},
		{.FalseSizeAndFlood, .Crashed},
		{.EndlessLoop, .TimedOut},
		{.OneByteThenNothing, .TimedOut},
		{.NeverReadFile, .TimedOut},
	}
	for test_ in expected {
		if test_.attempt == .Call32Bit && ODIN_OS != .Linux {
			continue
		}
		large := test_.attempt == .NeverReadFile || test_.attempt == .EndWhileFileIsWritten
		file := attemptFile(test_.attempt, large ? 2 << 20 : decoder.ATTEMPT_BYTES)
		result := TestHost_show(t, &test, file)
		testing.expectf(
			t,
			result.outcome == test_.outcome && result.pixels == nil,
			"%v: %v, not %v",
			test_.attempt,
			result.outcome,
			test_.outcome,
		)
		if test_.outcome == .TimedOut {
			testing.expectf(
				t,
				result.usage.duration >= SHORT,
				"%v ended after %v",
				test_.attempt,
				result.usage.duration,
			)
		}
		testing.expectf(t, processesLeft(t, name) == 0, "%v left its process", test_.attempt)
	}
	TestHost_expectOwnPictures(t, &test)

	// An animation whose pictures take no time.
	job := Job {
		mode      = .Play,
		file      = attemptFile(.PicturesWithoutTime),
		boxWidth  = 9,
		boxHeight = 9,
	}
	_ = Host_submit(&test.host, job)
	result := TestHost_result(t, &test)
	testing.expectf(t, result.outcome == .Crashed, "without time: %v", result.outcome)
	testing.expect(t, result.pixels == nil, "expected no pixels")

	// One that claims to be of another version cannot turn pictures off: the check knows better.
	for _ in 0 ..< 3 {
		result = TestHost_show(t, &test, attemptFile(.OtherVersion))
		testing.expectf(t, result.outcome == .Crashed, "other version: %v", result.outcome)
	}
	TestHost_expectOwnPictures(t, &test)
	status, webP := Host_status(&test.host)
	testing.expectf(t, status == .Ready, "status %v", status)
	testing.expect(t, webP != 0 || !testsAreRequired(), "expected libwebp's version again")
	testing.expect(t, processesLeft(t, name) == 0, "expected no process left")
}

// Programs that are no decoder of ours.
@(private)
StandIn :: enum u8 {
	OtherVersion, // answers everything with a version of 127
	Silent, // ends without an answer
	Refused, // says that it could not be locked down
	Nonsense, // never stops writing
}

@(test)
testCheckTurnsPicturesOff :: proc(t: ^testing.T) {
	if _, ok := decoderFor(t, ATTEMPTS); !ok {
		return
	}
	folder, err := os.make_directory_temp("", "haychat-picture-test-*", context.temp_allocator)
	testing.expect(t, err == nil, "expected a folder")
	defer os.remove(folder)
	missing, _ := os.join_path({folder, "missing"}, context.temp_allocator)
	expectNoPictures(t, missing, .DecoderMissing)
	statuses := [StandIn]Status {
		.OtherVersion = .OtherVersion,
		.Silent       = .CheckFailed,
		.Refused      = .NotLockedDown,
		.Nonsense     = .CheckFailed,
	}
	for status, standIn in statuses {
		path := makeStandIn(t, folder, standIn)
		expectNoPictures(t, path, status)
		os.remove(path)
	}
}

@(private)
expectNoPictures :: proc(
	t: ^testing.T,
	path: string,
	expected: Status,
	platform: Platform = {},
	loc := #caller_location,
) {
	test: TestHost
	TestHost_init(&test, path)
	test.platform = platform
	defer Host_destroy(&test.host)
	before, _ := Host_status(&test.host)
	testing.expect(t, before == .NotChecked, "expected no check before anybody asks", loc = loc)
	result := TestHost_show(t, &test, #load("../../picture-decoder/testdata/png-rgba.png"))
	testing.expectf(
		t,
		result.outcome == .Unavailable && result.pixels == nil,
		"%s: %v",
		path,
		result.outcome,
		loc = loc,
	)
	status, _ := Host_status(&test.host)
	testing.expectf(t, status == expected, "%s: %v", path, status, loc = loc)
}

@(test)
testPlaysGIFsInAProcess :: proc(t: ^testing.T) {
	path, name, ok := ownDecoder(t, ORDINARY, "p")
	if !ok {
		return
	}
	defer removeDecoder(path)
	test: TestHost
	TestHost_init(&test, path)
	defer Host_destroy(&test.host)
	test.nextDeadline = time.Second
	file: []u8 = #load("../../picture-decoder/testdata/gif-background.gif")
	expected: []u8 = #load("../../picture-decoder/testdata/gif-background.rgba")
	id := Host_submit(&test.host, {mode = .Play, file = file, boxWidth = 64, boxHeight = 64})
	bytes := 32 * 24 * 4
	processor: time.Duration
	// Twice around its four pictures and one more.
	for index in 0 ..< 9 {
		if index > 0 {
			Host_next(&test.host, id)
		}
		result := TestHost_result(t, &test)
		defer delete(result.pixels)
		testing.expectf(t, result.id == id && result.outcome == .Shown, "%v", result.outcome)
		testing.expectf(t, result.animated && result.delayMS == 80, "%d ms", result.delayMS)
		processor += result.processor
		testing.expectf(
			t,
			slice.equal(result.pixels, expected[index % 4 * bytes:][:bytes]),
			"picture %d is another one",
			index,
		)
		if result.outcome != .Shown {
			return // there will be no other
		}
	}
	// Each says what it took since the one before, which may be nothing: some wait in the pipe.
	limit := PLAY_PROCESSOR_SECONDS * time.Second
	// Windows counts in steps that are longer than these small pictures take.
	least := time.Duration(ODIN_OS == .Windows ? 0 : 1)
	testing.expectf(t, processor >= least && processor < limit, "they took %v", processor)
	// It waits for as long as nobody asks, and ends when told to.
	testing.expect(t, countProcesses(t, name) == 1, "expected one process for all pictures")
	time.sleep(test.nextDeadline + 300 * time.Millisecond)
	_, early := Host_take(&test.host)
	testing.expect(t, !early, "expected nothing without asking")
	Host_next(&test.host, id)
	result := TestHost_result(t, &test)
	testing.expectf(t, result.outcome == .Shown, "after a pause: %v", result.outcome)
	delete(result.pixels)
	Host_cancel(&test.host, id)
	result = TestHost_result(t, &test)
	testing.expectf(t, result.id == id && result.outcome == .Cancelled, "%v", result.outcome)
	testing.expect(t, processesLeft(t, name) == 0, "expected no process left")

	// Only GIFs play.
	other: []u8 = #load("../../picture-decoder/testdata/png-rgb.png")
	_ = Host_submit(&test.host, {mode = .Play, file = other, boxWidth = 64, boxHeight = 64})
	result = TestHost_result(t, &test)
	testing.expectf(t, result.outcome == .Failed, "playing a PNG: %v", result.outcome)
}

// Two pictures of one pixel in 4 megapixels, which are all scaled down again for each.
@(private)
makeSlowGIF :: proc() -> []u8 {
	file := make([dynamic]u8, context.temp_allocator)
	append(&file, "GIF89a\xd0\x07\xd0\x07\x80\x00\x00\x00\x00\x00\xff\xff\xff")
	for _ in 0 ..< 2 {
		append(&file, "\x2c\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02\x4c\x01\x00")
	}
	append(&file, 0x3b)
	return file[:]
}

// As large, and each picture brings the one before it back first, from a second canvas that is made
// for that. Two pictures of 100 ms.
@(private)
makeLargeGIF :: proc() -> []u8 {
	file := make([dynamic]u8, context.temp_allocator)
	append(&file, "GIF89a\xd0\x07\xd0\x07\x80\x00\x00\x00\x00\x00\xff\xff\xff")
	for _ in 0 ..< 2 {
		append(&file, "\x21\xf9\x04\x0c\x0a\x00\x00\x00")
		append(&file, "\x2c\x00\x00\x00\x00\xd0\x07\xd0\x07\x00\x02\x02\x4c\x01\x00")
	}
	append(&file, 0x3b)
	return file[:]
}

@(private)
appendBig :: proc(file: ^[dynamic]u8, value, count: int) {
	for index := count - 1; index >= 0; index -= 1 {
		append(file, u8(value >> uint(index * 8)))
	}
}

// 4000 x 4000, black, 16 bits for each of four channels: 128 MB of rows in less than 1 MB.
@(private)
makePNGBomb :: proc() -> []u8 {
	SIDE :: 4000
	zeros := make([]u8, SIDE * (1 + SIDE * 8))
	defer delete(zeros)
	data := make([dynamic]u8, context.temp_allocator)
	_ = deflate.compress_zlib(&data, zeros)

	appendChunk :: proc(file: ^[dynamic]u8, kind: string, content: []u8) {
		appendBig(file, len(content), 4)
		start := len(file)
		append(file, kind)
		append(file, ..content)
		appendBig(file, int(hash.crc32(file[start:])), 4)
	}
	header := make([dynamic]u8, context.temp_allocator)
	appendBig(&header, SIDE, 4)
	appendBig(&header, SIDE, 4)
	append(&header, 16, 6, 0, 0, 0)
	file := make([dynamic]u8, context.temp_allocator)
	append(&file, "\x89PNG\r\n\x1a\n")
	appendChunk(&file, "IHDR", header[:])
	appendChunk(&file, "IDAT", data[:])
	appendChunk(&file, "IEND", nil)
	return file[:]
}

// A progressive JPEG of 25 megapixels with 15,000 scans that each say "nothing changes here"
// in a few bytes, and that each make a decoder walk over the whole picture.
@(private)
makeManyScanJPEG :: proc() -> []u8 {
	SIDE :: 5000
	SCANS :: 15_000
	BLOCKS :: (SIDE / 8) * (SIDE / 8)
	file := make([dynamic]u8, context.temp_allocator)
	append(&file, "\xff\xd8\xff\xdb\x00\x43\x00")
	for _ in 0 ..< 64 {
		append(&file, 1)
	}
	append(&file, "\xff\xc2\x00\x0b\x08")
	appendBig(&file, SIDE, 2)
	appendBig(&file, SIDE, 2)
	append(&file, "\x01\x01\x11\x00")
	appendTable :: proc(file: ^[dynamic]u8, class: u8, symbol: u8) {
		append(file, 0xff, 0xc4, 0, 20, class, 1) // one code of one bit
		for _ in 0 ..< 15 {
			append(file, 0)
		}
		append(file, symbol)
	}
	appendTable(&file, 0x00, 0) // DC: no difference
	appendTable(&file, 0x10, 0xe0) // AC: the next 16384 blocks and more are done
	append(&file, "\xff\xda\x00\x08\x01\x01\x00\x00\x00\x00")
	for _ in 0 ..< (BLOCKS + 7) / 8 {
		append(&file, 0)
	}
	scan := make([dynamic]u8, context.temp_allocator)
	append(&scan, "\xff\xda\x00\x08\x01\x01\x00\x01\x3f\x00")
	// The code 0 and 14 zero bits: 16384 blocks. Eight of them are 15 whole bytes.
	for _ in 0 ..< (BLOCKS / 16384 + 8) / 8 * 15 {
		append(&scan, 0)
	}
	for _ in 0 ..< SCANS {
		append(&file, ..scan[:])
	}
	append(&file, "\xff\xd9")
	return file[:]
}

// Small files that ask for as much work or memory as they can: over in time, inside the
// memory class, and the next picture shows.
@(test)
testHostileFilesEndInTime :: proc(t: ^testing.T) {
	path, ok := decoderFor(t, ORDINARY)
	if !ok {
		return
	}
	SHORT :: 1500 * time.Millisecond
	test: TestHost
	TestHost_init(&test, path, SHORT)
	defer Host_destroy(&test.host)
	TestHost_expectOwnPictures(t, &test)

	scans := makeManyScanJPEG()
	testing.expectf(t, len(scans) < 1 << 20, "%d bytes", len(scans))
	result := TestHost_show(t, &test, scans)
	delete(result.pixels)
	testing.expectf(t, result.outcome == .TimedOut, "many scans: %v", result.outcome)

	bomb := makePNGBomb()
	testing.expectf(t, len(bomb) < 1 << 20, "%d bytes", len(bomb))
	result = TestHost_show(t, &test, bomb)
	delete(result.pixels)
	testing.expectf(t, result.usage.duration < SHORT + time.Second, "%v", result.usage.duration)
	limit := picture.MODE_MEMORY_BYTES[.Show] + 32 << 20
	testing.expectf(t, result.usage.memoryBytes < limit, "%d bytes", result.usage.memoryBytes)
	TestHost_expectOwnPictures(t, &test)
}

// Two at once, the urgent ones first, and every job ends exactly once.
@(test)
testRunsJobsInOrder :: proc(t: ^testing.T) {
	path, ok := decoderFor(t, ATTEMPTS)
	if !ok {
		return
	}
	test: TestHost
	TestHost_init(&test, path)
	defer Host_destroy(&test.host)
	TestHost_expectOwnPictures(t, &test) // the check is done
	busy: [SHOW_SLOTS]JobID
	for &id in busy {
		id = Host_submit(
			&test.host,
			{
				mode = .Show,
				file = attemptFile(.EndlessLoop),
				boxWidth = 9,
				boxHeight = 9,
				priority = 9,
			},
		)
	}
	file: []u8 = #load("../../picture-decoder/testdata/png-rgb.png")
	job := Job {
		mode      = .Show,
		file      = file,
		boxWidth  = 9,
		boxHeight = 9,
	}
	low := Host_submit(&test.host, job)
	job.priority = 5
	high := Host_submit(&test.host, job)
	secondHigh := Host_submit(&test.host, job)
	dropped := Host_submit(&test.host, job)
	Host_cancel(&test.host, dropped)
	result := TestHost_result(t, &test)
	testing.expectf(t, result.id == dropped && result.outcome == .Cancelled, "%v", result)
	Host_cancel(&test.host, busy[0]) // makes room for one after the other
	result = TestHost_result(t, &test)
	testing.expectf(t, result.id == busy[0] && result.outcome == .Cancelled, "%v", result.outcome)
	for wanted in ([?]JobID{high, secondHigh, low}) {
		result = TestHost_result(t, &test)
		testing.expectf(t, result.id == wanted, "job %d, not %d", result.id, wanted)
		testing.expectf(t, result.outcome == .Shown, "%v", result.outcome)
		delete(result.pixels)
	}
	// The other endless one ends with the host.
}

// After Ctrl-Z and `fg` every deadline has passed on the clock, but no decoder is to blame.
@(test)
testDeadlinesMoveWhenTheClientStood :: proc(t: ^testing.T) {
	now := time.tick_now()
	processes := [1]Process{{deadline = time.tick_add(now, 3 * time.Second)}}
	left := proc(from: time.Tick, process: Process) -> time.Duration {
		return time.tick_diff(from, process.deadline)
	}
	extendDeadlines(processes[:], 3500 * time.Millisecond, 3 * time.Second)
	testing.expect(t, left(now, processes[0]) == 3 * time.Second, "a little late is not stopped")
	extendDeadlines(processes[:], 60 * time.Second, 3 * time.Second)
	testing.expect(t, left(now, processes[0]) == 63 * time.Second, "expected the pause added")
}
