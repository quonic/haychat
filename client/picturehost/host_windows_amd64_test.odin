#+build windows amd64
#+test
package picturehost

// What the tests of host_test.odin need on Windows, and the proof of the lock-down there: every
// attempt works without it and is refused with it. dev/windows-picture-check.sh builds the
// decoders, with test-no-lockdown as one that also makes the attempts, and runs this in the
// virtual machine. Nothing here touches more than files, a registry key and other objects that the
// tests make themselves.

import decoder "../../picture-decoder"
import "../../picture-decoder/attempts"
import "../../picture-decoder/attempts/targeting"
import "../picture"
import "core:fmt"
import "core:log"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/windows"
import "core:testing"
import "core:time"

foreign import kernel32 "system:Kernel32.lib"

@(private = "file")
@(default_calling_convention = "system")
foreign kernel32 {
	GetThreadTimes :: proc(
		thread: windows.HANDLE,
		created, exited, kernel, user: ^windows.FILETIME,
	) -> windows.BOOL ---
	GetPriorityClass :: proc(process: windows.HANDLE) -> u32 ---
}

@(private)
countProcesses :: proc(t: ^testing.T, name: string, loc := #caller_location) -> (count: int) {
	snapshot := windows.CreateToolhelp32Snapshot(windows.TH32CS_SNAPPROCESS, 0)
	testing.expect(t, snapshot != windows.INVALID_HANDLE_VALUE, "cannot count", loc = loc)
	defer windows.CloseHandle(snapshot)
	entry := windows.PROCESSENTRY32W {
		dwSize = size_of(windows.PROCESSENTRY32W),
	}
	for more := windows.Process32FirstW(snapshot, &entry);
	    more;
	    more = windows.Process32NextW(snapshot, &entry) {
		program, _ := windows.wstring_to_utf8(
			windows.wstring(raw_data(entry.szExeFile[:])),
			-1,
			context.temp_allocator,
		)
		count += int(program == name)
	}
	return
}

@(private)
copyProgram :: proc(t: ^testing.T, original, path: string) {
	err := os.copy_file(path, original)
	testing.expectf(t, err == nil, "copying %s: %v", original, err)
}

// The test decoder goes by the name of its file.
@(private)
makeStandIn :: proc(t: ^testing.T, folder: string, standIn: StandIn) -> string {
	names := [StandIn]decoder.StandIn {
		.OtherVersion = .OtherVersion,
		.Silent       = .Silent,
		.Refused      = .Refused,
		.Nonsense     = .Nonsense,
	}
	return makeDecoderStandIn(t, folder, names[standIn])
}

@(private = "file")
makeDecoderStandIn :: proc(t: ^testing.T, folder: string, standIn: decoder.StandIn) -> string {
	original, _ := decoderFor(t, ATTEMPTS)
	path, _ := os.join_path(
		{folder, decoder.STAND_IN_NAMES[standIn]},
		context.temp_allocator,
	)
	copyProgram(t, original, path)
	return path
}

// The check before the first picture: this fails when any part of the lock-down is taken out, and
// when the decoder does not do its own.
@(test)
testCheckNoticesEachMissingRule :: proc(t: ^testing.T) {
	path, ok := decoderFor(t, ORDINARY)
	open, openOK := decoderFor(t, NO_LOCKDOWN)
	if !ok || !openOK {
		return
	}
	for rule in Rule {
		expectNoPictures(t, path, .NotLockedDown, {leftOut = {rule}})
	}
	expectNoPictures(t, open, .NotLockedDown)
}

// What an older Windows does with a question about the newer numbers: it fills in those it knows,
// and says that it worked.
@(private = "file")
olderCounter :: proc(process: windows.HANDLE) -> (bytes: u64, answered: bool) {
	counters: windows.PROCESS_MEMORY_COUNTERS_EX2
	answered = bool(
		K32GetProcessMemoryInfo(
			process,
			&counters.counter,
			size_of(windows.PROCESS_MEMORY_COUNTERS),
		),
	)
	return counters.SharedCommitUsage, answered
}

