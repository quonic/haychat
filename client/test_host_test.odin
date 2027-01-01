package client

import "core:log"
import "core:os"
import "core:testing"
import _ "testhost"
import "vendor:sdl3"

// Says that the calling test does nothing here: dev/windows-client-check.sh lists them.
testSkipped :: proc(why: string, loc := #caller_location) {
	log.warnf("skipped: %s", why, location = loc)
}

// A hint that a test resets must not bring the real microphone back, whatever the shell had.
@(test)
testTheTestsAreAwayFromTheHost :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux {
		testSkipped("only on Linux does testhost take the session away from the tests")
		return
	}
	testHoldLock(t, &voiceDeviceTestMutex)
	_ = sdl3.ResetHint(sdl3.HINT_AUDIO_DRIVER)
	testing.expect_value(t, sdl3.GetHint(sdl3.HINT_AUDIO_DRIVER), "disk")
	for name in ([?]string{"DISPLAY", "WAYLAND_DISPLAY"}) {
		_, isSet := os.lookup_env(name, context.temp_allocator)
		testing.expectf(t, !isSet, "expected no %s in the tests' environment", name)
	}
}
