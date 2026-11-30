#+build linux
package common

import "core:sys/linux"

// prctl's PR_SET_NAME: the calling thread's name in /proc/self/task/*/comm.
@(private = "file")
THREAD_NAME_PR_SET_NAME :: 15
// The kernel keeps at most 15 bytes and the terminating zero.
THREAD_NAME_MAX :: 15

// setThreadName names the calling thread, as `top -H` and /proc show it. Threads a native
// library starts later from this thread (libvpx's workers) take the same name, so
// dev/video-measure.sh can add up CPU time per pipeline stage. Longer names are cut.
setThreadName :: proc "contextless" (name: string) {
	buffer: [THREAD_NAME_MAX + 1]u8
	copy(buffer[:THREAD_NAME_MAX], name)
	_ = linux.prctl(THREAD_NAME_PR_SET_NAME, uint(uintptr(&buffer[0])), 0, 0, 0)
}
