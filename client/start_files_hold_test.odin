#+build !windows
package client

import "core:os"
import "core:strings"

// A file that another program has open, for start_files_test.odin. Here no program can keep others
// from reading, so the hook says that it does. Nor from replacing it.

@(private = "file", thread_local)
held: struct {
	name:  string,
	reads: int, // that it still refuses; below zero: until startTestRelease
}

@(private = "file")
readHeld :: proc(path: string) -> (problem: DeleteReadProblem, again: bool) {
	if held.reads != 0 && strings.has_suffix(path, held.name) {
		held.reads -= 1
		return .InUse, true
	}
	return .None, false
}

// path is valid until startTestRelease. shortly: it can be read after a moment.
startTestHold :: proc(path: string, shortly := false) {
	slash := strings.last_index_byte(path, '/')
	held = {path[slash + 1:], shortly ? 4 : -1}
	deleteReadTestHook = readHeld
}

startTestRelease :: proc() {
	held = {}
	deleteReadTestHook = nil
}

@(private = "file", thread_local)
unreplaceable: string

// path can be read, and not replaced. It is valid until startTestReleaseReplacing.
startTestHoldReplacing :: proc(path: string) {
	unreplaceable = path
	fileWriteTestHook = proc(step: FileWriteStep, path: string) -> bool {
		return step == .Rename && path == unreplaceable
	}
}

startTestReleaseReplacing :: proc() {
	unreplaceable = ""
	fileWriteTestHook = nil
}

// Nobody may read the file at path but root, until startTestAllow.
startTestDeny :: proc(path: string) {
	assert(os.change_mode(path, os.perm(0o000)) == nil, "expected the mode changed")
}

startTestAllow :: proc(path: string) {
	assert(os.change_mode(path, os.perm(0o600)) == nil, "expected the mode changed")
}
