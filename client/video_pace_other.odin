#+build !windows
package client

// Only Windows needs a timer of its own to wait less than a tick (video_pace_windows.odin).

import "core:time"

VideoPaceTimer :: struct {}

@(private)
VideoPaceTimer_open :: proc(timer: ^VideoPaceTimer) {
	_ = timer
}

@(private)
VideoPaceTimer_close :: proc(timer: ^VideoPaceTimer) {
	_ = timer
}

@(private)
VideoPaceTimer_sleep :: proc(timer: ^VideoPaceTimer, duration: time.Duration) {
	_ = timer
	time.sleep(duration)
}
