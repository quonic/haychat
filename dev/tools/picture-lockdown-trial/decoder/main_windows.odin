package trial_decoder

// The locked-down half of the Windows trial (../README.md): HayChat's picture decoder with a
// Windows start instead of the Linux one, and the attempts to get out of the lock-down. The
// launcher locks it down from outside; the one thing left to do here is to give up the token it
// was started with (giveUpStartToken), before it reads anything.

import "../../../../client/picture"
import decoder "../../../../picture-decoder"
import "../../../../picture-decoder/attempts"
import "../blocks"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:sys/windows"

EXIT_USAGE :: 2
EXIT_NO_REQUEST :: 4

@(private = "file")
input: windows.HANDLE
@(private = "file")
output: windows.HANDLE

main :: proc() {
	windows.ExitProcess(run())
}

@(private = "file")
run :: proc() -> u32 {
	input = windows.GetStdHandle(windows.STD_INPUT_HANDLE)
	output = windows.GetStdHandle(windows.STD_OUTPUT_HANDLE)
	// Without core:os, which would bring shell32 and with it user32 to split this line.
	commandLine, _ := windows.wstring_to_utf8(windows.GetCommandLineW(), -1)
	if !strings.has_suffix(commandLine, " " + blocks.MODE_SHOW) {
		attempts.loadWindowSystemCalls()
	}
	if strings.has_suffix(commandLine, " " + blocks.MODE_ATTEMPT_WITH_START_TOKEN) {
		return attemptAsOrdered()
	}
	if !giveUpStartToken() {
		return picture.EXIT_NOT_LOCKED_DOWN
	}
	switch {
	case strings.has_suffix(commandLine, " " + blocks.MODE_SHOW):
		return show()
	case strings.has_suffix(commandLine, " " + blocks.MODE_ATTEMPT):
		return attemptAsOrdered()
	case strings.has_suffix(commandLine, " " + blocks.MODE_ATTEMPT_AS_NOBODY):
		return attemptAsOrdered(asNobody = true)
	}
	return EXIT_USAGE
}

// A token without any rights cannot even load the system's libraries. So the launcher gives the
// first thread a better one for the start, and this puts it back. Whether there was one is not
// asked: a refused question looks like "no", and the decoder would go on with the good token. What
// counts is that there is none afterwards.
@(private = "file")
giveUpStartToken :: proc() -> bool {
	none: windows.HANDLE
	if attempts.NtSetInformationThread(
		   windows.GetCurrentThread(),
		   attempts.THREAD_IMPERSONATION_TOKEN,
		   &none,
		   size_of(none),
	   ) !=
	   attempts.STATUS_SUCCESS {
		return false
	}
	type, length: u32
	status := attempts.NtQueryInformationToken(
		attempts.CURRENT_THREAD_TOKEN,
		attempts.TOKEN_TYPE,
		&type,
		size_of(type),
		&length,
	)
	return status == attempts.STATUS_NO_TOKEN
}

// As picture-decoder's main_linux_amd64.odin does it.
@(private = "file")
show :: proc() -> u32 {
	request: picture.Request
	if !readAll(mem.ptr_to_bytes(&request)) || !picture.Request_isValid(request) {
		return EXIT_NO_REQUEST
	}
	file := make([]u8, int(request.fileLength))
	if file == nil || !readAll(file) {
		return EXIT_NO_REQUEST
	}
	webp: decoder.WebP
	decoded := decoder.decodeFile(&webp, file, int(request.boxWidth), int(request.boxHeight))
	answer := picture.Answer {
		magic      = u32le(picture.MAGIC),
		result     = u8(decoded.result),
		format     = u8(decoded.format),
		animated   = u8(decoded.animated),
		realWidth  = u16le(decoded.realWidth),
		realHeight = u16le(decoded.realHeight),
		width      = u16le(decoded.width),
		height     = u16le(decoded.height),
	}
	if writeAll(mem.ptr_to_bytes(&answer)) && decoded.result == .Shown {
		_ = writeAll(slice.to_bytes(decoded.pixels))
	}
	waitForEnd()
	return 0
}

@(private = "file")
attemptAsOrdered :: proc(asNobody := false) -> u32 {
	order: blocks.Order
	if !readAll(mem.ptr_to_bytes(&order)) || u32(order.magic) != blocks.MAGIC {
		return EXIT_NO_REQUEST
	}
	text := make([]u8, int(order.targetsLength))
	if !readAll(text) || order.attempt > u8(max(attempts.Attempt)) {
		return EXIT_NO_REQUEST
	}
	targets: attempts.TargetTexts
	rest := string(text)
	for &target in targets {
		target, _ = strings.split_iterator(&rest, "\n")
	}
	result: attempts.Result
	if status := asNobody ? attempts.NtImpersonateAnonymousToken(windows.GetCurrentThread()) : 0;
	   status == attempts.STATUS_SUCCESS {
		result = attempts.attempt(attempts.Attempt(order.attempt), &targets)
	} else {
		result = {outcome = .NotReached, code = u32(status)}
	}
	report := blocks.Report {
		magic      = u32le(blocks.MAGIC),
		outcome    = u8(result.outcome),
		code       = u32le(result.code),
		megabytes  = u32le(result.megabytes),
		textLength = u32le(len(result.text)),
	}
	_ = writeAll(mem.ptr_to_bytes(&report))
	_ = writeAll(transmute([]u8)result.text)
	waitForEnd()
	return 0
}

@(private = "file")
readAll :: proc(bytes: []u8) -> bool {
	bytes := bytes
	for len(bytes) > 0 {
		count: u32
		if !windows.ReadFile(input, raw_data(bytes), u32(len(bytes)), &count, nil) || count == 0 {
			return false
		}
		bytes = bytes[count:]
	}
	return true
}

@(private = "file")
writeAll :: proc(bytes: []u8) -> bool {
	bytes := bytes
	for len(bytes) > 0 {
		count: u32
		if !windows.WriteFile(output, raw_data(bytes), u32(len(bytes)), &count, nil) {
			return false
		}
		bytes = bytes[count:]
	}
	return true
}

// Returns only when the launcher is gone, which otherwise ends this process.
@(private = "file")
waitForEnd :: proc() {
	byte: [1]u8
	_ = readAll(byte[:])
}
