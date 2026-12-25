#+build linux amd64
#+test
package picturehost

// What the tests of host_test.odin need on Linux, and the tests of the lock-down there. Most of it
// is the decoder's own work (picture-decoder/lockdown_linux_amd64.odin).

import decoder "../../picture-decoder"
import "../picture"
import "base:runtime"
import "core:fmt"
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

// How many processes run a program of this name, which only one test has (ownDecoder). Not by
// /proc/PID/exe: nobody may read that of a decoder that locked itself down.
@(private)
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

@(private)
copyProgram :: proc(t: ^testing.T, original, path: string) {
	makeProgram(t, `cp "$1" "$2"`, original, path)
}

@(private = "file")
makeScript :: proc(t: ^testing.T, content, path: string, loc := #caller_location) {
	makeProgram(t, `printf %s "$1" > "$2" && chmod 700 "$2"`, content, path, loc)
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
	program := Program {
		path = strings.clone_to_cstring(path, context.temp_allocator),
	}
	file := attemptFile(attempt)
	err := Process_start(
		&process,
		&program,
		{job = {mode = .Show, file = file, boxWidth = 9, boxHeight = 9}},
		PATIENCE,
	)
	testing.expectf(t, err == .None, "%s: %v", path, err)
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
	complain :: proc(what: string, details: ..any) {
		fmt.eprintln(what)
		fmt.eprintln(..details)
		os.exit(1)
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

@(test)
testCollectsDecodersWhenSIGCHLDWasIgnored :: proc(t: ^testing.T) {
	path, ok := decoderFor(t, ORDINARY)
	if !ok {
		return
	}
	variable := strings.concatenate({IGNORING_SIGCHLD_ENV, "=", path}, context.temp_allocator)
	state, _, errors, err := os.process_exec(
		{command = {"/proc/self/exe"}, env = {variable}},
		context.temp_allocator,
	)
	good := err == nil && state.exited && state.exit_code == 0
	testing.expectf(t, good, "%v, exit code %d: %s", err, state.exit_code, string(errors))
}

@(private = "file")
OTHER_VERSION_SCRIPT ::
	"#!/bin/sh\nprintf 'HCP\\177\\0\\0\\0\\0\\0\\0\\0\\0\\0\\0\\0'\nexec cat\n"

@(private)
makeStandIn :: proc(t: ^testing.T, folder: string, standIn: StandIn) -> string {
	scripts := [StandIn]string {
		.OtherVersion = OTHER_VERSION_SCRIPT,
		.Silent       = "#!/bin/sh\nexit 0\n",
		.Refused      = "#!/bin/sh\nexit 3\n",
		.Nonsense     = "#!/bin/sh\nexec yes\n",
	}
	path, _ := os.join_path({folder, fmt.tprint(standIn)}, context.temp_allocator)
	makeScript(t, scripts[standIn], path)
	return path
}

// The check before the first picture: this fails when the lock-down is taken out.
@(test)
testCheckNoticesAMissingLockDown :: proc(t: ^testing.T) {
	if path, ok := decoderFor(t, NO_LOCKDOWN); ok {
		expectNoPictures(t, path, .NotLockedDown)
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
