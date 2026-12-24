package client

import "core:sync"
import "core:testing"

// Holds mutex, which guards a package-level stub or recorder, until the test ends however it
// ends, and then runs restore (nil for none) before letting go.
//
// A failed assert stops the test's thread without running its defers. A lock released by one is
// then held for good, and every later test that takes it waits forever: one failure stalls the
// whole suite. The runner calls testing.cleanup after a failed assert too, on its own thread.
// So restore must not assert, and must undo everything the next holder would trip over.
//
// Take a lock once in a test, never in a loop: it is held to the end, or to testReleaseLock.
//
// A test that needs several locks takes them in the order of everybody else, or two tests wait for
// each other: those of dmTestBegin or roomChainTestBegin first, then
// messageChangeSendBridgeTestMutex, then messageReportBridgeTestMutex (messageReportTestBegin).
testHoldLock :: proc(t: ^testing.T, mutex: ^sync.Mutex, restore: proc() = nil) {
	for held in t.cleanups {
		assert(held.user_data != mutex, "this test holds the lock already")
	}
	sync.mutex_lock(mutex)
	testing.cleanup(t, proc(data: rawptr) {
		sync.mutex_unlock((^sync.Mutex)(data))
	}, mutex)
	if restore != nil {
		// Cleanups run last registered first: this one before the unlock.
		testing.cleanup(t, proc(data: rawptr) {
			(cast(proc())data)()
		}, rawptr(restore))
	}
}

// Lets go of the last lock taken with testHoldLock before the test ends, for a test that takes it
// again: its cleanups run now instead.
testReleaseLock :: proc(t: ^testing.T, mutex: ^sync.Mutex) {
	for len(t.cleanups) > 0 {
		last := pop(&t.cleanups)
		context = last.ctx
		last.procedure(last.user_data)
		if last.user_data == mutex {
			return
		}
	}
	assert(false, "this test does not hold the lock")
}
