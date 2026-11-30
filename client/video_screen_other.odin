#+build !linux
package client

// Screen sources on platforms without a backend in this file's place yet (Windows' DXGI
// duplication is V-H, #211): screen:portal and screen:x11 are Linux only.

videoScreenDefaultBackend :: proc() -> VideoScreenBackend {
	return .None
}

videoScreenPortalAvailable :: proc(busAddress := "") -> (available: bool, reason: string) {
	return false, "the screen sharing portal exists only on Linux"
}

videoScreenX11Available :: proc() -> (available: bool, reason: string) {
	return false, "X11 screen capture exists only on Linux"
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

videoScreenSourceStats :: proc(source: ^VideoSource) -> (stats: VideoScreenStats, ok: bool) {
	return {}, false
}
