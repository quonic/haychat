#+build linux amd64
#+test
package picturehost

// The decoder's lock-down and the client's side of the pipe, with real processes. check.sh
// builds three decoders and names their folder in HAYCHAT_PICTURE_TEST_DECODERS:
//   haychat-picture-decoder   the ordinary one
//   test-attempts             misbehaves when a "picture" asks for it
//                             (picture-decoder/attempts_linux_amd64.odin)
//   test-no-lockdown          never locks itself down
// Without the folder, or for WebP without libwebp, the tests skip; HAYCHAT_REQUIRE_PICTURE_TESTS=1
// makes that a failure.

import decoder "../../picture-decoder"
import "../picture"
import "base:runtime"
import "core:compress/deflate"
import "core:fmt"
import "core:hash"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:sys/posix"
import "core:testing"
import "core:time"

@(private = "file")
DECODERS_ENV :: "HAYCHAT_PICTURE_TEST_DECODERS"
@(private = "file")
ORDINARY :: picture.PROGRAM_NAME
@(private = "file")
ATTEMPTS :: "test-attempts"
@(private = "file")
NO_LOCKDOWN :: "test-no-lockdown"

// Long enough for a decoder on a busy machine.
@(private = "file")
PATIENCE :: 60 * time.Second

@(private = "file")
testsAreRequired :: proc() -> bool {
	return os.get_env("HAYCHAT_REQUIRE_PICTURE_TESTS", context.temp_allocator) == "1"
}

@(private = "file")
decoderFor :: proc(t: ^testing.T, name: string) -> (path: string, ok: bool) {
	folder := os.get_env(DECODERS_ENV, context.temp_allocator)
	if folder == "" {
		testing.expect(t, !testsAreRequired(), DECODERS_ENV + " is not set")
		return "", false
	}
	path, _ = os.join_path({folder, name}, context.temp_allocator)
	return path, true
}

@(private = "file")
TestHost :: struct {
	using host: Host,
	woken:      sync.Sema,
}

@(private = "file")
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

@(private = "file")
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

@(private = "file")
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

@(private = "file")
TestHost_expectOwnPictures :: proc(t: ^testing.T, test: ^TestHost, loc := #caller_location) {
	file: []u8 = #load("../../picture-decoder/testdata/png-rgba.png")
	expected: []u8 = #load("../../picture-decoder/testdata/png-rgba.rgba")
	result := TestHost_show(t, test, file, loc = loc)
	defer delete(result.pixels)
	testing.expectf(t, result.outcome == .Shown, "own picture: %v", result.outcome, loc = loc)
	testing.expect(t, slice.equal(result.pixels, expected), "expected its pixels", loc = loc)
}

@(private = "file")
attemptFile :: proc(attempt: decoder.Attempt, length := decoder.ATTEMPT_BYTES) -> []u8 {
	file := make([]u8, length, context.temp_allocator)
	copy(file, decoder.ATTEMPT_PREFIX)
	file[len(decoder.ATTEMPT_PREFIX)] = u8(attempt)
	return file
}

// How many processes run a program of this name, which only one test has (ownDecoder). Not by
// /proc/PID/exe: nobody may read that of a decoder that locked itself down.
@(private = "file")
countProcesses :: proc(t: ^testing.T, name: string, loc := #caller_location) -> int {
	command := `cat /proc/[0-9]*/comm 2>/dev/null | grep -cx "$1"`
	_, output, _, err := os.process_exec(
		{command = {"/bin/sh", "-c", command, "sh", name}},
		context.temp_allocator,
	)
	count, ok := strconv.parse_int(strings.trim_space(string(output)), 10)
	testing.expectf(t, err == nil && ok, "cannot count processes: %v", err, loc = loc)
	return count
}

// Runs a shell command that makes a program. When this process writes one itself, a child that
// another test starts at that moment inherits the open file, and until that child runs its own
// program the kernel refuses to start this one ("text file busy").
@(private = "file")
makeProgram :: proc(t: ^testing.T, command, first, path: string, loc := #caller_location) {
	state, _, _, err := os.process_exec(
		{command = {"/bin/sh", "-c", command, "sh", first, path}},
		context.temp_allocator,
	)
	testing.expectf(t, err == nil && state.exit_code == 0, "%s: %v", path, err, loc = loc)
}

@(private = "file")
makeScript :: proc(t: ^testing.T, content, path: string, loc := #caller_location) {
	makeProgram(t, `printf %s "$1" > "$2" && chmod 700 "$2"`, content, path, loc)
}

// A copy of a decoder under a name that only this test of this run has, so that it can count
// its processes. The kernel keeps 15 bytes of a name.
@(private = "file")
ownDecoder :: proc(t: ^testing.T, kind, use: string) -> (path, name: string, ok: bool) {
	original := decoderFor(t, kind) or_return
	folder, err := os.make_directory_temp("", "haychat-picture-test-*", context.temp_allocator)
	testing.expect(t, err == nil, "expected a folder of its own")
	name = fmt.tprintf("hc%d%s", os.get_pid(), use)
	path, _ = os.join_path({folder, name}, context.temp_allocator)
	makeProgram(t, `cp "$1" "$2"`, original, path)
	return path, name, true
}

