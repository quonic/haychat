#+build !linux
package common

THREAD_NAME_MAX :: 15

// setThreadName names the calling thread on Linux (thread_name_linux.odin); elsewhere it does
// nothing.
setThreadName :: proc "contextless" (name: string) {
}
