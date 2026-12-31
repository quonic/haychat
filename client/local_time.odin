package client

import "core:fmt"
import "core:strings"
import SDL "vendor:sdl3"

// Times shown in this computer's time zone.

// SDL counts nanoseconds in an i64: this many seconds either side of 1970, about 1677 to 2262.
LOCAL_TIME_MAX_SECONDS :: max(i64) / SDL.NS_PER_SECOND

// The server's timestamptz text as local "YYYY-MM-DD HH:MM", or as it came when it cannot be
// read or is outside what SDL can count. SDL asks the system (localtime_r,
// SystemTimeToTzSpecificLocalTime) with the time shown, so daylight saving is right for that day
// and not today's.
localTimeText :: proc(text: string, allocator := context.temp_allocator) -> string {
	seconds, ok := parseServerTimestampUnix(text)
	if !ok || seconds < -LOCAL_TIME_MAX_SECONDS || seconds > LOCAL_TIME_MAX_SECONDS {
		return strings.clone(text, allocator)
	}
	local: SDL.DateTime
	if !SDL.TimeToDateTime(SDL.Time(seconds * SDL.NS_PER_SECOND), &local, true) {
		return strings.clone(text, allocator)
	}
	return fmt.aprintf(
		"%04d-%02d-%02d %02d:%02d",
		local.year,
		local.month,
		local.day,
		local.hour,
		local.minute,
		allocator = allocator,
	)
}

// The day at seconds (Unix) here, "YYYY-MM-DD", or "" for one that SDL cannot count.
localDayText :: proc(seconds: i64, allocator := context.temp_allocator) -> string {
	local: SDL.DateTime
	if seconds < -LOCAL_TIME_MAX_SECONDS ||
	   seconds > LOCAL_TIME_MAX_SECONDS ||
	   !SDL.TimeToDateTime(SDL.Time(seconds * SDL.NS_PER_SECOND), &local, true) {
		return ""
	}
	return fmt.aprintf(
		"%04d-%02d-%02d",
		local.year,
		local.month,
		local.day,
		allocator = allocator,
	)
}

// When the day "YYYY-MM-DD" begins here, in Unix seconds. Days from 1970 on.
localDayStart :: proc(text: string) -> (seconds: i64, ok: bool) {
	midnight := parseServerTimestampUnix(fmt.tprintf("%s 00:00:00+00", text)) or_return
	if len(text) != len("2027-01-03") || midnight < 0 || midnight > LOCAL_TIME_MAX_SECONDS {
		return 0, false
	}
	// How far this place is from UTC depends on the moment. The second look is for a day that
	// begins on the other side of a change of the clock than midnight in UTC.
	seconds = midnight
	for _ in 0 ..< 2 {
		local: SDL.DateTime
		if !SDL.TimeToDateTime(SDL.Time(seconds * SDL.NS_PER_SECOND), &local, true) {
			return 0, false
		}
		seconds = midnight - i64(local.utc_offset)
	}
	return max(seconds, 0), true
}