@(test)
testNoPicturesWhereSharedMemoryIsNotCounted :: proc(t: ^testing.T) {
	path, ok := decoderFor(t, ORDINARY)
	if !ok {
		return
	}
	_, answered := olderCounter(windows.GetCurrentProcess())
	testing.expect(t, answered, "expected an answer from the shorter question")
	counting := trySharedMemory(sharedMemoryOf)
	testing.expectf(t, counting == .Counted, "expected this Windows to count, got %v", counting)
	expectNoPictures(t, path, .SystemTooOld, {counter = olderCounter})
	// Updates are the advice only where the age is what was found.
	noAnswer :: proc(process: windows.HANDLE) -> (bytes: u64, answered: bool) {
		return 0, false
	}
	standsStill :: proc(process: windows.HANDLE) -> (bytes: u64, answered: bool) {
		return 1 << 20, true
	}
	expectNoPictures(t, path, .NotLockedDown, {counter = noAnswer})
	expectNoPictures(t, path, .NotLockedDown, {counter = standsStill})
}

// A handle that leads out of the decoder and cannot be closed.
@(test)
testNoPicturesWithAHandleThatStays :: proc(t: ^testing.T) {
	if _, ok := decoderFor(t, ATTEMPTS); !ok {
		return
	}
	folder, err := os.make_directory_temp("", "haychat-picture-test-*", context.temp_allocator)
	testing.expect(t, err == nil, "expected a folder")
	defer os.remove(folder)
	path := makeDecoderStandIn(t, folder, .KeepsHandle)
	defer os.remove(path)
	expectNoPictures(t, path, .NotLockedDown)
	// Without the check in front of it the decoder must end by itself.
	process := startWith(t, path, ALL_RULES, #load("../../picture-decoder/testdata/png-rgba.png"))
	event, outcome := waitForEvent(&process)
	delete(process.pixels)
	_, ending := Process_end(&process, false)
	testing.expectf(
		t,
		event == .Ended && ending.exitCode == picture.EXIT_NOT_LOCKED_DOWN,
		"%v, %v, exit code %x",
		event,
		outcome,
		ending.exitCode,
	)
}

// Two steps of the decoder's own that nothing else would miss: it ends itself when one of them
// fails, so here it leaves one out, and only the check can say so.
@(test)
testCheckNoticesADecoderThatSkipsAStep :: proc(t: ^testing.T) {
	if _, ok := decoderFor(t, ATTEMPTS); !ok {
		return
	}
	folder, err := os.make_directory_temp("", "haychat-picture-test-*", context.temp_allocator)
	testing.expect(t, err == nil, "expected a folder")
	defer os.remove(folder)
	for expected in ([?]struct {
			standIn: decoder.StandIn,
			escapes: picture.Escapes,
		}{{.KeepsIntegrity, {.MissingRule}}, {.KeepsToken, {.HandleLeft}}}) {
		path := makeDecoderStandIn(t, folder, expected.standIn)
		defer os.remove(path)
		process := startWith(t, path, ALL_RULES, nil, mode = .Check)
		defer Process_end(&process, false)
		event, _ := waitForEvent(&process)
		testing.expectf(
			t,
			event == .Checked && process.checkAnswer.escapes == expected.escapes,
			"%v: %v, %v",
			expected.standIn,
			event,
			process.checkAnswer.escapes,
		)
		expectNoPictures(t, path, .NotLockedDown)
	}
}

@(test)
testCheckGivesUpAfterTheSecondTime :: proc(t: ^testing.T) {
	if _, ok := decoderFor(t, ATTEMPTS); !ok {
		return
	}
	folder, err := os.make_directory_temp("", "haychat-picture-test-*", context.temp_allocator)
	testing.expect(t, err == nil, "expected a folder")
	defer os.remove(folder)
	path := makeDecoderStandIn(t, folder, .Slow)
	defer os.remove(path)
	test: TestHost
	TestHost_init(&test, path)
	defer Host_destroy(&test.host)
	test.checkDeadline = 200 * time.Millisecond
	_ = TestHost_show(t, &test, #load("../../picture-decoder/testdata/png-rgba.png"))
	status, _ := Host_status(&test.host)
	testing.expectf(t, status == .CheckFailed, "status %v", status)
}

// A decoder without the host's thread around it. A host starts none that lacks a part of the
// lock-down.
@(private = "file")
startWith :: proc(
	t: ^testing.T,
	path: string,
	rules: Rules,
	file: []u8,
	mode := picture.Mode.Show,
	box := 9,
	loc := #caller_location,
) -> (
	process: Process,
) {
	host := Host {
		decoderPath = path,
		platform    = {leftOut = ~rules},
	}
	program: Program
	Program_open(&program, &host)
	defer Program_close(&program)
	err := Process_start(
		&process,
		&program,
		{job = {mode = mode, file = file, boxWidth = box, boxHeight = box}},
		PATIENCE,
	)
	testing.expectf(t, err == .None, "%s: %v", path, err, loc = loc)
	return
}

@(private = "file")
waitForEvent :: proc(process: ^Process) -> (event: Event, outcome: Outcome) {
	for time.tick_since(process.started) < PATIENCE {
		event, outcome = Process_step(process)
		if event != .Waiting {
			return
		}
		time.sleep(time.Millisecond)
	}
	return .Waiting, .TimedOut
}

// Windows ends a program with the rule Hardening that uses a handle it has closed. Its own
// libraries do that when they are to load another one or start a program, because the decoder
// closed what they had opened (closeHandlesOfTheStart).
@(private = "file")
STATUS_INVALID_HANDLE :: 0xc000_0008

// What a decoder with these parts of the lock-down says about the attempt: 0 when it worked, and
// megabytes when it was about memory. Or how Windows ended it for the attempt.
@(private = "file")
tryWith :: proc(
	t: ^testing.T,
	path: string,
	rules: Rules,
	what: attempts.Attempt,
	targets: ^targeting.Targets,
	loc := #caller_location,
) -> (
	answer: u32,
	ok: bool,
) {
	#partial switch what {
	case .WriteFile:
		_ = os.remove(targets.newFile)
	case .NamedPipe:
		_ = targeting.Targets_renewPipe(targets)
	}
	targets.texts[.Program] = targeting.kernelNames(path, context.temp_allocator)
	number := [1]u8{u8(what)}
	file := strings.concatenate(
		{
			string(attemptFile(.OnWindows)),
			string(number[:]),
			strings.join(
				slice.enumerated_array(&targets.texts),
				"\n",
				context.temp_allocator,
			),
		},
		context.temp_allocator,
	)
	process := startWith(t, path, rules, transmute([]u8)file, loc = loc)
	if process.pid == 0 {
		return
	}
	event, outcome := waitForEvent(&process)
	pixels := process.pixels
	defer delete(pixels)
	_, ending := Process_end(&process, false)
	switch {
	case event == .Ended && outcome == .Shown:
		return (^u32)(raw_data(pixels))^, true
	case ending.exitCode == STATUS_INVALID_HANDLE:
		return STATUS_INVALID_HANDLE, true
	}
	testing.expectf(
		t,
		false,
		"%v with %v: %v, %v, exit code %x",
		what,
		rules,
		event,
		outcome,
		ending.exitCode,
		loc = loc,
	)
	return
}

@(private = "file")
openTargets :: proc(t: ^testing.T, targets: ^targeting.Targets) -> (folder: string, ok: bool) {
	err: os.Error
	folder, err = os.make_directory_temp("", "haychat-picture-test-*", context.temp_allocator)
	ok = err == nil && targeting.Targets_open(targets, folder)
	testing.expect(t, ok, "expected something to aim the attempts at")
	return
}

// The proof. test-no-lockdown is a decoder that also does not do its own part.
@(test)
testEveryAttemptIsRefused :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path, ok := decoderFor(t, ATTEMPTS)
	open, openOK := decoderFor(t, NO_LOCKDOWN)
	if !ok || !openOK {
		return
	}
	targets: targeting.Targets
	folder, targetsOK := openTargets(t, &targets)
	defer os.remove(folder)
	defer targeting.Targets_close(&targets)
	if !targetsOK {
		return
	}
	// WindowSystemCall asks for the window in the foreground, and without one the kernel's answer
	// looks like a refusal.
	window: windows.HWND
	if windows.GetForegroundWindow() == nil {
		window = windows.CreateWindowExW(
			windows.WS_EX_TOOLWINDOW,
			windows.L("STATIC"),
			nil,
			windows.WS_POPUP | windows.WS_VISIBLE,
			0,
			0,
			10,
			10,
			nil,
			nil,
			nil,
			nil,
		)
		windows.SetForegroundWindow(window)
	}
	defer if window != nil {
		windows.DestroyWindow(window)
	}
	NOT_HERE :: bit_set[attempts.Attempt] {
		.Handles, // no attempt
		.BadWrite, // testMisbehavingDecoderHarmsOnlyItsPicture
		.EndlessLoop,
		.SharedMemory, // testTakingSharedMemoryEndsTheDecoder
		.SharedReserve,
	}
	for what in ~NOT_HERE {
		others: [2]Process
		defer for &other in others {
			if other.pid != 0 {
				Process_end(&other, false)
			}
		}
		answers: [2]u32
		for &answer, index in answers {
			rules := index == 0 ? Rules{} : ALL_RULES
			decoderPath := index == 0 ? open : path
			if what == .OpenOtherDecoder {
				file := attemptFile(.EndlessLoop)
				others[index] = startWith(t, decoderPath, rules, file)
				targets.texts[.OtherDecoderPID] = fmt.tprint(others[index].pid)
			}
			answer = tryWith(t, decoderPath, rules, what, &targets) or_continue
		}
		if what == .Memory {
			limit := u32(picture.MODE_MEMORY_BYTES[.Show] >> 20)
			testing.expectf(t, answers[0] > limit + 16, "without a limit: %d MB", answers[0])
			testing.expectf(
				t,
				answers[1] <= limit + 16 && answers[1] > limit - 16,
				"with it: %d MB",
				answers[1],
			)
			continue
		}
		testing.expectf(t, answers[0] == 0, "%v without the lock-down: %x", what, answers[0])
		testing.expectf(t, answers[1] != 0, "%v WORKED in the lock-down", what)
	}
}

