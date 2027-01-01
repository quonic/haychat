package client

import "../common"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"

// The files of the profile that a start reads (#449). On Windows a virus scanner, a backup or a
// sync program often has a file open for a moment and lets nobody else read it. Such a file is
// there, so it must not be taken for one that is missing: then something new would be made in its
// place. Without a key store every contact would be a new one, and nobody would hear that a
// server gives out another key for them.
//
// So everything here waits for a file that is in use, START_WAIT_MAX in all, and then says that it
// is. One that HayChat may not read is waited for as well on Windows, where some scanners refuse a
// file in place of holding it (deleteReadProblem). If a file is there and still cannot be read, for
// whatever reason, nobody knows what is in it: without it there is no start. Only one that is
// missing is made anew, and only one that was read can be damaged. Neither is a reason to wait,
// and nothing is on Linux, where no program keeps others from reading.

// For all files of one start together, like a deletion (PROFILE_DELETE_WAIT_MAX).
START_WAIT_MAX :: 3 * time.Second
@(private = "file")
START_WAIT_STEP :: 50 * time.Millisecond

// What of START_WAIT_MAX is used up. The threads of a client share it; each test has its own.
when ODIN_TEST {
	@(private = "file", thread_local)
	startWaited: time.Duration
} else {
	@(private = "file")
	startWaited: time.Duration
}

StartFileState :: enum u8 {
	Read,
	Missing, // It is not there, and only then may a new one be made
	InUse, // It is there, and another program has it open
	Failed, // It is there, and cannot be read for another reason (cause)
}

// A start begins: when it takes the profile's lock (profileLockTakeForProcess), which is the first
// file that it can have to wait for. Or something has waited that long already.
startWaitBegin :: proc(waited: time.Duration = 0) {
	when ODIN_TEST {
		startWaited = waited
	} else {
		sync.atomic_store(&startWaited, waited)
	}
}

startWaitUsed :: proc() -> time.Duration {
	when ODIN_TEST {
		return startWaited
	} else {
		return sync.atomic_load(&startWaited)
	}
}

// All of the file at path. data is the caller's, cause is for .Failed and .InUse. Without waits one
// that cannot be read now is that at once.
startFileRead :: proc(
	path: string,
	allocator := context.allocator,
	waits := true,
) -> (
	data: []u8,
	state: StartFileState,
	cause: os.Error,
) {
	for {
		err: os.Error
		again: bool
		data, err = os.read_entire_file_from_path(path, allocator)
		state, again, cause = startFileState(path, err)
		if state == .Read {
			return
		}
		delete(data, allocator)
		data = nil
		if !again || !waits || !startWaitStep() {
			return
		}
	}
}

// Whether the file at path can be read, as startFileRead says it. It reads all of it: another
// program can have locked a part, and then the file opens all the same.
startFileLook :: proc(path: string, waits := true) -> (state: StartFileState, cause: os.Error) {
	data: []u8
	data, state, cause = startFileRead(path, context.allocator, waits)
	common.wipeAndDeleteBytes(&data)
	return
}

// Why there is no start without the file at path, which is .InUse or .Failed. Without one of either
// kind .None is. The caller frees it.
startFileError :: proc(path: string, state: StartFileState, cause: os.Error) -> ConfigError {
	switch state {
	case .Read, .Missing:
		return {}
	case .InUse:
		return {kind = .FileInUse, path = strings.clone(path), cause = cause}
	case .Failed:
		return {kind = .FileUnread, path = strings.clone(path), cause = cause}
	}
	return {}
}

// What .Failed came of, for the user.
startFileCauseText :: proc(cause: os.Error) -> string {
	switch cause {
	case .Is_Dir:
		return "it is a folder"
	case .Not_Exist:
		return "it is a link to a file that is not there"
	}
	return os.error_string(cause)
}

// What err says, which came of reading the file at path. again: another try may go better.
@(private = "file")
startFileState :: proc(
	path: string,
	err: os.Error,
) -> (
	state: StartFileState,
	again: bool,
	cause: os.Error,
) {
	problem: DeleteReadProblem
	when ODIN_TEST {
		if deleteReadTestHook != nil {
			problem, again = deleteReadTestHook(path)
		}
	}
	if problem == .None {
		if err == nil {
			return .Read, false, nil
		}
		if err == .Not_Exist {
			// A link to a file that is not there now, on a disk that is not mounted say, is one all
			// the same: a new file would replace the link.
			_, linkErr := os.lstat(path, context.temp_allocator)
			return linkErr == nil ? .Failed : .Missing, false, err
		}
		if os.is_dir(path) {
			return .Failed, false, .Is_Dir // Windows says that it may not be read.
		}
		problem, again = deleteReadProblem(path, err)
	}
	if problem == .InUse {
		return .InUse, again, err
	}
	return .Failed, again, problem == .NotAllowed ? .Permission_Denied : err
}

// Waits a little, unless the start has waited long enough.
startWaitStep :: proc() -> bool {
	waited: time.Duration
	when ODIN_TEST {
		waited = startWaited
		startWaited += START_WAIT_STEP
	} else {
		waited = sync.atomic_add(&startWaited, START_WAIT_STEP)
	}
	if waited >= START_WAIT_MAX {
		return false
	}
	time.sleep(START_WAIT_STEP)
	return true
}
