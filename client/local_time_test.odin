package client

import "core:fmt"
import "core:os"
import "core:testing"
import "core:time/datetime"
import "core:time/timezone"

// The zone ./check.sh runs this suite in: one hour ahead of UTC, two in summer. As a rule
// string it needs no zone database.
LOCAL_TIME_TEST_ZONE :: "CET-1CEST,M3.5.0,M10.5.0/3"

// Daylight saving follows the time shown: a winter and a summer time are converted with their
// own offsets, whatever today's is, also right around the switch and over a day's end.
@(test)
testLocalTimeTextFollowsTheShownDay :: proc(t: ^testing.T) {
	if zone, _ := os.lookup_env("TZ", context.temp_allocator); zone != LOCAL_TIME_TEST_ZONE {
		// Any other zone: only that the text is a time in it, checked against Odin's own zone
		// data when there is any.
		region, ok := timezone.region_load("local", context.temp_allocator)
		if !ok {
			return
		}
		for hour in ([?]string{"2026-01-15 12:00", "2026-07-15 12:00"}) {
			month := i8(hour[6] - '0')
			utc := datetime.DateTime {
				date = {2026, month, 15},
				time = {hour = 12},
			}
			local, converted := timezone.datetime_to_tz(utc, region)
			assert(converted, "expected Odin to convert the time")
			expected := fmt.tprintf(
				"%04d-%02d-%02d %02d:%02d",
				local.year,
				local.month,
				local.day,
				local.hour,
				local.minute,
			)
			got := localTimeText(fmt.tprintf("%s:00.25+00", hour))
			assert(got == expected, fmt.tprintf("expected %s, got %s", expected, got))
		}
		return
	}
	cases := [?][2]string {
		{"2026-01-15 12:00:00.123456+00", "2026-01-15 13:00"},
		{"2026-07-15 12:00:00+00", "2026-07-15 14:00"},
		// The switches of 2026: 29 March and 25 October at 01:00 UTC.
		{"2026-03-29 00:59:59+00", "2026-03-29 01:59"},
		{"2026-03-29 01:00:00+00", "2026-03-29 03:00"},
		{"2026-10-25 00:59:59+00", "2026-10-25 02:59"},
		{"2026-10-25 01:00:00+00", "2026-10-25 02:00"},
		// A day (and a year) further on, and a server that sends another offset.
		{"2026-12-31 23:30:00+00", "2027-01-01 00:30"},
		{"2026-07-15 12:00:00-05:30", "2026-07-15 19:30"},
		// A leap day, and the last second SDL can count.
		{"2028-02-29 12:00:00+00", "2028-02-29 13:00"},
		{"2262-04-11 23:47:16+00", "2262-04-12 01:47"},
	}
	for entry in cases {
		got := localTimeText(entry[0])
		assert(
			got == entry[1],
			fmt.tprintf("expected %s to read %s, got %s", entry[0], entry[1], got),
		)
	}
}

@(test)
testLocalTimeTextKeepsWhatItCannotRead :: proc(t: ^testing.T) {
	_ = t
	kept := [?]string {
		"",
		"soon",
		// Outside what SDL can count, by a second and by far.
		"2262-04-11 23:47:17+00",
		"9999-12-31 23:59:59+00",
		"1677-09-21 00:12:43+00",
		"0001-01-01 00:00:00+00",
		// Fields out of their range, which would otherwise read as some later time.
		"2026-13-45 99:99:99+00",
		"2026-00-10 12:00:00+00",
		"2026-13-10 12:00:00+00",
		"2026-01-00 12:00:00+00",
		"2026-04-31 12:00:00+00",
		"2026-02-29 12:00:00+00",
		"2026-01-10 24:00:00+00",
		"2026-01-10 12:60:00+00",
		"2026-01-10 12:00:60+00",
		"2026-01-10 12:00:00+16",
		"2026-01-10 12:00:00+05:60",
	}
	for text in kept {
		got := localTimeText(text)
		assert(got == text, fmt.tprintf("expected %q as it came, got %q", text, got))
	}
}

// A day that the user types is one here: it begins at this place's midnight, also on the days when
// the clock changes, and reads as the same day again.
@(test)
testADayBeginsHere :: proc(t: ^testing.T) {
	if zone, _ := os.lookup_env("TZ", context.temp_allocator); zone == LOCAL_TIME_TEST_ZONE {
		cases := [?]struct {
			day, begins: string,
		} {
			{"2026-01-15", "2026-01-14 23:00:00+00"},
			{"2026-07-15", "2026-07-14 22:00:00+00"},
			{"2026-03-29", "2026-03-28 23:00:00+00"},
			{"2026-03-30", "2026-03-29 22:00:00+00"},
			{"2026-10-25", "2026-10-24 22:00:00+00"},
			{"2026-10-26", "2026-10-25 23:00:00+00"},
		}
		for entry in cases {
			expected, _ := parseServerTimestampUnix(entry.begins)
			start, ok := localDayStart(entry.day)
			testing.expectf(t, ok && start == expected, "%s: got %d", entry.day, start)
		}
	}
	for day in ([?]string{"2026-01-15", "2026-03-29", "2026-10-25", "2028-02-29", "1970-01-02"}) {
		start, ok := localDayStart(day)
		testing.expectf(t, ok, "expected %s understood", day)
		testing.expect_value(t, localDayText(start), day)
		testing.expect(t, localDayText(start - 1) != day, "expected the day before")
	}
	for text in ([?]string {
			"",
			"2027-1-3",
			"03.01.2027",
			"2027-02-30",
			"2027-01-03 12:00",
			"2027-01-0x",
			"1969-12-31",
			"9999-12-31",
		}) {
		_, ok := localDayStart(text)
		testing.expectf(t, !ok, "expected %q not to be a day", text)
	}
	testing.expect_value(t, localDayText(max(i64)), "")
}
