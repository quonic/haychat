package trial_launcher

// Decoding through a locked-down decoder: whether it works, what a start costs, how much memory a
// picture takes, and from which folders.

import "../../../../picture-decoder/attempts/targeting"
import "../../../../client/picture"
import "../blocks"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/windows"
import "core:time"

@(private = "file")
DECODE_TIMEOUT_MS :: 10_000
@(private = "file")
BOX_SIDE :: 480

// 8 x 8 pixels of CHECK_COLOUR, the ones the decoder on Linux checks itself with.
@(private = "file", rodata)
CHECK_PNG := #load("../../../../picture-decoder/testdata/check.png")
@(private = "file", rodata)
CHECK_JPEG := #load("../../../../picture-decoder/testdata/check.jpg")
@(private = "file", rodata)
CHECK_GIF := #load("../../../../picture-decoder/testdata/check.gif")
@(private = "file")
CHECK_COLOUR :: [4]int{200, 90, 40, 255}
@(private = "file")
CHECK_TOLERANCE :: 8

Decoding :: struct {
	started:              Started,
	begun:                time.Tick,
	createdMS, answeredMS: f64,
	answer:               picture.Answer,
	pixels:               [][4]u8,
}

// "" when all went well.
@(private = "file")
Decoding_start :: proc(
	decoding: ^Decoding,
	program: windows.wstring,
	layers: Layers,
) -> (
	problem: string,
) {
	decoding.begun = time.tick_now()
	error: StartError
	decoding.started, error = startDecoder(
		program,
		blocks.MODE_SHOW,
		layers,
		picture.MODE_MEMORY_BYTES[.Show],
	)
	if failure, failed := error.(StartFailure); failed {
		return fmt.tprintf("%s: %s", failure.step, codeText(failure.code))
	}
	decoding.createdMS = msSince(decoding.begun)
	return
}

@(private = "file")
Decoding_ask :: proc(decoding: ^Decoding, file: []u8) -> bool {
	request := picture.Request {
		magic      = u32le(picture.MAGIC),
		boxWidth   = BOX_SIDE,
		boxHeight  = BOX_SIDE,
		fileLength = u32le(len(file)),
	}
	return(
		Started_write(&decoding.started, mem.ptr_to_bytes(&request), DECODE_TIMEOUT_MS) == .Done &&
		Started_write(&decoding.started, file, DECODE_TIMEOUT_MS) == .Done \
	)
}

@(private = "file")
Decoding_read :: proc(decoding: ^Decoding) -> (problem: string) {
	started := &decoding.started
	answer := &decoding.answer
	if transfer := Started_read(started, mem.ptr_to_bytes(answer), DECODE_TIMEOUT_MS);
	   transfer != .Done {
		code: u32
		windows.WaitForSingleObject(started.process, transfer == .Ended ? DECODE_TIMEOUT_MS : 0)
		windows.GetExitCodeProcess(started.process, &code)
		return fmt.tprintf("no answer: %v, exit code %s", transfer, codeText(code))
	}
	if !picture.Answer_isValid(answer^, BOX_SIDE, BOX_SIDE) {
		return "an answer that makes no sense"
	}
	if picture.AnswerResult(answer.result) != .Shown {
		return fmt.tprint(picture.AnswerResult(answer.result))
	}
	decoding.pixels = make([][4]u8, int(answer.width) * int(answer.height))
	if Started_read(started, slice.to_bytes(decoding.pixels), DECODE_TIMEOUT_MS) != .Done {
		return "the pixels did not come"
	}
	decoding.answeredMS = msSince(decoding.begun)
	return
}

@(private = "file")
Decoding_end :: proc(decoding: ^Decoding) {
	delete(decoding.pixels)
	Started_end(&decoding.started)
}