@(private = "file")
removeDecoder :: proc(path: string) {
	folder, _ := os.split_path(path)
	_ = os.remove(path)
	_ = os.remove(strings.trim_suffix(folder, "/"))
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

// Each attempt gets the error the lock-down gives, and the picture that follows still shows.
@(test)
testLockedDownDecoderReachesNothing :: proc(t: ^testing.T) {
	path, ok := decoderFor(t, ATTEMPTS)
	if !ok {
		return
	}
	test: TestHost
	TestHost_init(&test, path)
	defer Host_destroy(&test.host)
	for attempt in decoder.Attempt.OpenFile ..= decoder.Attempt.GrowingStack {
		result := TestHost_show(t, &test, attemptFile(attempt))
		defer delete(result.pixels)
		if result.outcome != .Shown {
			testing.expectf(t, false, "%v: %v", attempt, result.outcome)
			continue
		}
		err := linux.Errno((^u32)(raw_data(result.pixels))^)
		testing.expectf(t, err == .ENOSYS, "%v: %v", attempt, err)
	}

	limit := picture.MODE_MEMORY_BYTES[.Show]
	for attempt in ([?]decoder.Attempt{.SparseMapping, .AllocateForEver}) {
		result := TestHost_show(t, &test, attemptFile(attempt))
		defer delete(result.pixels)
		if result.outcome != .Shown {
			testing.expectf(t, false, "%v: %v", attempt, result.outcome)
			continue
		}
		bytes := int((^u32)(raw_data(result.pixels))^) << 20
		testing.expectf(t, bytes > 0 && bytes <= limit, "%v got %d bytes", attempt, bytes)
		testing.expectf(
			t,
			result.usage.memoryBytes > 0 && result.usage.memoryBytes < limit + 32 << 20,
			"%v used %d bytes",
			attempt,
			result.usage.memoryBytes,
		)
		testing.expectf(
			t,
			result.usage.pageTableBytes < 4 << 20,
			"%v used %d bytes of page tables",
			attempt,
			result.usage.pageTableBytes,
		)
	}
	TestHost_expectOwnPictures(t, &test)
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
		testing.expectf(t, countProcesses(t, name) == 0, "%v left its process", test_.attempt)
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
	testing.expect(t, countProcesses(t, name) == 0, "expected no process left")
}

// HayChat is updated while it runs: the decoder on disk is another version's from then on.
@(test)
testNoticesAnotherVersionWhileRunning :: proc(t: ^testing.T) {
	path, _, ok := ownDecoder(t, ORDINARY, "v")
	if !ok {
		return
	}
	defer removeDecoder(path)
	test: TestHost
	TestHost_init(&test, path)
	defer Host_destroy(&test.host)
	TestHost_expectOwnPictures(t, &test)
	other := strings.concatenate({path, ".new"}, context.temp_allocator)
	makeScript(t, OTHER_VERSION_SCRIPT, other)
	testing.expect(t, os.rename(other, path) == nil, "expected the program replaced")
	file: []u8 = #load("../../picture-decoder/testdata/png-rgba.png")
	// Not .Crashed for the first either: nobody may hold an update against a picture.
	for which in ([?]string{"first", "second"}) {
		result := TestHost_show(t, &test, file)
		testing.expectf(t, result.outcome == .Unavailable, "the %s: %v", which, result.outcome)
	}
	status, _ := Host_status(&test.host)
	testing.expectf(t, status == .OtherVersion, "status %v", status)
}

// A decoder without the host's thread around it, for a look at the process itself. It is given an
// attempt and has locked itself down once it has sent its first byte.
@(private = "file")
startAttempt :: proc(t: ^testing.T, path: string, attempt: decoder.Attempt) -> (process: Process) {
	environment: Environment
	file := attemptFile(attempt)
	err := Process_start(
		&process,
		strings.clone_to_cstring(path, context.temp_allocator),
		&environment,
		{job = {mode = .Show, file = file, boxWidth = 9, boxHeight = 9}},
		PATIENCE,
	)
	testing.expectf(t, err == .NONE, "%s: %v", path, err)
	return
}

@(private = "file")
waitFor :: proc(process: ^Process, done: proc(process: ^Process, event: Event) -> bool) -> bool {
	for time.tick_since(process.started) < PATIENCE {
		event, _ := Process_step(process)
		if done(process, event) {
			return true
		}
		time.sleep(time.Millisecond)
	}
	return false
}

// The number of a system call means another one to the kernel's entry for 32-bit programs, where
// the filter's list would let a program start. The filter ends the process for it.
@(test)
testFilterEndsA32BitCall :: proc(t: ^testing.T) {
	path, ok := decoderFor(t, ATTEMPTS)
	if !ok {
		return
	}
	process := startAttempt(t, path, .Call32Bit)
	ended := waitFor(&process, proc(process: ^Process, event: Event) -> bool {
		return event == .Ended
	})
	_, ending := Process_end(&process, false)
	testing.expectf(t, ended && ending.signal == .SIGSYS, "%v, %v", ended, ending)
}

@(private = "file")
readProcessFile :: proc(t: ^testing.T, pid: linux.Pid, name: string) -> string {
	path := fmt.tprintf("/proc/%d/%s", int(pid), name)
	content, err := os.read_entire_file(path, context.temp_allocator)
	testing.expectf(t, err == nil, "%s: %v", path, err)
	return string(content)
}

// Waits until the file contains the text, or for "" until the process is gone.
@(private = "file")
waitForProcessFile :: proc(pid: linux.Pid, name, text: string) -> bool {
	path := fmt.tprintf("/proc/%d/%s", int(pid), name)
	for started := time.tick_now(); time.tick_since(started) < PATIENCE; {
		content, err := os.read_entire_file(path, context.temp_allocator)
		if text == "" ? err != nil : strings.contains(string(content), text) {
			return true
		}
		time.sleep(time.Millisecond)
	}
	return false
}

// What the kernel says about a decoder that has locked itself down. Most of it stops something the
// filter stops as well, so an attempt would not notice when it is missing.
@(test)
testKernelKnowsTheLockDown :: proc(t: ^testing.T) {
	path, ok := decoderFor(t, ATTEMPTS)
	open, openOK := decoderFor(t, NO_LOCKDOWN)
	if !ok || !openOK {
		return
	}
	process := startAttempt(t, path, .OneByteThenNothing)
	defer Process_end(&process, false)
	locked := waitFor(&process, proc(process: ^Process, event: Event) -> bool {
		return process.readCount == 1
	})
	testing.expect(t, locked, "expected the first byte")

	limits := readProcessFile(t, process.pid, "limits")
	limitOf :: proc(limits, name: string) -> (soft, hard: string) {
		text := limits
		for line in strings.split_lines_iterator(&text) {
			if strings.has_prefix(line, name) {
				fields := strings.fields(line[len(name):], context.temp_allocator)
				if len(fields) >= 2 {
					return fields[0], fields[1]
				}
			}
		}
		return
	}
	for limit in ([?]struct {
			name, value: string,
		} {
			{"Max file size", "0"},
			{"Max core file size", "0"},
			{"Max processes", "0"},
			{"Max open files", "3"},
			{"Max stack size", "8388608"},
		}) {
		soft, hard := limitOf(limits, limit.name)
		good := soft == limit.value && hard == limit.value
		testing.expectf(t, good, "%s: %q, %q", limit.name, soft, hard)
	}
	soft, hard := limitOf(limits, "Max address space")
	bytes, isNumber := strconv.parse_int(soft, 10)
	most := picture.MODE_MEMORY_BYTES[.Show] + 64 << 20
	testing.expectf(t, isNumber && bytes < most && soft == hard, "memory: %q, %q", soft, hard)

	score := readProcessFile(t, process.pid, "oom_score_adj")
	testing.expectf(t, score == "1000\n", "the first to go when memory runs out: %q", score)
	status := readProcessFile(t, process.pid, "status")
	for line in ([?]string{"NoNewPrivs:\t1\n", "Seccomp:\t2\n", "Threads:\t1\n"}) {
		testing.expectf(t, strings.contains(status, line), "expected %q in %s", line, status)
	}
	group := int(posix.getpgid(posix.pid_t(process.pid)))
	testing.expectf(t, group == int(process.pid), "process group %d", group)

	// Nobody may look into it, and no crash is written to a disk (PR_SET_DUMPABLE). The other
	// decoder, which gave nothing up, shows that asking this way finds the difference.
	programOf :: proc(process: Process) -> (path: string, err: os.Error) {
		link := fmt.tprintf("/proc/%d/exe", int(process.pid))
		return os.read_link(link, context.temp_allocator)
	}
	_, err := programOf(process)
	testing.expect(t, err != nil, "expected the locked-down decoder closed to others")
	openProcess := startAttempt(t, open, .OneByteThenNothing)
	defer Process_end(&openProcess, false)
	program, openErr := programOf(openProcess)
	testing.expectf(t, openErr == nil && program == open, "the open one: %q, %v", program, openErr)
}

// A decoder that is busy when the client dies would notice no closed pipe.
@(test)
testDecoderEndsWithTheClient :: proc(t: ^testing.T) {
	expectEndsWithClient(t, startsLate = false)
}

// The same when the client dies before the decoder could ask to end with it.
@(test)
testDecoderEndsWithoutAClient :: proc(t: ^testing.T) {
	expectEndsWithClient(t, startsLate = true)
}

@(private = "file")
expectEndsWithClient :: proc(t: ^testing.T, startsLate: bool) {
	path, ok := decoderFor(t, ATTEMPTS)
	if !ok {
		return
	}
	folder, err := os.make_directory_temp("", "haychat-picture-test-*", context.temp_allocator)
	testing.expect(t, err == nil, "expected a folder")
	defer os.remove(folder)
	input, _ := os.join_path({folder, "input"}, context.temp_allocator)
	number, _ := os.join_path({folder, "number"}, context.temp_allocator)
	defer os.remove(input)
	defer os.remove(number)
	file := attemptFile(.EndlessLoop)
	request := picture.Request {
		magic      = u32le(picture.MAGIC),
		boxWidth   = 9,
		boxHeight  = 9,
		fileLength = u32le(len(file)),
	}
	content := slice.concatenate(
		[][]u8{mem.ptr_to_bytes(&request), file},
		context.temp_allocator,
	)
	testing.expect(t, os.write_entire_file(input, content) == nil, "expected the input written")

	// The shell is the client: it starts a decoder, says which, and stays. A late one starts once
	// the shell is gone.
	script ::
		"(while [ \"$3\" ] && kill -0 $$ 2>/dev/null; do sleep 0.01; done;" +
		" exec \"$0\" show $$ <\"$1\" >/dev/null) & echo $! >\"$2.part\";" +
		" mv \"$2.part\" \"$2\"; exec sleep 100"
	client, startErr := os.process_start(
		{command = {"/bin/sh", "-c", script, path, input, number, startsLate ? "late" : ""}},
	)
	testing.expectf(t, startErr == nil, "starting it: %v", startErr)
	if startErr != nil {
		return
	}
	started := time.tick_now()
	text: []u8
	readErr := os.Error(os.General_Error.Not_Exist)
	for readErr != nil && time.tick_since(started) < PATIENCE {
		time.sleep(time.Millisecond)
		text, readErr = os.read_entire_file(number, context.temp_allocator)
	}
	pid, isNumber := strconv.parse_int(strings.trim_space(string(text)), 10)
	testing.expectf(t, readErr == nil && isNumber && pid > 1, "%v, %q", readErr, string(text))
	// Not by its seccomp filter: in a container every process has one from the start.
	limit :: "Max open files            3 "
	busy := isNumber && (startsLate || waitForProcessFile(linux.Pid(pid), "limits", limit))
	testing.expect(t, busy, "expected a decoder that has locked itself down")
	_ = os.process_kill(client)
	_, _ = os.process_wait(client)
	if busy {
		gone := waitForProcessFile(linux.Pid(pid), "status", "")
		testing.expect(t, gone, "expected the decoder to end with its client")
		if !gone {
			linux.kill(linux.Pid(pid), .SIGKILL)
		}
	}
}

// A library may have started a thread before the lock-down. It is locked down as well.
@(test)
testLockDownCoversOtherThreads :: proc(t: ^testing.T) {
	path, ok := decoderFor(t, ATTEMPTS)
	if !ok {
		return
	}
	state, _, _, err := os.process_exec(
		{command = {path, decoder.TEST_THREAD_ARGUMENT}},
		context.temp_allocator,
	)
	testing.expectf(t, err == nil && state.exit_code == 0, "%v, exit code %d", err, state.exit_code)
}

// Somebody else collected the process, so its ID may be a stranger's by now: nothing is killed, and
// it does not go unnoticed.
@(test)
testDoesNotKillWhatIsNoLongerItsChild :: proc(t: ^testing.T) {
	path, ok := decoderFor(t, ATTEMPTS)
	if !ok {
		return
	}
	process := startAttempt(t, path, .EndlessLoop)
	pid := process.pid
	linux.kill(pid, .SIGKILL)
	status: u32
	collected, err := linux.wait4(pid, &status, {}, nil)
	testing.expectf(t, err == .NONE && collected == pid, "collecting it: %v", err)
	usage, ending := Process_end(&process, false)
	testing.expect(t, !ending.collected && usage == {}, "expected it to be noticed")
	testing.expect(t, process.pid == 0, "expected the slot free")

	// A stranger with that ID: a program whose parent has gone.
	state, output, _, startErr := os.process_exec(
		{command = {"/bin/sh", "-c", "sleep 100 >/dev/null 2>&1 & echo $!"}},
		context.temp_allocator,
	)
	number, isNumber := strconv.parse_int(strings.trim_space(string(output)), 10)
	started := startErr == nil && state.exit_code == 0 && isNumber && number > 1
	testing.expectf(t, started, "starting it: %v, %q", startErr, string(output))
	if !started {
		return
	}
	stranger := linux.Pid(number)
	sleeps := waitForProcessFile(stranger, "stat", "(sleep) S")
	testing.expect(t, sleeps, "expected the stranger to sleep")
	process = startAttempt(t, path, .EndlessLoop)
	pid = process.pid
	process.pid = stranger
	_, ending = Process_end(&process, false)
	testing.expect(t, !ending.collected, "expected the stranger noticed")
	stat := readProcessFile(t, stranger, "stat")
	testing.expectf(t, strings.contains(stat, "(sleep) S"), "the stranger: %q", stat)
	linux.kill(stranger, .SIGKILL)
	linux.kill(pid, .SIGKILL)
	_, err = linux.wait4(pid, &status, {}, nil)
	testing.expectf(t, err == .NONE, "collecting the decoder: %v", err)
}

// The client may be started by a program that ignores SIGCHLD, and inherits that. The setting is
// the whole process's, so the test runs in a process of its own: this program again, where
// runIgnoringSIGCHLD takes over before any test starts.
@(private = "file")
IGNORING_SIGCHLD_ENV :: "HAYCHAT_TEST_PICTURE_IGNORING_SIGCHLD"

@(private = "file", init)
runIgnoringSIGCHLD :: proc "contextless" () {
	context = runtime.default_context()
	path := os.get_env(IGNORING_SIGCHLD_ENV, context.allocator)
	if path == "" {
		return
	}
	posix.signal(.SIGCHLD, auto_cast posix.SIG_IGN)
	test: TestHost
	TestHost_init(&test, path)
	file: []u8 = #load("../../picture-decoder/testdata/png-rgba.png")
	for _ in 0 ..< 3 {
		_ = Host_submit(&test.host, {mode = .Show, file = file, boxWidth = 9, boxHeight = 9})
		result, taken := Host_take(&test.host)
		for !taken {
			_ = sync.sema_wait_with_timeout(&test.woken, time.Second)
			result, taken = Host_take(&test.host)
		}
		// Its processor time comes with collecting it.
		if result.outcome != .Shown || result.usage.processor <= 0 {
			complain("the decoder was not collected", result.outcome, result.usage)
		}
	}
	state, _, _, err := os.process_exec({command = {"/bin/sh", "-c", "exit 7"}}, context.allocator)
	if err != nil || state.exit_code != 7 {
		complain("another program was not collected", err, state)
	}
	Host_destroy(&test.host)
	os.exit(0)
}

@(private = "file")
complain :: proc(what: string, details: ..any) {
	fmt.eprintln(what)
	fmt.eprintln(..details)
	os.exit(1)
}

// Runs this program again, with a variable that one of the procedures above and below waits for.
@(private = "file")
runTestProcess :: proc(t: ^testing.T, name, path: string, loc := #caller_location) {
	variable := strings.concatenate({name, "=", path}, context.temp_allocator)
	state, _, errors, err := os.process_exec(
		{command = {"/proc/self/exe"}, env = {variable}},
		context.temp_allocator,
	)
	good := err == nil && state.exited && state.exit_code == 0
	testing.expectf(t, good, "%v, exit code %d: %s", err, state.exit_code, errors, loc = loc)
}

@(test)
testCollectsDecodersWhenSIGCHLDWasIgnored :: proc(t: ^testing.T) {
	path, ok := decoderFor(t, ORDINARY)
	if ok {
		runTestProcess(t, IGNORING_SIGCHLD_ENV, path)
	}
}

// The client may also inherit a hard limit of processor time, which it cannot raise for a player,
// and that it ignores SIGXCPU, with which the kernel ends one. A player has little time all the
// same.
@(private = "file")
LIMITED_PROCESSOR_ENV :: "HAYCHAT_TEST_PICTURE_LIMITED_PROCESSOR"

@(private = "file", init)
runWithLimitedProcessor :: proc "contextless" () {
	context = runtime.default_context()
	path := os.get_env(LIMITED_PROCESSOR_ENV, context.allocator)
	if path == "" {
		return
	}
	limit := posix.rlimit{100_000, 100_000}
	if posix.setrlimit(.CPU, &limit) != .OK {
		complain("setting the limit", posix.errno())
	}
	posix.signal(.SIGXCPU, auto_cast posix.SIG_IGN)
	test: TestHost
	TestHost_init(&test, path)
	test.nextDeadline = PATIENCE
	take :: proc(test: ^TestHost) -> Result {
		for {
			if result, taken := Host_take(&test.host); taken {
				return result
			}
			_ = sync.sema_wait_with_timeout(&test.woken, time.Second)
		}
	}
	file := attemptFile(.WorksWithoutBeingAsked)
	// The second time the limit is lower than what a player gets, so that it ends sooner than it
	// may, and that is not the picture's fault.
	for outcome in ([?]Outcome{.Crashed, .Failed}) {
		if outcome == .Failed {
			limit = {PLAY_PROCESSOR_SECONDS, PLAY_PROCESSOR_SECONDS}
			if posix.setrlimit(.CPU, &limit) != .OK {
				complain("lowering the limit", posix.errno())
			}
		}
		id := Host_submit(&test.host, {mode = .Play, file = file, boxWidth = 9, boxHeight = 9})
		if result := take(&test); result.outcome != .Shown {
			complain("its picture", result.outcome)
		}
		Host_next(&test.host, id)
		result := take(&test)
		if result.outcome != outcome || result.usage.processor > MOST_PLAYER_TIME {
			complain("the kernel did not end it", outcome, result.outcome, result.usage)
		}
	}
	Host_destroy(&test.host)
	os.exit(0)
}

@(test)
testPlayersHaveLittleTimeUnderAnotherLimit :: proc(t: ^testing.T) {
	path, ok := decoderFor(t, ATTEMPTS)
	if ok {
		runTestProcess(t, LIMITED_PROCESSOR_ENV, path)
	}
}

// Answers everything with a version of 127.
@(private = "file")
OTHER_VERSION_SCRIPT ::
	"#!/bin/sh\nprintf 'HCP\\177\\0\\0\\0\\0\\0\\0\\0\\0\\0\\0\\0'\nexec cat\n"

// The check before the first picture: this fails when the lock-down is taken out.
@(test)
testCheckTurnsPicturesOff :: proc(t: ^testing.T) {
	open, ok := decoderFor(t, NO_LOCKDOWN)
	if !ok {
		return
	}
	folder, err := os.make_directory_temp("", "haychat-picture-test-*", context.temp_allocator)
	testing.expect(t, err == nil, "expected a folder")
	defer os.remove(folder)
	script :: proc(t: ^testing.T, folder, name, content: string) -> string {
		path, _ := os.join_path({folder, name}, context.temp_allocator)
		makeScript(t, content, path)
		return path
	}
	// Stand-ins that are no decoder: another version's answer, no answer, nonsense.
	other := script(t, folder, "other", OTHER_VERSION_SCRIPT)
	silent := script(t, folder, "silent", "#!/bin/sh\nexit 0\n")
	refused := script(t, folder, "refused", "#!/bin/sh\nexit 3\n")
	nonsense := script(t, folder, "nonsense", "#!/bin/sh\nexec yes\n")
	defer {
		for path in ([?]string{other, silent, refused, nonsense}) {
			os.remove(path)
		}
	}
	missing, _ := os.join_path({folder, "missing"}, context.temp_allocator)
	for expected in ([?]struct {
			path:   string,
			status: Status,
		} {
			{open, .NotLockedDown},
			{refused, .NotLockedDown},
			{other, .OtherVersion},
			{silent, .CheckFailed},
			{nonsense, .CheckFailed},
			{missing, .DecoderMissing},
		}) {
		test: TestHost
		TestHost_init(&test, expected.path)
		defer Host_destroy(&test.host)
		before, _ := Host_status(&test.host)
		testing.expect(t, before == .NotChecked, "expected no check before anybody asks")
		result := TestHost_show(t, &test, #load("../../picture-decoder/testdata/png-rgba.png"))
		testing.expectf(
			t,
			result.outcome == .Unavailable && result.pixels == nil,
			"%s: %v",
			expected.path,
			result.outcome,
		)
		status, _ := Host_status(&test.host)
		testing.expectf(t, status == expected.status, "%s: %v", expected.path, status)
	}
}

// One check that is not done in time does not turn pictures off, two do.
@(test)
testChecksOnceMoreWhenItTookTooLong :: proc(t: ^testing.T) {
	original, ok := decoderFor(t, ORDINARY)
	if !ok {
		return
	}
	folder, err := os.make_directory_temp("", "haychat-picture-test-*", context.temp_allocator)
	testing.expect(t, err == nil, "expected a folder")
	path, _ := os.join_path({folder, "slow"}, context.temp_allocator)
	mark, _ := os.join_path({folder, "started"}, context.temp_allocator)
	defer os.remove(folder)
	defer os.remove(path)
	defer os.remove(mark)
	for slowAlways in ([?]bool{false, true}) {
		_ = os.remove(mark)
		makeScript(
			t,
			fmt.tprintf(
				"#!/bin/sh\nif [ %s = true ] || [ ! -e %s ]; then : >%s; exec sleep 100; fi\n" +
				"exec %s \"$@\"\n",
				slowAlways ? "true" : "false",
				mark,
				mark,
				original,
			),
			path,
		)
		test: TestHost
		TestHost_init(&test, path)
		defer Host_destroy(&test.host)
		// The second one gets this long too, on a busy machine.
		test.checkDeadline = slowAlways ? 200 * time.Millisecond : 3 * time.Second
		result := TestHost_show(t, &test, #load("../../picture-decoder/testdata/png-rgba.png"))
		delete(result.pixels)
		status, _ := Host_status(&test.host)
		expected := slowAlways ? Status.CheckFailed : .Ready
		testing.expectf(t, status == expected, "always slow %v: %v", slowAlways, status)
	}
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
	testing.expectf(t, processor > 0 && processor < limit, "they took %v", processor)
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
	testing.expect(t, countProcesses(t, name) == 0, "expected no process left")

	// Only GIFs play.
	other: []u8 = #load("../../picture-decoder/testdata/png-rgb.png")
	_ = Host_submit(&test.host, {mode = .Play, file = other, boxWidth = 64, boxHeight = 64})
	result = TestHost_result(t, &test)
	testing.expectf(t, result.outcome == .Failed, "playing a PNG: %v", result.outcome)
}

// A player that was taken over works on without being asked for anything. The kernel ends it, and
// the client hears of that when it wants the next picture.
@(test)
testPlayersHaveLittleProcessorTime :: proc(t: ^testing.T) {
	path, name, ok := ownDecoder(t, ATTEMPTS, "w")
	if !ok {
		return
	}
	defer removeDecoder(path)
	test: TestHost
	TestHost_init(&test, path)
	defer Host_destroy(&test.host)
	job := Job {
		mode      = .Play,
		file      = attemptFile(.WorksWithoutBeingAsked),
		boxWidth  = 9,
		boxHeight = 9,
	}
	id := Host_submit(&test.host, job)
	result := TestHost_result(t, &test)
	testing.expectf(t, result.outcome == .Shown, "its picture: %v", result.outcome)
	delete(result.pixels)

	started := time.tick_now()
	for !processHasEnded(name) && time.tick_since(started) < PATIENCE {
		time.sleep(100 * time.Millisecond)
	}
	testing.expect(t, processHasEnded(name), "expected the kernel to end it")
	Host_next(&test.host, id)
	result = TestHost_result(t, &test)
	testing.expectf(t, result.outcome == .Crashed, "after that: %v", result.outcome)
	used := result.usage.processor
	enough := used >= PLAY_PROCESSOR_SECONDS * time.Second && used < MOST_PLAYER_TIME
	testing.expectf(t, enough, "%v", used)
}

// What a player that works without being asked gets at most, as the limit is in whole seconds.
@(private = "file")
MOST_PLAYER_TIME :: (PLAY_PROCESSOR_SECONDS + 2) * time.Second

// From its start on, and again with each picture: otherwise the first one could take for ever, or
// a GIF would end after a while. And what plays goes after everything else.
@(test)
testPlayersAreLimitedFromTheStart :: proc(t: ^testing.T) {
	path, ok := decoderFor(t, ORDINARY)
	if !ok {
		return
	}
	// Two pictures of one pixel in 4 megapixels, which are all scaled down again for each.
	file := make([dynamic]u8, context.temp_allocator)
	append(&file, "GIF89a\xd0\x07\xd0\x07\x80\x00\x00\x00\x00\x00\xff\xff\xff")
	for _ in 0 ..< 2 {
		append(&file, "\x2c\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02\x4c\x01\x00")
	}
	append(&file, 0x3b)
	process, started := startPlayer(t, path, file[:])
	if !started {
		return
	}
	defer {
		delete(process.pixels)
		Process_end(&process, false)
	}
	expectLimit :: proc(t: ^testing.T, process: Process, loc := #caller_location) {
		wanted := int(process.processor / time.Second) + 1 + PLAY_PROCESSOR_SECONDS
		limits := readProcessFile(t, process.pid, "limits")
		_, _, after := strings.partition(limits, "Max cpu time")
		soft, _, _ := strings.partition(strings.trim_space(after), " ")
		testing.expectf(t, soft == fmt.tprint(wanted), "%q, not %d", soft, wanted, loc = loc)
	}
	expectLimit(t, process)
	pictures := 0
	for process.processor < time.Second {
		shown := waitFor(&process, proc(process: ^Process, event: Event) -> bool {
			return event == .Picture
		})
		testing.expectf(t, shown, "expected picture %d", pictures)
		if !shown {
			return
		}
		pictures += 1
		expectLimit(t, process)
		delete(process.pixels)
		process.pixels = nil
		if pictures == 1 {
			own, _ := linux.getpriority(.PROCESS, 0)
			_, _, after := strings.partition(readProcessFile(t, process.pid, "stat"), ") ")
			nice := strings.split(after, " ", context.temp_allocator)[19 - 3]
			wanted := max(decoder.PLAY_NICE, int(own))
			testing.expectf(t, nice == fmt.tprint(wanted), "nice %s, not %d", nice, wanted)
		}
		Process_next(&process, PATIENCE)
	}
}

// A player that the client cannot limit does not go on, whatever the reason, and that says nothing
// about its picture.
@(test)
testPlayersWithoutALimitEnd :: proc(t: ^testing.T) {
	path, ok := decoderFor(t, ORDINARY)
	if !ok {
		return
	}
	file: []u8 = #load("../../picture-decoder/testdata/gif-background.gif")
	process, started := startPlayer(t, path, file)
	if !started {
		return
	}
	pid := process.pid
	// More than the kernel gives out.
	process.pid = 1 << 22 + 1
	event: Event
	outcome: Outcome
	for event == .Waiting && time.tick_since(process.started) < PATIENCE {
		time.sleep(time.Millisecond)
		event, outcome = Process_step(&process)
	}
	testing.expectf(t, event == .Ended && outcome == .Failed, "%v, %v", event, outcome)
	delete(process.pixels)
	process.pid = pid
	_, ending := Process_end(&process, false)
	testing.expect(t, ending.collected, "expected its process")
}

@(private = "file")
startPlayer :: proc(t: ^testing.T, path: string, file: []u8) -> (process: Process, ok: bool) {
	environment: Environment
	err := Process_start(
		&process,
		strings.clone_to_cstring(path, context.temp_allocator),
		&environment,
		{job = {mode = .Play, file = file, boxWidth = 64, boxHeight = 64}},
		PATIENCE,
	)
	testing.expectf(t, err == .NONE, "%s: %v", path, err)
	return process, err == .NONE
}

// Whether a process of this name is over and only waits for the client to notice.
@(private = "file")
processHasEnded :: proc(name: string) -> bool {
	command := `cat /proc/[0-9]*/stat 2>/dev/null | grep -qF "($1) Z"`
	state, _, _, err := os.process_exec(
		{command = {"/bin/sh", "-c", command, "sh", name}},
		context.temp_allocator,
	)
	return err == nil && state.exit_code == 0
}

@(private = "file")
appendBig :: proc(file: ^[dynamic]u8, value, count: int) {
	for index := count - 1; index >= 0; index -= 1 {
		append(file, u8(value >> uint(index * 8)))
	}
}

// 4000 x 4000, black, 16 bits for each of four channels: 128 MB of rows in less than 1 MB.
@(private = "file")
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
@(private = "file")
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

// A decoder starts with only its three files, SIGPIPE as usual and a small environment.
@(test)
testDecoderStartsClean :: proc(t: ^testing.T) {
	folder, err := os.make_directory_temp("", "haychat-picture-test-*", context.temp_allocator)
	testing.expect(t, err == nil, "expected a folder")
	defer os.remove(folder)
	path, _ := os.join_path({folder, "report"}, context.temp_allocator)
	report, _ := os.join_path({folder, "report.txt"}, context.temp_allocator)
	files, _ := os.join_path({folder, "files.txt"}, context.temp_allocator)
	defer os.remove(path)
	defer os.remove(report)
	defer os.remove(files)
	// In brackets, because dash redirects a simple command's output in the shell itself.
	makeScript(
		t,
		fmt.tprintf(
			"#!/bin/sh\n" +
			"(exec ls -l /proc/$$/fd > %s)\n" +
			"{{ grep '^SigBlk' /proc/self/status; env; }} > %s.part\n" +
			"mv %s.part %s\n",
			files,
			report,
			report,
			report,
		),
		path,
	)
	// Not everything in the client closes itself when a program starts: ENet's socket does not.
	inherited, openErr := linux.open("/etc/passwd", {})
	testing.expectf(t, openErr == .NONE, "opening a file: %v", openErr)
	defer linux.close(inherited)
	test: TestHost
	TestHost_init(&test, path)
	defer Host_destroy(&test.host)
	Host_check(&test.host)
	started := time.tick_now()
	status := Status.Checking
	for status == .Checking && time.tick_since(started) < PATIENCE {
		_ = sync.sema_wait_with_timeout(&test.woken, time.Second)
		status, _ = Host_status(&test.host)
	}
	content, readErr := os.read_entire_file(report, context.temp_allocator)
	testing.expect(t, readErr == nil, "expected the report")
	text := string(content)
	testing.expectf(t, strings.contains(text, "SigBlk:\t0000000000000000\n"), "%s", text)
	testing.expectf(t, strings.contains(text, "LANG=C\n"), "%s", text)
	testing.expectf(t, !strings.contains(text, "HOME="), "%s", text)

	// Its own two pipes, /dev/null, and the script, which only the shell opened.
	content, readErr = os.read_entire_file(files, context.temp_allocator)
	testing.expect(t, readErr == nil, "expected the list of files")
	text = string(content)
	standard: bit_set[0 ..= 2]
	list := text
	for line in strings.split_lines_iterator(&list) {
		link, arrow, target := strings.partition(line, " -> ")
		if arrow == "" {
			continue
		}
		number, isNumber := strconv.parse_int(link[strings.last_index(link, " ") + 1:], 10)
		good := isNumber
		switch number {
		case 0, 1:
			good &= strings.has_prefix(target, "pipe:")
			standard += {number}
		case 2:
			good &= target == "/dev/null"
			standard += {number}
		case:
			good &= target == path
		}
		testing.expectf(t, good, "%s", line)
	}
	testing.expectf(t, standard == {0, 1, 2}, "%s", text)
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

// Refusing a call the way the lock-down does lets libc use the older one: a thread starts
// without clone3.
@(test)
testRefusedCallsLetLibcFallBack :: proc(t: ^testing.T) {
	path, ok := decoderFor(t, ATTEMPTS)
	if !ok {
		return
	}
	state, _, _, err := os.process_exec(
		{command = {path, decoder.TEST_FALLBACK_ARGUMENT}},
		context.temp_allocator,
	)
	testing.expectf(t, err == nil && state.exit_code == 0, "%v, exit code %d", err, state.exit_code)
}
