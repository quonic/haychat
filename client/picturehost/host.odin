package picturehost

// The client's side of the picture decoder (#142, docs/plan/2026-12-24-image-previews.md
// section 3). One thread starts a decoder process (picture-decoder/) for each picture, writes
// the file to it, reads the answer and the pixels, and ends it. The process may be under
// someone else's control, so everything it sends is checked, every wait has a deadline, and
// however it ends, only its own picture fails.
//
// Before the first picture the thread runs the decoder's check of itself. If that fails, or this is
// neither Linux nor Windows on x86-64, there are no pictures and Host_status says why. HayChat
// never decodes a picture anywhere else.
//
// Any thread may call the procedures here. Like client/ui, this package must not import
// HayChat types.

import "../picture"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// A path to use instead of the program next to the client, for tests.
DECODER_PATH_ENV :: "HAYCHAT_PICTURE_DECODER"

// Writing the file, the answer and all pixels; for an animation up to its first picture.
DEADLINE :: 5 * time.Second
// Each further picture of an animation, counted only while the client waits for it. Long, because a
// player goes after everything else on a busy computer. PLAY_PROCESSOR_SECONDS is what limits a
// file that is made to take long.
NEXT_DEADLINE :: 5 * time.Second
// The processor time a player gets from one picture to the next, and up to a second more. Then the
// kernel ends it, also one that works without being asked. The most a GIF's picture took is 0.13 s
// (docs/plan/2026-12-24-image-previews.md, section 7).
PLAY_PROCESSOR_SECONDS :: 1
// Whether the client may play what somebody sent. On Windows nothing holds a player to its processor
// time yet, or lets it go after everything else, so GIFs show their first picture there.
PLAYS :: ODIN_OS == .Linux

// How many decoders run at once. With picture.MODE_MEMORY_BYTES that is 0.9 GB at most.
SHOW_SLOTS :: 2
PLAY_SLOTS :: 4

JobID :: distinct u64

Job :: struct {
	mode:      picture.Mode, // Show or Play
	// At most picture.FILE_BYTES_MAX. Borrowed: it must stay as it is until the job's first
	// result was taken, also after Host_cancel.
	file:      []u8,
	// In pixels of the screen, 1 to picture.BOX_SIDE_MAX.
	boxWidth:  int,
	boxHeight: int,
	// Higher goes first; among equals the one that came first.
	priority:  int,
}

Outcome :: enum u8 {
	// The result has the pixels. A Show job ends with it, a Play job goes on: Host_next asks
	// for its next picture.
	Shown,
	// The decoder's word about the file; every one of these and those below ends the job.
	Failed,
	TooLarge,
	NotAPicture,
	MissingLibrary,
	// It ended too early or sent nonsense, or was not done in time. Only these two mean that
	// a file did harm.
	Crashed,
	TimedOut,
	// Host_cancel.
	Cancelled,
	// There are no pictures: see Host_status.
	Unavailable,
}

Result :: struct {
	id:         JobID,
	outcome:    Outcome,
	format:     picture.Format,
	animated:   bool, // a Play job can play it
	// The picture's own size, upright, and the size of pixels.
	realWidth:  int,
	realHeight: int,
	width:      int,
	height:     int,
	// How long a Play job's picture is shown.
	delayMS:    int,
	// The processor time a Play job's decoder has used since the picture before.
	processor:  time.Duration,
	// width * height * 4 bytes, red, green, blue, alpha (SDL's RGBA32), for .Shown only. The
	// caller deletes them with the allocator Host_init was called with.
	pixels:     []u8,
	// Only with Config.measure, and only once the job has ended.
	usage:      Usage,
}

Usage :: struct {
	duration:       time.Duration, // from starting the process to its last byte
	processor:      time.Duration,
	// The most memory it had in use, and the kernel's tables for it. 0 when it had ended
	// before the client could look.
	memoryBytes:    int,
	pageTableBytes: int,
}

Status :: enum u8 {
	// Nobody has asked for a picture yet.
	NotChecked,
	// Before the first picture, and again when an answer looks like another version's.
	Checking,
	Ready,
	// There are no pictures until the client starts again.
	NotOnThisSystem,
	DecoderMissing,
	OtherVersion,
	NotLockedDown,
	// Not locked down either, but updates of the system help.
	SystemTooOld,
	CheckFailed,
}

// A sentence for the settings and the diagnostic.
@(rodata)
STATUS_TEXTS := [Status]string {
	.NotChecked      = "Pictures have not been needed yet",
	.Checking        = "Checking the picture decoder",
	.Ready           = "Pictures are shown",
	.NotOnThisSystem = "Pictures are not available on this kind of computer",
	.DecoderMissing  = "Pictures need " + picture.PROGRAM_NAME + " next to HayChat",
	.OtherVersion    = "The picture decoder is from another version; restart HayChat",
	.NotLockedDown   = "Pictures are off: the decoder could not be locked down on this system",
	.SystemTooOld    = "Pictures are off: this Windows is too old to lock the decoder down. " +
		"Install its updates and start HayChat again.",
	.CheckFailed     = "Pictures are off: the decoder failed its own check",
}

Config :: struct {
	// Called when there is something to take or a new status, on any thread and inside the
	// host's lock: it may only wake the caller's loop.
	wake:         proc(userdata: rawptr),
	wakeUserdata: rawptr,
	// Fills in Result.usage, for the diagnostic and tests.
	measure:      bool,
	// "" is the program next to the client, or DECODER_PATH_ENV.
	decoderPath:  string,
	// 0 is DEADLINE; tests take a shorter one.
	deadline:     time.Duration,
}

