#+build !linux
#+build !windows
package client

// Screen sources on platforms with no backend (neither Linux nor Windows; the two build lines
// must both hold): screen:portal and screen:x11 are Linux only (video_screen_linux.odin),
// screen:dxgi Windows only (video_screen_dxgi.odin).

videoScreenDefaultBackend :: proc() -> VideoScreenBackend {
	return .None
}

videoScreenPortalAvailable :: proc(busAddress := "") -> (available: bool, reason: string) {
	return false, "the screen sharing portal exists only on Linux"
}

videoScreenX11Available :: proc() -> (available: bool, reason: string) {
	return false, "X11 screen capture exists only on Linux"
}

videoScreenDXGIAvailable :: proc() -> (available: bool, reason: string) {
	return false, VIDEO_SCREEN_DXGI_WINDOWS_ONLY
}

videoOpenScreenPortal :: proc(
	options: VideoScreenPortalOptions,
	result: ^VideoScreenOpenResult,
	allocator := context.allocator,
) -> (
	source: VideoSource,
	ok: bool,
) {
	result^ = {}
	VideoScreenOpenResult_fail(
		result,
		.Unavailable,
		"the screen sharing portal exists only on Linux",
	)
	return {}, false
}

videoOpenScreenX11 :: proc(
	options: VideoScreenX11Options,
	result: ^VideoScreenOpenResult,
	allocator := context.allocator,
) -> (
	source: VideoSource,
	ok: bool,
) {
	result^ = {}
	VideoScreenOpenResult_fail(result, .Unavailable, "X11 screen capture exists only on Linux")
	return {}, false
}

videoOpenScreenDXGI :: proc(
	options: VideoScreenDXGIOptions,
	result: ^VideoScreenOpenResult,
	allocator := context.allocator,
) -> (
	source: VideoSource,
	ok: bool,
) {
	result^ = {}
	VideoScreenOpenResult_fail(result, .Unavailable, VIDEO_SCREEN_DXGI_WINDOWS_ONLY)
	return {}, false
}

videoScreenSourceStats :: proc(source: ^VideoSource) -> (stats: VideoScreenStats, ok: bool) {
	return {}, false
}
