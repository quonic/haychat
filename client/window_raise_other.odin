#+build !windows
package client

// Only Windows asks for the second start's permission (window_raise_windows.odin).
@(private)
windowRaiseAllow :: proc(handoffDir: string) {
	_ = handoffDir
}
