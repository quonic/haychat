#+build linux
package testhost

// Keeps the client's tests away from the computer they run on. A package whose tests can reach the
// desktop, the sound or the D-Bus session imports this one in a test file, and before its first
// test nothing of the user's session can be found any more: no display, no session bus, no
// PipeWire or PulseAudio, no camera, and not the user's configuration. A test that needs one of
// them starts its own (Xvfb, a private dbus-daemon) and says where it is. dev/lint.sh looks for a
// package that forgot.

import "core:sys/posix"

@(private)
Setting :: struct {
	name, value: cstring, // nil: the variable goes
}

@(private, rodata)
SETTINGS := [?]Setting {
	{"DISPLAY", nil},
	{"WAYLAND_DISPLAY", nil},
	{"WAYLAND_SOCKET", nil},
	{"DBUS_SESSION_BUS_ADDRESS", "unix:path=/nonexistent/bus"},
	{"XDG_RUNTIME_DIR", "/nonexistent"},
	{"XDG_CONFIG_HOME", "/nonexistent"},
	{"PIPEWIRE_REMOTE", "/nonexistent/pipewire-0"},
	{"PULSE_SERVER", "unix:/nonexistent/pulse"},
	// What a hint that a test resets falls back to (vendor:sdl3).
	{"SDL_AUDIO_DRIVER", "disk"},
	{"SDL_CAMERA_DRIVER", "dummy"},
}

@(init, private)
leaveTheSession :: proc "contextless" () {
	if !ODIN_TEST {
		return
	}
	for setting in SETTINGS {
		if setting.value == nil {
			_ = posix.unsetenv(setting.name)
		} else {
			_ = posix.setenv(setting.name, setting.value, true)
		}
	}
}