// From the start to the end of one decoder.
@(private = "file")
decodeOnce :: proc(
	program: windows.wstring,
	layers: Layers,
	file: []u8,
) -> (
	createdMS, answeredMS: f64,
	problem: string,
) {
	decoding: Decoding
	defer Decoding_end(&decoding)
	if problem = Decoding_start(&decoding, program, layers); problem != "" {
		return
	}
	// A decoder that ended is noticed when its answer is read.
	_ = Decoding_ask(&decoding, file)
	if problem = Decoding_read(&decoding); problem != "" {
		return
	}
	for pixel in decoding.pixels {
		for wanted, channel in CHECK_COLOUR {
			if len(decoding.pixels) == 64 && abs(int(pixel[channel]) - wanted) > CHECK_TOLERANCE {
				return 0, 0, "wrong pixels"
			}
		}
	}
	return decoding.createdMS, decoding.answeredMS, ""
}

// "PNG, JPEG and GIF", or what went wrong.
@(private = "file")
decodeAll :: proc(program: windows.wstring, layers: Layers) -> (text: string, ok: bool) {
	files := [?][]u8{CHECK_PNG, CHECK_JPEG, CHECK_GIF}
	for file in files {
		if _, _, problem := decodeOnce(program, layers, file); problem != "" {
			return problem, false
		}
	}
	return "PNG, JPEG and GIF decoded", true
}

showDecoding :: proc(program: windows.wstring) {
	say("\n== Does the decoder start and decode?\n")
	for lockDown in LOCK_DOWNS {
		text, ok := decodeAll(program, lockDown.layers)
		say("%-15s %s", lockDown.name, text)
		if lockDown.name == RECOMMENDED.name {
			expect(ok, "a decoder decodes under \"" + RECOMMENDED.name + "\"")
		}
	}
}

// How busy all processors were since the last call, in percent.
@(private = "file")
systemBusy :: proc() -> int {
	@(static) idleBefore, allBefore: u64
	idle, kernel, user: windows.FILETIME
	GetSystemTimes(&idle, &kernel, &user) // kernel includes idle
	idleNow := transmute(u64)idle
	allNow := transmute(u64)kernel + transmute(u64)user
	defer idleBefore, allBefore = idleNow, allNow
	if allNow == allBefore {
		return 0
	}
	return int(100 - 100 * (idleNow - idleBefore) / (allNow - allBefore))
}

// The program with some bytes more at its end: a file no virus scanner has seen. The caller
// removes it.
@(private = "file")
freshCopy :: proc(programPath, folder: string) -> (path: string, ok: bool) {
	path = strings.concatenate({folder, "\\", randomName("decoder-"), ".exe"})
	bytes, readError := os.read_entire_file(programPath, context.allocator)
	defer delete(bytes)
	if readError != nil {
		return path, false
	}
	changed := strings.concatenate({string(bytes), randomName("")})
	defer delete(changed)
	return path, os.write_entire_file(path, changed) == nil
}

@(private = "file")
STARTS :: 100
@(private = "file")
AT_ONCE :: 20
@(private = "file")
WAITING_STARTS :: 20

@(private = "file")
Times :: struct {
	least, middle, most95, most: f64,
}

@(private = "file")
Times_of :: proc(values: []f64) -> Times {
	slice.sort(values)
	return {
		values[0],
		values[len(values) / 2],
		values[len(values) * 95 / 100],
		values[len(values) - 1],
	}
}

