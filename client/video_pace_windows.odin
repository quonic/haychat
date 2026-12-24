#+build windows
package client

// The wait between two fragments of a video frame on Windows. Sleep ends only at a tick of the
// system timer, by default every 15.6 ms, so half of a frame's fragments would leave at once
// instead of spread over half the frame interval. ENet and SDL ask for a tick of 1 ms
// (timeBeginPeriod), but Windows 11 does not promise it to a program whose windows are minimized
// or covered, as HayChat's are while a person shares a screen. A high resolution timer does not
// depend on the tick (measured in docs/video-manual-test.md, Windows runs).

import win32 "core:sys/windows"
import "core:time"

VideoPaceTimer :: struct {
	handle: win32.HANDLE, // nil before Windows 10 1803: time.sleep then
}

@(private)
VideoPaceTimer_open :: proc(timer: ^VideoPaceTimer) {
	timer.handle = win32.CreateWaitableTimerExW(
		nil,
		nil,
		win32.CREATE_WAITABLE_TIMER_HIGH_RESOLUTION,
		win32.TIMER_ALL_ACCESS,
	)
}

@(private)
VideoPaceTimer_close :: proc(timer: ^VideoPaceTimer) {
	if timer.handle != nil {
		_ = win32.CloseHandle(timer.handle)
		timer.handle = nil
	}
}

@(private)
VideoPaceTimer_sleep :: proc(timer: ^VideoPaceTimer, duration: time.Duration) {
	if duration <= 0 {
		return
	}
	if timer.handle != nil {
		// Relative (negative), in units of 100 ns, rounded up so that the wait is not cut short.
		due := win32.LARGE_INTEGER(-(i64(duration) + 99) / 100)
		if win32.SetWaitableTimerEx(timer.handle, &due, 0, nil, nil, nil, 0) &&
		   win32.WaitForSingleObject(timer.handle, win32.INFINITE) == win32.WAIT_OBJECT_0 {
			return
		}
	}
	time.sleep(videoPaceSleepDuration(duration, true))
}
