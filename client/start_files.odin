package client

import "core:os"
import "core:sync"
import "core:time"

// The files of the profile that a start reads (#449). On Windows a virus scanner, a backup or a
// sync program often has a file open for a moment and lets nobody else read it. Such a file is
// there, so it must not be taken for one that is missing: then something new would be made in its
// place. Without a key store every contact would be a new one, and nobody would hear that a
// server gives out another key for them.
//
// So everything here waits for a file that is in use, START_WAIT_MAX in all, and then says that it
// is. A file that is missing, damaged or may not be read is no reason to wait, and neither is
// anything on Linux, where no program keeps others from reading (deleteReadProblem).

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
	InUse, // Another program has it open
	Failed, // For another reason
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

// All of the file at path. data is the caller's, err is for .Failed and .InUse. Without waits one
// that is in use is .InUse at once.
startFileRead :: proc(
	path: string,
	allocator := context.allocator,
	waits := true,
) -> (
	data: []u8,
	state: StartFileState,
	err: os.Error,
) {
	for {
		data, err = os.read_entire_file_from_path(path, allocator)
		state = startFileState(path, err)
		if state == .Read {
			return
		}
		delete(data, allocator)
		data = nil
		if state != .InUse || !waits || !startWaitStep() {
			return
		}
	}
}

// Whether another program keeps the file at path to itself; with waits also after waiting for it.
startFileIsInUse :: proc(path: string, waits := true) -> bool {
	for {
		file, err := os.open(path)
		if err == nil {
			os.close(file)
		}
		if startFileState(path, err) != .InUse {
			return false
		}
		if !waits || !startWaitStep() {
			return true
		}
	}
}

// What err says, which came of opening or reading the file at path.
@(private = "file")
startFileState :: proc(path: string, err: os.Error) -> StartFileState {
	when ODIN_TEST {
		if deleteReadTestHook != nil {
			if problem, _ := deleteReadTestHook(path); problem != .None {
				return problem == .InUse ? .InUse : .Failed
			}
		}
	}
	if err == nil {
		return .Read
	}
	if err == .Not_Exist {
		// A link to a file that is not there now, on a disk that is not mounted say, is one all the
		// same: a new file would replace the link.
		_, linkErr := os.lstat(path, context.temp_allocator)
		return linkErr == nil ? .Failed : .Missing
	}
	problem, _ := deleteReadProblem(path, err)
	return problem == .InUse ? .InUse : .Failed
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