showCost :: proc(programPath, folder: string) {
	say("\n== What a start costs, in ms, from asking Windows for the process to the pixels\n")
	_ = systemBusy()
	time.sleep(time.Second)
	say("The computer was %d %% busy in the second before.", systemBusy())
	say("least / middle / 95 %% / most of %d starts, one after the other, all taking turns:\n", STARTS)
	paths: [len(LOCK_DOWNS)]string
	created, answered: [len(LOCK_DOWNS)][STARTS]f64
	problems: [len(LOCK_DOWNS)]string
	failures: [len(LOCK_DOWNS)]int
	defer for path in paths {
		os.remove(path)
	}
	for &path in paths {
		path, _ = freshCopy(programPath, folder)
	}
	for start in 0 ..< STARTS {
		for lockDown, index in LOCK_DOWNS {
			problem: string
			created[index][start], answered[index][start], problem = decodeOnce(
				windows.utf8_to_wstring(paths[index]),
				lockDown.layers,
				CHECK_GIF,
			)
			if problem != "" {
				problems[index] = strings.clone(problem)
				failures[index] += 1
			}
		}
		free_all(context.temp_allocator)
	}
	busy := systemBusy()
	say("%-15s %-9s %-31s %s", "", "first", "to the pixels", "of it CreateProcess")
	for lockDown, index in LOCK_DOWNS {
		if problems[index] != "" {
			say("%-15s failed %d times: %s", lockDown.name, failures[index], problems[index])
			continue
		}
		first := answered[index][0]
		all, creating := Times_of(answered[index][:]), Times_of(created[index][:])
		say(
			"%-15s %6.1f    %5.1f / %5.1f / %5.1f / %6.1f %5.1f / %5.1f / %5.1f / %6.1f",
			lockDown.name,
			first,
			all.least,
			all.middle,
			all.most95,
			all.most,
			creating.least,
			creating.middle,
			creating.most95,
			creating.most,
		)
	}
	say("\n(%d %% busy while measuring)", busy)

	say("\n%d at once, until the last one's pixels are here; and one that waited, from the", AT_ONCE)
	say("request to the pixels, with what it holds while it waits:\n")
	decoded := false // all of them, under the recommended lock-down
	for lockDown, index in LOCK_DOWNS {
		if problems[index] != "" {
			continue
		}
		program := windows.utf8_to_wstring(paths[index], context.allocator)
		startedMS, doneMS, problem := decodeAtOnce(program, lockDown.layers)
		atOnce := problem == ""
		waited: [WAITING_STARTS]f64
		memory: windows.PROCESS_MEMORY_COUNTERS_EX2
		for &ms in waited {
			decoding: Decoding
			defer Decoding_end(&decoding)
			problem = problem == "" ? Decoding_start(&decoding, program, lockDown.layers) : problem
			time.sleep(50 * time.Millisecond)
			memory = memoryCounters(decoding.started.process)
			decoding.begun = time.tick_now()
			_ = Decoding_ask(&decoding, CHECK_GIF)
			problem = problem == "" ? Decoding_read(&decoding) : problem
			ms = decoding.answeredMS
		}
		if lockDown.name == RECOMMENDED.name {
			decoded = atOnce && problem == ""
		}
		if problem != "" {
			say("%-15s %s", lockDown.name, problem)
			continue
		}
		waiting := Times_of(waited[:])
		say(
			"%-15s started %5.1f, done %5.1f; waited %.2f / %.2f / %.2f, " +
			"holds %.1f MB (%.1f its own, %s shared)",
			lockDown.name,
			startedMS,
			doneMS,
			waiting.least,
			waiting.middle,
			waiting.most,
			f64(memory.WorkingSetSize) / (1 << 20),
			f64(memory.PagefileUsage) / (1 << 20),
			sharedText(memory),
		)
	}
	expect(
		decoded,
		fmt.tprintf(
			"under \"%s\" %d decoders in turn, %d at once and %d that waited all decode",
			RECOMMENDED.name,
			STARTS,
			AT_ONCE,
			WAITING_STARTS,
		),
	)
}

// All of them from one thread, as the client's decode thread would do it.
@(private = "file")
decodeAtOnce :: proc(
	program: windows.wstring,
	layers: Layers,
) -> (
	startedMS, doneMS: f64,
	problem: string,
) {
	decodings: [AT_ONCE]Decoding
	defer for &decoding in decodings {
		Decoding_end(&decoding)
	}
	begun := time.tick_now()
	for &decoding in decodings {
		if problem = Decoding_start(&decoding, program, layers); problem != "" {
			return
		}
		_ = Decoding_ask(&decoding, CHECK_GIF)
	}
	startedMS = msSince(begun)
	for &decoding in decodings {
		if problem = Decoding_read(&decoding); problem != "" {
			return
		}
	}
	return startedMS, msSince(begun), ""
}

