package client

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"

// The request of a second start for the running window (#168, window_raise.odin): the message,
// what the window refuses, whose window answers, and both outcomes for the second start.

@(private = "file")
WindowRaiseTestWindow :: struct {
	path:   string,
	raised: bool,
}

// A window that looks for its request until it finds one, for two seconds at most.
@(private = "file")
windowRaiseTestWindow :: proc(data: rawptr) {
	window := (^WindowRaiseTestWindow)(data)
	for _ in 0 ..< 200 {
		if windowRaiseTake(window.path) {
			window.raised = true
			break
		}
		time.sleep(10 * time.Millisecond)
	}
	free_all(context.temp_allocator)
}

@(test)
testWindowRaiseIsAnsweredByTheProfilesWindow :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := configTestCreateTempDir("haychat_raise")
	defer os.remove_all(dir)
	profile := configTestCreateTempDir("haychat_raise_profile")
	defer os.remove_all(profile)
	window := WindowRaiseTestWindow {
		path = windowRaisePath(dir, profile),
	}
	running := thread.create_and_start_with_data(&window, windowRaiseTestWindow)
	defer thread.destroy(running)
	answered := windowRaiseRequest(window.path, 2 * time.Second)
	thread.join(running)
	assert(answered && window.raised, "expected the window to take the request, and the answer seen")
	entries, _ := os.read_all_directory_by_path(dir, context.temp_allocator)
	assert(len(entries) == 0, fmt.tprintf("expected nothing left behind, got %v", entries))
}

// No window (a --headless client holds the profile), or only another profile's: the second
// start stops waiting, takes its request back and shows the error.
@(test)
testWindowRaiseGivesUpWithoutAWindow :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := configTestCreateTempDir("haychat_raise_none")
	defer os.remove_all(dir)
	profile := configTestCreateTempDir("haychat_raise_none_profile")
	defer os.remove_all(profile)
	other := configTestCreateTempDir("haychat_raise_none_other")
	defer os.remove_all(other)
	path := windowRaisePath(dir, profile)
	otherPath := windowRaisePath(dir, other)
	assert(path != otherPath, "expected each profile to have requests of its own")

	assert(windowRaiseTestLeave(path, WINDOW_RAISE_REQUEST), "expected a request")
	assert(!windowRaiseTake(otherPath), "expected another profile's window not to answer")
	assert(os.exists(path), "expected the request left for its own window")

	start := time.tick_now()
	answered := windowRaiseRequest(path, 100 * time.Millisecond)
	waited := time.tick_since(start)
	assert(!answered, "expected no answer without a window")
	assert(
		waited >= 100 * time.Millisecond && waited < 2 * time.Second,
		fmt.tprintf("expected a bounded wait, got %v", waited),
	)
	assert(!os.exists(path), "expected the request taken back")
	assert(
		!windowRaiseRequest(fmt.tprintf("%s/missing/raise", dir), time.Second),
		"expected no wait for a request that could not be left",
	)
}

// A second start that died between writing its request and moving it into place leaves it under
// its own name; the next one for the profile deletes it once it is old, and nothing else.
@(test)
testWindowRaiseRemovesOldLeftovers :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := configTestCreateTempDir("haychat_raise_leftover")
	defer os.remove_all(dir)
	path := windowRaisePath(dir, dir)
	other := windowRaisePath(dir, fmt.tprintf("%s/other", dir))
	age := WINDOW_RAISE_LEFTOVER_AGE + 5 * time.Second
	cases := [?]struct {
		path: string,
		age:  time.Duration,
		kept: bool,
	} {
		{fmt.tprintf("%s.123", path), age, false},
		{fmt.tprintf("%s.9", path), 30 * 24 * time.Hour, false},
		// Another second start may be about to move this one into place.
		{fmt.tprintf("%s.124", path), 0, true},
		{fmt.tprintf("%s.125", path), WINDOW_RAISE_LEFTOVER_AGE - 20 * time.Second, true},
		// Not a request of this profile's: another profile's, and names nobody here gives.
		{fmt.tprintf("%s.123", other), age, true},
		{fmt.tprintf("%s.", path), age, true},
		{fmt.tprintf("%s.123x", path), age, true},
		{fmt.tprintf("%s.old", path), age, true},
		{fmt.tprintf("%s123", path), age, true},
		{fmt.tprintf("%s/link-handoff", dir), age, true},
		{fmt.tprintf("%s/config.json", dir), age, true},
	}
	for entry in cases {
		if windowRaiseTestLosesItsDot(entry.path) {
			continue
		}
		assert(windowRaiseTestLeave(entry.path, WINDOW_RAISE_REQUEST), "expected the file")
		then := time.time_add(time.now(), -entry.age)
		assert(os.change_times(entry.path, then, then) == nil, "expected its time set")
	}
	folder := fmt.tprintf("%s.777", path)
	assert(os.make_directory(folder) == nil, "expected a folder")
	then := time.time_add(time.now(), -age)
	assert(os.change_times(folder, then, then) == nil, "expected its time set")

	assert(!windowRaiseRequest(path, 10 * time.Millisecond), "expected no window to answer")
	for entry in cases {
		if windowRaiseTestLosesItsDot(entry.path) {
			continue
		}
		assert(
			os.exists(entry.path) == entry.kept,
			fmt.tprintf("expected %s kept: %v", entry.path[len(dir) + 1:], entry.kept),
		)
	}
	assert(os.is_dir(folder), "expected the folder left alone")
}