// Which part refuses what. With the token taken out the others must still hold their own.
@(test)
testEachRuleHoldsByItself :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	open, ok := decoderFor(t, NO_LOCKDOWN)
	attempting, attemptingOK := decoderFor(t, ATTEMPTS)
	if !ok || !attemptingOK {
		return
	}
	targets: targeting.Targets
	folder, targetsOK := openTargets(t, &targets)
	defer os.remove(folder)
	defer targeting.Targets_close(&targets)
	if !targetsOK {
		return
	}
	for expected in ([?]struct {
			rule: Rule,
			what: attempts.Attempt,
		} {
			{.NoRights, .ReadFile},
			{.NoRights, .ReadRegistry},
			{.NoRights, .SocketByDriver},
			{.LowestIntegrity, .WriteFile},
			{.LowestIntegrity, .WriteRegistry},
			{.NoWindowSystem, .Window},
			{.NoWindowSystem, .Clipboard},
			{.NoWindowSystem, .WindowSystemCall},
			{.NoPrograms, .StartProgram},
			{.NoNewCode, .NewCode},
			{.NoNewCode, .ChangeMemoryToCode},
			{.NoNewCode, .ChangeOwnCode},
		}) {
		// These two need the decoder's own part, which is to give up the start's token and to lower
		// the integrity. It does both or ends.
		path := open
		rules := Rules{expected.rule}
		if expected.rule == .NoRights || expected.rule == .LowestIntegrity {
			path = attempting
			rules += {.LowestIntegrity}
		}
		answer := tryWith(t, path, rules, expected.what, &targets) or_continue
		testing.expectf(t, answer != 0, "%v WORKED with %v", expected.what, rules)
		if expected.rule == .NoRights {
			// So it was the token, and not the integrity.
			rules -= {.NoRights}
			answer = tryWith(t, path, rules, expected.what, &targets) or_continue
			testing.expectf(t, answer == 0, "%v with only %v: %x", expected.what, rules, answer)
		}
	}
}

