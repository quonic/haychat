#+build linux
package silentbus

// What a test with a bus of its own leaves behind when it fails (#292): a failed assert runs no
// defer, and so does a test that is ended because it took too long.

import "core:os"
import "core:strings"
import "core:sys/linux"
import "core:testing"
import "core:time"

// A client that waits for good would otherwise hold up the whole suite. No test here takes more
// than a few seconds; the rest is for a busy computer.
TEST_LIMIT :: 60 * time.Second

@(private = "file")
Leftovers :: struct {
	daemon: linux.Pid, // 0: none
	path:   string,
}

// Ends the test when it has not finished TEST_LIMIT from now, and in every case removes the socket
// at path and ends the dbus-daemon, also one that a test has stopped with SIGSTOP. Nothing happens
// to what the test cleaned up itself.
cleanUpAfter :: proc(t: ^testing.T, path: string, daemon := 0) {
	testing.set_fail_timeout(t, TEST_LIMIT)
	leftovers := new(Leftovers)
	leftovers.daemon = linux.Pid(daemon)
	leftovers.path = strings.clone(path)
	// Not anything of the test's own stack, which may be gone by then.
	testing.cleanup(t, proc(data: rawptr) {
			leftovers := (^Leftovers)(data)
			if leftovers.daemon != 0 {
				// A daemon that the test has waited for is no child of ours any more.
				pid, err := linux.wait4(leftovers.daemon, nil, {.WNOHANG}, nil)
				if err == .NONE && pid == 0 {
					_ = linux.kill(leftovers.daemon, .SIGKILL)
					_, _ = linux.wait4(leftovers.daemon, nil, {}, nil)
				}
			}
			_ = os.remove(leftovers.path)
			delete(leftovers.path)
			free(leftovers)
		}, leftovers)
}
