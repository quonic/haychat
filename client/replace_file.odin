package client

// Renames a file over another one (#407): a download's part file, and what AtomicFile wrote.
//
// Windows does not replace a file that somebody has open. A virus scanner, an indexer or the
// server of a network share often has, for a moment, one that was written just before. So there
// this tries again for a while when Windows says "access denied" (5) or "sharing violation" (32).
// The same codes come from a permission that never goes away, which nothing tells apart from the
// outside, so how long it tries depends on who waits.

import "core:fmt"
import "core:hash"
import "core:os"
import "core:time"
import win "core:sys/windows"

ReplaceFilePatience :: enum {
	// For the window's thread: under a tenth of a second, plus what Windows' timer adds. After it
	// was in vain this thread does not wait for the same file again for REPLACE_FILE_PAUSE, so that
	// one which can never be replaced does not stop the window at every save.
	Short,
	// About half a second (435 ms in all), for a thread that nobody waits for, and on the window's
	// for a restore that the user has just started (State_keyBackupSaveStores).
	Long,
}

// Between the tries.
@(rodata)
REPLACE_FILE_WAITS := [?]time.Duration {
	5 * time.Millisecond,
	10 * time.Millisecond,
	20 * time.Millisecond,
	40 * time.Millisecond,
	// Only with .Long
	80 * time.Millisecond,
	120 * time.Millisecond,
	160 * time.Millisecond,
}
REPLACE_FILE_SHORT_WAITS :: 4
REPLACE_FILE_PAUSE :: time.Minute

// One try. again says that another one may go better. The seam that tests replace.
ReplaceFileProc :: #type proc(from, to: string) -> (err: os.Error, again: bool)

// A file for which a short wait was in vain, and when.
@(private = "file")
BlockedFile :: struct {
	path: u64, // fnv64a
	at:   time.Tick, // zero: none
}

// This thread's last ones. Several, because what blocks one file of a profile may block them all.
@(private = "file", thread_local)
blockedFiles: [4]BlockedFile

// For tests: lets this thread wait again at once.
replaceFileForgetWait :: proc() {
	blockedFiles = {}
}

@(private = "file")
blockedFileFind :: proc(path: u64) -> ^BlockedFile {
	for &file in blockedFiles {
		if file.at != {} && file.path == path {
			return &file
		}
	}
	return nil
}

// Takes the place of the oldest one, or of none.
@(private = "file")
blockedFileAdd :: proc(path: u64) {
	place := blockedFileFind(path)
	if place == nil {
		place = &blockedFiles[0]
		for &file in blockedFiles[1:] {
			if file.at._nsec < place.at._nsec {
				place = &file
			}
		}
	}
	place^ = {
		path = path,
		at   = time.tick_now(),
	}
}

// Renames from to to, replacing a file there. An error leaves both as they were, and is Windows'
// own code when somebody has a file open or it may not be replaced (fileErrorIsBlocked).
replaceFile :: proc(
	from, to: string,
	patience := ReplaceFilePatience.Short,
	try: ReplaceFileProc = replaceFileOnce,
	isQuiet := false,
) -> os.Error {
	waits := REPLACE_FILE_WAITS[:]
	path := hash.fnv64a(transmute([]u8)to)
	blocked := blockedFileFind(path)
	if patience == .Short {
		waits = waits[:REPLACE_FILE_SHORT_WAITS]
		if blocked != nil && time.tick_since(blocked.at) < REPLACE_FILE_PAUSE {
			waits = nil
		}
	}
	start := time.tick_now()
	err, again := try(from, to)
	first := err
	for wait in waits {
		if !again {
			break
		}
		time.sleep(wait)
		err, again = try(from, to)
	}
	waited := time.duration_milliseconds(time.tick_since(start))
	if err == nil {
		if blocked != nil {
			blocked^ = {}
		}
		if first != nil {
			fmt.printfln("[Info] A file was replaced after %.0f ms: %v", waited, first)
		}
		return nil
	}
	if again && patience == .Short && len(waits) > 0 {
		blockedFileAdd(path)
	}
	if !isQuiet {
		fmt.eprintfln("[Warning] A file could not be replaced in %.0f ms: %v", waited, err)
	}
	return err
}

replaceFileOnce :: proc(from, to: string) -> (err: os.Error, again: bool) {
	err = os.rename(from, to)
	when ODIN_OS == .Windows {
		// core:os has one error for both codes.
		if err == .Permission_Denied {
			code := win.GetLastError()
			if code != win.ERROR_SHARING_VIOLATION {
				// Also when os.rename's own cleaning up left another one.
				code = win.ERROR_ACCESS_DENIED
			}
			err = os.Platform_Error(code)
			// A folder in the file's place stays.
			again = !os.is_dir(to)
		}
	}
	return
}

// Whether replaceFile failed because somebody has a file open or it may not be replaced, which
// only the user can do something about.
fileErrorIsBlocked :: proc(err: os.Error) -> bool {
	when ODIN_OS == .Windows {
		return err == os.Platform_Error(5) || err == os.Platform_Error(32)
	} else {
		return false
	}
}

// Why a file could not be put at path, for the user (temp).
replaceFileErrorText :: proc(path: string, err: os.Error) -> string {
	if os.is_dir(path) {
		return "a folder has this name"
	}
	if fileErrorIsBlocked(err) {
		code, _ := err.(os.Platform_Error)
		return fmt.tprintf(
			"another program may have the file open, or you may not change it (Windows error %d)",
			i32(code),
		)
	}
	return fmt.tprintf("%v", err)
}
