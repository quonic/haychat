#+build linux
package screencast

// Screen capture on Linux (#89 design 8.2, #210), with no HayChat types, like client/hotkey:
//
// - portal_linux.odin: the xdg-desktop-portal ScreenCast interface over D-Bus (libdbus-1 loaded
//   at runtime through client/dbusload). The desktop shows its own picker (monitors, and
//   windows where it offers them); the result is a PipeWire node and a socket to reach it.
// - pipewire_linux.odin: that PipeWire stream, through HayChat's C wrapper
//   libhaychat-screencast.so (native/), loaded at runtime.
// - x11_linux.odin: X11 capture of one monitor's rectangle of the root window with XShm
//   (libX11 and libXext loaded at runtime), the cursor drawn in through XFixes and the monitor
//   followed through mode changes with RandR when they are present.
//
// client/video_screen_linux.odin turns them into video sources (VideoSource).

import "core:sys/linux"

@(private)
closeFD :: proc(fd: i32) {
	if fd >= 0 {
		_ = linux.close(linux.Fd(fd))
	}
}

// The length of the NUL-terminated text at the start of buffer.
@(private)
cstringLength :: proc(buffer: []u8) -> int {
	for value, index in buffer {
		if value == 0 {
			return index
		}
	}
	return len(buffer)
}