// A picture of the tester's own, for the time and the memory it takes.
showPicture :: proc(program: windows.wstring, path: string) {
	file, error := os.read_entire_file(path, context.allocator)
	defer delete(file)
	if error != nil || len(file) == 0 || len(file) > picture.FILE_BYTES_MAX {
		say("the picture cannot be read, or is too large")
		return
	}
	decoding: Decoding
	defer Decoding_end(&decoding)
	problem := Decoding_start(&decoding, program, RECOMMENDED.layers)
	if problem == "" {
		_ = Decoding_ask(&decoding, file)
		problem = Decoding_read(&decoding)
	}
	limits: JobExtendedLimits
	QueryInformationJobObject(
		decoding.started.job,
		JOB_EXTENDED_LIMITS,
		&limits,
		size_of(limits),
		nil,
	)
	say(
		"%.1f MB, %d x %d: %s, %.0f ms, at most %.0f MB of %d",
		f64(len(file)) / (1 << 20),
		decoding.answer.realWidth,
		decoding.answer.realHeight,
		problem == "" ? "decoded" : problem,
		decoding.answeredMS,
		f64(limits.peakProcessMemory) / (1 << 20),
		picture.MODE_MEMORY_BYTES[.Show] >> 20,
	)
}

Place :: struct {
	name, folder: string,
	downloaded:   bool, // with Windows' mark that the file came from the internet
}

// "a file there: denied, as nobody: denied"
@(private = "file")
readBeside :: proc(
	program: windows.wstring,
	layers: Layers,
	path: string,
	targets: ^targeting.Targets,
) -> string {
	before := targets.texts[.File]
	defer targets.texts[.File] = before
	targets.texts[.File] = targeting.kernelNames(path, context.temp_allocator)
	return fmt.tprintf(
		"a file there: %s, as nobody: %s",
		Result_cell(runAttempt(program, layers, .ReadFile, targets), .ReadFile),
		Result_cell(
			runAttempt(program, layers, .ReadFile, targets, blocks.MODE_ATTEMPT_AS_NOBODY),
			.ReadFile,
		),
	)
}

showFolders :: proc(programPath: string, places: []Place, targets: ^targeting.Targets) {
	say("\n== From which folders?\n")
	say("In each one, the decoder in a new folder \"HayChat trial ä 日\", without a change to")
	say("anybody's permissions. Then whether an attempt can read a file beside it: FAT and")
	say("exFAT keep no permissions of their own.\n")
	failed := make([dynamic]string)
	for place in places {
		folder := strings.concatenate({place.folder, "\\HayChat trial ä 日 ", randomName("")})
		if os.make_directory(folder) != nil {
			say("%s: no folder can be made there", place.name)
			append(&failed, place.name)
			continue
		}
		defer os.remove(folder)
		path, ok := freshCopy(programPath, folder)
		defer os.remove(path)
		if ok && place.downloaded {
			mark := strings.concatenate({path, ":Zone.Identifier"})
			ok = os.write_entire_file(mark, "[ZoneTransfer]\r\nZoneId=3\r\n") == nil
		}
		secret := strings.concatenate({folder, "\\secret.txt"})
		defer os.remove(secret)
		ok &&= os.write_entire_file(secret, "only the launcher may read this\n") == nil
		say("%s%s", place.name, ok ? "" : ": the decoder cannot be copied there")
		if !ok {
			append(&failed, place.name)
			continue
		}
		for lockDown in LOCK_DOWNS {
			program := windows.utf8_to_wstring(path)
			text, decoded := decodeAll(program, lockDown.layers)
			if lockDown.name == RECOMMENDED.name && !decoded {
				append(&failed, place.name)
			}
			say(
				"    %-15s %s; %s",
				lockDown.name,
				text,
				readBeside(program, lockDown.layers, secret, targets),
			)
		}
	}
	text := fmt.tprintf(
		"under \"%s\" a decoder decodes from all %d folders",
		RECOMMENDED.name,
		len(places),
	)
	if len(failed) > 0 {
		names := strings.join(failed[:], "; ", context.temp_allocator)
		text = fmt.tprintf("%s, but NOT from: %s", text, names)
	}
	expect(len(failed) == 0, text)
}