// The one thing Windows does not refuse. The client sees it and ends the decoder, also one that
// plays a GIF while nobody asks for the next picture.
@(test)
testTakingSharedMemoryEndsTheDecoder :: proc(t: ^testing.T) {
	path, ok := decoderFor(t, ATTEMPTS)
	if !ok {
		return
	}
	test: TestHost
	TestHost_init(&test, path)
	defer Host_destroy(&test.host)
	TestHost_expectOwnPictures(t, &test)
	id := Host_submit(
		&test.host,
		{
			mode = .Play,
			file = attemptFile(.ReserveSharedMemory),
			boxWidth = 9,
			boxHeight = 9,
		},
	)
	result := TestHost_result(t, &test)
	delete(result.pixels)
	testing.expectf(t, result.id == id && result.outcome == .Shown, "%v", result.outcome)
	started := time.tick_now()
	result = TestHost_result(t, &test)
	testing.expectf(t, result.id == id && result.outcome == .Crashed, "%v", result.outcome)
	testing.expectf(
		t,
		time.tick_since(started) < 10 * WATCH_INTERVAL,
		"after %v",
		time.tick_since(started),
	)

	// One that is as fast as it can be: its picture comes long before the next look is due.
	LENGTHS :: [picture.Mode]int {
		.Show  = decoder.ATTEMPT_BYTES + 1,
		.Play  = decoder.ATTEMPT_BYTES,
		.Check = 0,
	}
	lengths := LENGTHS
	for mode in ([?]picture.Mode{.Show, .Play}) {
		id = Host_submit(
			&test.host,
			{
				mode = mode,
				file = attemptFile(.ReserveSharedMemoryFirst, lengths[mode]),
				boxWidth = 9,
				boxHeight = 9,
			},
		)
		result = TestHost_result(t, &test)
		delete(result.pixels)
		testing.expectf(
			t,
			result.id == id && result.outcome == .Crashed,
			"%v: its picture was taken: %v",
			mode,
			result.outcome,
		)
	}
	TestHost_expectOwnPictures(t, &test)
}