// Windows drops a dot at the end of a file's name, so there "raise-HASH." is the request itself.
@(private = "file")
windowRaiseTestLosesItsDot :: proc(path: string) -> bool {
	return ODIN_OS == .Windows && strings.has_suffix(path, ".")
}

@(private = "file")
windowRaiseTestLeave :: proc(path, content: string) -> bool {
	return writePrivateFileNew(path, transmute([]u8)content)
}

// The window takes the request itself and nothing else, and deletes whatever is there.
@(test)
testWindowRaiseAcceptsOnlyTheRequest :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := configTestCreateTempDir("haychat_raise_message")
	defer os.remove_all(dir)
	path := windowRaisePath(dir, dir)
	name := path[len(dir) + 1:]
	assert(
		strings.has_prefix(name, WINDOW_RAISE_FILE_PREFIX) &&
		len(name) == len(WINDOW_RAISE_FILE_PREFIX) + 16,
		fmt.tprintf("expected raise- and 16 digits, got %q", name),
	)
	base := dir[strings.last_index_any(dir, "/\\") + 1:]
	assert(
		windowRaisePath(dir, fmt.tprintf("%s/../%s", dir, base)) == path,
		"expected the same name however the directory is written",
	)

	assert(!windowRaiseTake(path), "expected nothing without a request")
	refused := [?]string {
		"",
		"haychat-raise-v1",
		"haychat-raise-v2\n",
		"haychat-raise-v1\nhaychat://chat.example/join",
		"haychat://chat.example/join",
	}
	for content in refused {
		assert(windowRaiseTestLeave(path, content), "expected the file")
		assert(!windowRaiseTake(path), fmt.tprintf("expected %q refused", content))
		assert(!os.exists(path), fmt.tprintf("expected %q deleted", content))
	}
	assert(windowRaiseTestLeave(path, WINDOW_RAISE_REQUEST), "expected the request")
	assert(windowRaiseTake(path), "expected the request taken")
	assert(!windowRaiseTake(path), "expected it taken once")

	when ODIN_OS == .Linux {
		// One that others may read, or a link to one, is not trusted.
		assert(windowRaiseTestLeave(path, WINDOW_RAISE_REQUEST), "expected the request")
		assert(os.change_mode(path, os.perm(0o644)) == nil, "expected its mode")
		assert(!windowRaiseTake(path), "expected a file others can read refused")
		target := fmt.tprintf("%s/target", dir)
		assert(windowRaiseTestLeave(target, WINDOW_RAISE_REQUEST), "expected the target")
		assert(os.symlink(target, path) == nil, "expected the planted link")
		assert(!windowRaiseTake(path), "expected a symbolic link refused")
		assert(os.exists(target), "expected the link's target left alone")
	}
}

// The window's poll looks at most once per LINK_HANDOFF_POLL_MS, and a window without a
// hand-off directory never does.
@(test)
testWindowRaiseWatchPollsAtItsInterval :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	dir := configTestCreateTempDir("haychat_raise_watch")
	defer os.remove_all(dir)
	watch := WindowRaiseWatch {
		path = windowRaisePath(dir, dir, context.allocator),
	}
	defer WindowRaiseWatch_deinit(&watch)
	assert(!WindowRaiseWatch_poll(&watch), "expected nothing yet")
	assert(windowRaiseTestLeave(watch.path, WINDOW_RAISE_REQUEST), "expected the request")
	assert(!WindowRaiseWatch_poll(&watch), "expected no second look right away")
	watch.polledAt = time.tick_add(time.tick_now(), -(LINK_HANDOFF_POLL_MS * time.Millisecond))
	assert(WindowRaiseWatch_poll(&watch), "expected the request found at the next look")

	none: WindowRaiseWatch
	assert(!WindowRaiseWatch_poll(&none), "expected a window without a directory not to look")
}

// Links bring the window to the front only every few seconds (#311), and each raise is one that
// the focus may follow.
@(test)
testWindowRaisesForLinksAreLimited :: proc(t: ^testing.T) {
	raises: WindowRaises
	start := time.tick_now()
	after :: proc(start: time.Tick, wait: time.Duration) -> time.Tick {
		return time.tick_add(start, wait)
	}
	assert(!WindowRaises_broughtFocus(raises, start), "expected no raise at first")
	assert(WindowRaises_takeLink(&raises, start), "expected the first link to raise the window")
	assert(
		WindowRaises_broughtFocus(raises, after(start, WINDOW_RAISE_FOCUS_WAIT - 1)),
		"expected the focus that follows a raise to be its doing",
	)
	assert(
		!WindowRaises_broughtFocus(raises, after(start, WINDOW_RAISE_FOCUS_WAIT)),
		"expected a later focus to be the user's",
	)
	// Links that keep coming do not put the next raise off.
	for step in 1 ..< 5 {
		at := after(start, time.Duration(step) * WINDOW_RAISE_LINK_INTERVAL / 5)
		assert(!WindowRaises_takeLink(&raises, at), "expected no raise so soon")
	}
	again := after(start, WINDOW_RAISE_LINK_INTERVAL)
	assert(WindowRaises_takeLink(&raises, again), "expected the next raise after the interval")
	assert(!WindowRaises_takeLink(&raises, after(again, time.Second)), "expected a new interval")

	// Another start of HayChat is the user's own wish. It does not count for links.
	other := WindowRaises {
		raisedAt = start,
	}
	assert(WindowRaises_takeLink(&other, after(start, 1)), "expected the link to raise it")
}
