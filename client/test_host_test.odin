package client

import "core:log"
import _ "testhost"

// Says that the calling test, or a part of it, does nothing here: dev/windows-client-check.sh lists
// them.
testSkipped :: proc(why: string, loc := #caller_location) {
	log.warnf("skipped: %s", why, location = loc)
}