// A player that was taken over works on without being asked for anything. The host sees it, and the
// client hears of that at once.
@(test)
testPlayersHaveLittleProcessorTime :: proc(t: ^testing.T) {
	path, ok := decoderFor(t, ATTEMPTS)
	if !ok {
		return
	}
	test: TestHost
	TestHost_init(&test, path)
	defer Host_destroy(&test.host)
	id := Host_submit(
		&test.host,
		{
			mode = .Play,
			file = attemptFile(.WorksWithoutBeingAsked),
			boxWidth = 9,
			boxHeight = 9,
		},
	)
	result := TestHost_result(t, &test)
	delete(result.pixels)
	testing.expectf(t, result.id == id && result.outcome == .Shown, "%v", result.outcome)
	result = TestHost_result(t, &test)
	testing.expectf(t, result.id == id && result.outcome == .Crashed, "%v", result.outcome)
	used := result.usage.processor
	limit := PLAY_PROCESSOR_SECONDS * time.Second
	testing.expectf(t, used > limit && used < 2 * limit, "it was ended after %v", used)
	TestHost_expectOwnPictures(t, &test)
}

// The limit is for each picture, otherwise a GIF would end after a while. And what plays goes after
// everything else.
@(test)
testPlayersGoOnBehindOthers :: proc(t: ^testing.T) {
	path, ok := decoderFor(t, ORDINARY)
	if !ok {
		return
	}
	shown := startWith(t, path, ALL_RULES, #load("../../picture-decoder/testdata/png-rgba.png"))
	class := GetPriorityClass(shown.process)
	testing.expectf(t, class == windows.NORMAL_PRIORITY_CLASS, "to show a picture: %x", class)
	Process_end(&shown, false)

	process := startWith(t, path, ALL_RULES, makeSlowGIF(), .Play)
	defer {
		delete(process.pixels)
		Process_end(&process, false)
	}
	class = GetPriorityClass(process.process)
	testing.expectf(t, class == windows.BELOW_NORMAL_PRIORITY_CLASS, "to play one: %x", class)
	pictures := 0
	for process.processor <= 2 * PLAY_PROCESSOR_SECONDS * time.Second {
		event, outcome := waitForEvent(&process)
		testing.expectf(t, event == .Picture, "picture %d: %v, %v", pictures, event, outcome)
		if event != .Picture {
			return
		}
		pictures += 1
		tooMuch := Process_takesTooMuch(&process, time.tick_now(), true)
		testing.expectf(t, !tooMuch, "ended at picture %d", pictures)
		delete(process.pixels)
		process.pixels = nil
		Process_next(&process, PATIENCE)
	}
}

// Players for as many minutes as LONG_ENV says; without it nothing happens here, because it takes
// long to show something. Windows does work of its own in every process after a while. That ended
// players 300 s after their start, as long as they had the handles of the thread pool.
@(private = "file")
LONG_ENV :: "HAYCHAT_PICTURE_LONG_MINUTES"

@(test)
testPlayersLiveLong :: proc(t: ^testing.T) {
	minutes, _ := strconv.parse_int(os.get_env(LONG_ENV, context.temp_allocator))
	path, ok := decoderFor(t, ORDINARY)
	if !ok || minutes <= 0 {
		return
	}
	Player :: struct {
		name:     string,
		file:     []u8,
		waits:    bool, // after its first picture, until the end
		process:  Process,
		pictures: int,
		asked:    bool, // for a picture that has not come yet
		ended:    bool,
	}
	small: []u8 = #load("../../picture-decoder/testdata/gif-background.gif")
	players := [?]Player {
		{name = "small, plays", file = small},
		{name = "small, waits", file = small, waits = true},
		{name = "large, plays", file = makeLargeGIF()},
		{name = "large, waits", file = makeLargeGIF(), waits = true},
	}
	for &player in players {
		player.process = startWith(t, path, ALL_RULES, player.file, .Play, 1000)
		player.asked = true // the first one comes by itself
	}
	defer for &player in players {
		delete(player.process.pixels)
		Process_end(&player.process, false)
	}
	ask :: proc(player: ^Player) {
		if !player.asked && !player.ended {
			player.asked = true
			Process_next(&player.process, PATIENCE)
		}
	}
	// Takes its picture, and says so when the player is no more.
	step :: proc(t: ^testing.T, player: ^Player) {
		process := &player.process
		if player.ended {
			return
		}
		if windows.WaitForSingleObject(process.process, 0) != windows.WAIT_TIMEOUT {
			player.ended = true
			exitCode: u32
			windows.GetExitCodeProcess(process.process, &exitCode)
			testing.expectf(
				t,
				false,
				"%s: ended after %v and %d pictures, exit code %x",
				player.name,
				time.tick_since(process.started),
				player.pictures,
				exitCode,
			)
			return
		}
		if !player.asked {
			return
		}
		if event, _ := Process_step(process); event == .Picture {
			player.pictures += 1
			player.asked = false
			delete(process.pixels)
			process.pixels = nil
		}
	}
	started := time.tick_now()
	for time.tick_since(started) < time.Duration(minutes) * time.Minute {
		for &player in players {
			step(t, &player)
			if !player.waits {
				ask(&player)
			}
		}
		time.sleep(picture.ANIMATION_BEAT_MS * time.Millisecond)
	}
	for &player in players {
		ask(&player)
		before := player.pictures
		since := time.tick_now()
		for player.asked && !player.ended && time.tick_since(since) < PATIENCE {
			step(t, &player)
			time.sleep(time.Millisecond)
		}
		testing.expectf(
			t,
			player.ended || player.pictures > before,
			"%s: no picture after %v, %d before",
			player.name,
			time.tick_since(started),
			before,
		)
		log.infof("%s: %d pictures", player.name, player.pictures)
	}
}

// Not even one that was taken over. A decoder that shows a picture has no such limit, so there the
// same attempt works.
@(test)
testPlayersCannotRaiseTheirPriority :: proc(t: ^testing.T) {
	path, ok := decoderFor(t, ATTEMPTS)
	if !ok {
		return
	}
	for expected in ([?]struct {
			mode:   picture.Mode,
			length: int,
			event:  Event,
			class:  u32,
		} {
			{.Show, decoder.ATTEMPT_BYTES + 1, .Ended, windows.ABOVE_NORMAL_PRIORITY_CLASS},
			{.Play, decoder.ATTEMPT_BYTES, .Picture, windows.BELOW_NORMAL_PRIORITY_CLASS},
		}) {
		file := attemptFile(.RaisePriority, expected.length)
		process := startWith(t, path, ALL_RULES, file, expected.mode)
		defer {
			delete(process.pixels)
			Process_end(&process, false)
		}
		// It sends its picture after the attempt.
		event, outcome := waitForEvent(&process)
		testing.expectf(
			t,
			event == expected.event && outcome == .Shown,
			"%v: %v, %v",
			expected.mode,
			event,
			outcome,
		)
		class := GetPriorityClass(process.process)
		testing.expectf(t, class == expected.class, "%v has %x", expected.mode, class)
	}
}

// The job's last handle goes with the client, however that one ends.
@(test)
testDecoderEndsWithTheJob :: proc(t: ^testing.T) {
	path, ok := decoderFor(t, ATTEMPTS)
	if !ok {
		return
	}
	process := startWith(t, path, ALL_RULES, attemptFile(.EndlessLoop))
	defer Process_end(&process, false)
	time.sleep(50 * time.Millisecond)
	runs := windows.WaitForSingleObject(process.process, 0) == windows.WAIT_TIMEOUT
	testing.expect(t, runs, "expected it to run")
	windows.CloseHandle(process.job)
	process.job = nil
	ended := windows.WaitForSingleObject(process.process, 10_000) == windows.WAIT_OBJECT_0
	testing.expect(t, ended, "expected it to end with its job")
}

// Another program that the client started at the same moment may have the decoder's ends of the
// pipes. This process stands for it.
@(test)
testNoticesTheEndWhenAPipeStaysOpen :: proc(t: ^testing.T) {
	path, ok := decoderFor(t, ATTEMPTS)
	if !ok {
		return
	}
	process := startWith(t, path, ALL_RULES, attemptFile(.EndlessLoop))
	defer Process_end(&process, false)
	kept := make([dynamic]windows.HANDLE, context.temp_allocator)
	defer closeHandles(..kept[:])
	for number := uintptr(4); number < 4096; number += 4 {
		copied: windows.HANDLE
		if windows.DuplicateHandle(
			process.process,
			windows.HANDLE(number),
			windows.GetCurrentProcess(),
			&copied,
			0,
			false,
			windows.DUPLICATE_SAME_ACCESS,
		) {
			FILE_TYPE_PIPE :: 3
			if windows.GetFileType(copied) == FILE_TYPE_PIPE {
				append(&kept, copied)
			} else {
				windows.CloseHandle(copied)
			}
		}
	}
	testing.expectf(t, len(kept) == 2, "expected its two pipes, not %d", len(kept))
	event, _ := Process_step(&process)
	testing.expectf(t, event == .Waiting, "before its end: %v", event)
	windows.TerminateProcess(process.process, 1)
	windows.WaitForSingleObject(process.process, 10_000)
	event, _ = Process_step(&process)
	testing.expectf(t, event == .Ended, "after its end: %v", event)
}

// What the client left open for other programs it starts is not passed on.
@(test)
testDecoderStartsClean :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	path, ok := decoderFor(t, ATTEMPTS)
	if !ok {
		return
	}
	inherit := windows.SECURITY_ATTRIBUTES {
		nLength        = size_of(windows.SECURITY_ATTRIBUTES),
		bInheritHandle = true,
	}
	event := windows.CreateEventW(&inherit, true, false, nil)
	defer windows.CloseHandle(event)
	process := startWith(t, path, ALL_RULES, attemptFile(.OneByteThenNothing))
	defer Process_end(&process, false)
	for time.tick_since(process.started) < PATIENCE && process.readCount == 0 {
		_, _ = Process_step(&process)
		time.sleep(time.Millisecond)
	}
	CompareObjectHandles :: #type proc "system" (first, second: windows.HANDLE) -> windows.BOOL
	compare := CompareObjectHandles(
		windows.GetProcAddress(
			windows.GetModuleHandleW(windows.L("kernelbase.dll")),
			"CompareObjectHandles",
		),
	)
	testing.expect(t, compare != nil, "expected a way to compare handles")
	copied: windows.HANDLE
	if compare != nil &&
	   windows.DuplicateHandle(
		   process.process,
		   event,
		   windows.GetCurrentProcess(),
		   &copied,
		   0,
		   false,
		   windows.DUPLICATE_SAME_ACCESS,
	   ) {
		testing.expect(t, !compare(copied, event), "the decoder inherited the client's event")
		windows.CloseHandle(copied)
	}
}

