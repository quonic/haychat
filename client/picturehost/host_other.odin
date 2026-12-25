#+build !linux, !amd64
#+build !windows, !amd64
package picturehost

// Everywhere but on Linux and Windows on x86-64: no pictures, because no lock-down has been
// written and proven for the decoder there (P4 of docs/plan/2026-12-24-image-previews.md).

Platform :: struct {}

@(private)
Platform_start :: proc(platform: ^Platform) -> bool {
	return false
}

@(private)
Platform_wakeThread :: proc(platform: ^Platform) {}

@(private)
Platform_destroy :: proc(platform: ^Platform) {}

@(private)
decodeThread :: proc(data: rawptr) {}