Host :: struct {
	config:      Config,
	decoderPath: string,
	mutex:       sync.Mutex,
	// The rest is guarded by the mutex.
	status:      Status,
	webPVersion: u32, // 0 when libwebp is missing
	lastID:      JobID,
	queue:       [dynamic]QueuedJob,
	commands:    [dynamic]Command,
	results:     [dynamic]Result,
	stopping:    bool,
	thread:      ^thread.Thread,
	platform:    Platform,
	// DEADLINE, for the check, and NEXT_DEADLINE; only tests change them.
	checkDeadline: time.Duration,
	nextDeadline:  time.Duration,
}

@(private)
QueuedJob :: struct {
	using job:       Job,
	id:              JobID,
	// It ran already, its decoder answered as another version's does, and it waits here for what
	// the check says about that. It never starts again.
	waitsForVerdict: bool,
	usage:           Usage, // of that decoder
}

@(private)
Command :: struct {
	kind: enum u8 {
		Cancel,
		Next,
	},
	id:   JobID,
}

// Starts nothing yet: the thread comes with the first job or Host_check, and lives until
// Host_destroy. The host must not move while it does.
Host_init :: proc(host: ^Host, config: Config) {
	host^ = {
		config = config,
	}
	if host.config.deadline == 0 {
		host.config.deadline = DEADLINE
	}
	host.checkDeadline = DEADLINE
	host.nextDeadline = NEXT_DEADLINE
	host.queue.allocator = context.allocator
	host.commands.allocator = context.allocator
	host.results.allocator = context.allocator
	host.decoderPath = decoderPathFrom(config.decoderPath)
	host.config.decoderPath = ""
}

// Ends every decoder. Results that were not taken are deleted.
Host_destroy :: proc(host: ^Host) {
	sync.lock(&host.mutex)
	host.stopping = true
	worker := host.thread
	Platform_wakeThread(&host.platform)
	sync.unlock(&host.mutex)
	if worker != nil {
		thread.destroy(worker) // waits for it
	}
	Platform_destroy(&host.platform)
	for result in host.results {
		delete(result.pixels)
	}
	delete(host.results)
	delete(host.commands)
	delete(host.queue)
	delete(host.decoderPath)
	host^ = {}
}

// Never from the search path: only the program that came with this client.
@(private)
decoderPathFrom :: proc(configured: string) -> string {
	if configured != "" {
		return strings.clone(configured)
	}
	named := os.get_env(DECODER_PATH_ENV, context.allocator)
	if named != "" {
		return named
	}
	delete(named)
	folder, err := os.get_executable_directory(context.temp_allocator)
	if err != nil {
		return ""
	}
	NAME :: picture.PROGRAM_NAME + (".exe" when ODIN_OS == .Windows else "")
	path, _ := os.join_path({folder, NAME}, context.allocator)
	return path
}

// Runs the decoder's check of itself now instead of with the first picture. Host_status has
// the answer once wake was called and it is no longer Checking.
Host_check :: proc(host: ^Host) {
	sync.guard(&host.mutex)
	_ = startThread(host)
}

Host_status :: proc(host: ^Host) -> (status: Status, webPVersion: u32) {
	sync.guard(&host.mutex)
	return host.status, host.webPVersion
}

// Every job gets at least one result, and exactly one that ends it.
Host_submit :: proc(host: ^Host, job: Job) -> JobID {
	sync.guard(&host.mutex)
	host.lastID += 1
	id := host.lastID
	valid :=
		job.mode != .Check &&
		len(job.file) >= 1 &&
		len(job.file) <= picture.FILE_BYTES_MAX &&
		job.boxWidth >= 1 &&
		job.boxWidth <= picture.BOX_SIDE_MAX &&
		job.boxHeight >= 1 &&
		job.boxHeight <= picture.BOX_SIDE_MAX
	switch {
	case !valid:
		tooLarge := len(job.file) > picture.FILE_BYTES_MAX
		pushResult(host, {id = id, outcome = tooLarge ? .TooLarge : .Failed})
	case !startThread(host):
		pushResult(host, {id = id, outcome = .Unavailable})
	case:
		append(&host.queue, QueuedJob{job = job, id = id})
		Platform_wakeThread(&host.platform)
	}
	return id
}

// Asks for a Play job's next picture. Its deadline starts now.
Host_next :: proc(host: ^Host, id: JobID) {
	sync.guard(&host.mutex)
	append(&host.commands, Command{kind = .Next, id = id})
	Platform_wakeThread(&host.platform)
}

// Ends a job, whose last result is then Cancelled. Nothing happens if it has ended already.
Host_cancel :: proc(host: ^Host, id: JobID) {
	sync.guard(&host.mutex)
	append(&host.commands, Command{kind = .Cancel, id = id})
	Platform_wakeThread(&host.platform)
}

// The next result, if there is one. The caller owns its pixels.
Host_take :: proc(host: ^Host) -> (result: Result, ok: bool) {
	sync.guard(&host.mutex)
	if len(host.results) == 0 {
		return
	}
	result = host.results[0]
	ordered_remove(&host.results, 0)
	return result, true
}

// With the mutex held. False when there are no pictures on this system.
@(private)
startThread :: proc(host: ^Host) -> bool {
	if host.thread != nil {
		return true
	}
	if !Platform_start(&host.platform) {
		host.status = .NotOnThisSystem
		return false
	}
	host.status = .Checking
	host.thread = thread.create_and_start_with_data(host, decodeThread, context)
	if host.thread == nil {
		Platform_destroy(&host.platform)
		host.status = .CheckFailed
		return false
	}
	return true
}

// With the mutex held.
@(private)
pushResult :: proc(host: ^Host, result: Result) {
	append(&host.results, result)
	if host.config.wake != nil {
		host.config.wake(host.config.wakeUserdata)
	}
}