// Every wait of the host's thread has an end of its own on Windows. A host that has nothing to do
// must not spin.
@(test)
testHostSleepsWhenIdle :: proc(t: ^testing.T) {
	path, ok := decoderFor(t, ORDINARY)
	if !ok {
		return
	}
	test: TestHost
	TestHost_init(&test, path)
	defer Host_destroy(&test.host)
	TestHost_expectOwnPictures(t, &test)
	file: []u8 = #load("../../picture-decoder/testdata/gif-background.gif")
	_ = Host_submit(&test.host, {mode = .Play, file = file, boxWidth = 64, boxHeight = 64})
	result := TestHost_result(t, &test)
	delete(result.pixels)
	testing.expectf(t, result.outcome == .Shown, "%v", result.outcome)
	processorTime :: proc(test: ^TestHost) -> time.Duration {
		sync.guard(&test.mutex)
		created, exited, kernel, user: windows.FILETIME
		GetThreadTimes(test.thread.win32_thread, &created, &exited, &kernel, &user)
		return time.Duration(transmute(i64)kernel + transmute(i64)user) * 100
	}
	before := processorTime(&test)
	time.sleep(time.Second)
	used := processorTime(&test) - before
	testing.expectf(t, used < 100 * time.Millisecond, "a paused GIF costs %v in a second", used)
}
