package client

import "core:fmt"
import "core:hash"
import "core:os"
import "core:strings"
import "core:time"
import SDL "vendor:sdl3"

// A second start of the GUI on a profile whose window already runs (#168): instead of the
// profile lock's error box (profile_lock.odin) the running window comes to the front.
//
// The second process leaves a request in the links' hand-off directory (invite_link.odin), a
// private file created new, and waits up to WINDOW_RAISE_WAIT_MS for it to go. The running
// window looks for it every LINK_HANDOFF_POLL_MS, deletes it, which is the answer, and raises
// itself. When nobody takes it, because a --headless or --ui-script client holds the profile or
// the window hangs, the second process takes the request back and shows the error.
//
// On Linux every profile shares the hand-off directory, so the file's name says which profile
// is meant and each window takes only its own. The content is a fixed line and nothing else is
// accepted. A request can do nothing but raise the window. As for a link, only a regular file
// that nobody else may read counts: with that mode only its owner can open it, so a file this
// process could read is this user's.
//
// How far the window gets is up to the desktop. X11 and Windows bring it to the front (Windows
// because the second process, which the user just started, lets it: windowRaiseAllow). On
// Wayland that takes an activation token from the launcher; the second process has one
// (XDG_ACTIVATION_TOKEN), but SDL reads it only while it first shows a window, so the running
// one cannot use it. The compositor then marks the window as asking for attention.
//
// A link handed over (schemeHandler) raises the window that takes it in the same way, without a
// request of its own, but only every WINDOW_RAISE_LINK_INTERVAL (#311): a web page can open links
// by itself, and could otherwise keep the window in front of everything else. A link that comes
// sooner is taken all the same, and the window asks for attention.
//
// Whatever raised it, the user did not ask for the window at that moment, so what it shows is
// held back again (ui/guard.odin).

WINDOW_RAISE_FILE_PREFIX :: "raise-"
WINDOW_RAISE_REQUEST :: "haychat-raise-v1\n"
// How long a second start waits for the window. A window in use answers within
// LINK_HANDOFF_POLL_MS; one that is just starting needs a little longer.
WINDOW_RAISE_WAIT_MS :: 3000
WINDOW_RAISE_STEP_MS :: 20
// A request still under its writer's name after this long was left by a process that died: one
// is moved into place right after it is written.
WINDOW_RAISE_LEFTOVER_AGE :: time.Minute
// How long links leave the window where it is after one raised it.
WINDOW_RAISE_LINK_INTERVAL :: 5 * time.Second
// How long after a raise the focus still counts as its doing. It comes with an event of its own,
// and a window manager may take its time.
WINDOW_RAISE_FOCUS_WAIT :: 3 * time.Second

// Where the requests for the window on profileDir are left in handoffDir. The profile's full
// path is hashed only to make a file name of it, the same for both processes however each was
// given the directory.
windowRaisePath :: proc(
	handoffDir, profileDir: string,
	allocator := context.temp_allocator,
) -> string {
	full, err := os.get_absolute_path(profileDir, context.temp_allocator)
	if err != nil {
		full = profileDir
	}
	when ODIN_OS == .Windows {
		// Windows paths differ only in case and separators.
		full = strings.to_lower(full, context.temp_allocator)
		full, _ = strings.replace_all(full, "/", "\\", context.temp_allocator)
	}
	return fmt.aprintf(
		"%s/%s%016x",
		handoffDir,
		WINDOW_RAISE_FILE_PREFIX,
		hash.fnv64a(transmute([]u8)full),
		allocator = allocator,
	)
}

// The second process: leaves a request at path and waits for the window to take it. Returns
// false, with no request left behind, when none did within wait.
windowRaiseRequest :: proc(path: string, wait: time.Duration) -> bool {
	// Written under a name of its own and then moved into place, so the window never takes a
	// file that is still being written.
	windowRaiseRemoveLeftovers(path)
	written := fmt.tprintf("%s.%d", path, os.get_pid())
	if !writePrivateFileNew(written, transmute([]u8)string(WINDOW_RAISE_REQUEST)) {
		return false
	}
	if os.rename(written, path) != nil {
		_ = os.remove(written)
		return false
	}
	start := time.tick_now()
	for time.tick_since(start) < wait {
		time.sleep(WINDOW_RAISE_STEP_MS * time.Millisecond)
		if !os.exists(path) {
			return true
		}
	}
	// A request that is gone by now was taken in the last moment.
	return os.remove(path) != nil && !os.exists(path)
}

// Deletes requests for this window whose writer died before moving them into place ("PATH.PID"),
// which nothing else would: on Windows the directory outlives the session. Names that are not
// exactly that, other profiles' and young files are left alone.
@(private = "file")
windowRaiseRemoveLeftovers :: proc(path: string) {
	slash := strings.last_index_byte(path, '/')
	if slash < 0 {
		return
	}
	entries, err := os.read_all_directory_by_path(path[:slash], context.temp_allocator)
	if err != nil {
		return
	}
	prefix := strings.concatenate({path[slash + 1:], "."}, context.temp_allocator)
	now := time.now()
	for entry in entries {
		if entry.type != .Regular || !strings.has_prefix(entry.name, prefix) {
			continue
		}
		pid := entry.name[len(prefix):]
		if len(pid) == 0 || len(strings.trim_left(pid, "0123456789")) > 0 {
			continue
		}
		if time.diff(entry.modification_time, now) > WINDOW_RAISE_LEFTOVER_AGE {
			leftover := fmt.tprintf("%s/%s", path[:slash], entry.name)
			_ = os.remove(leftover)
		}
	}
}

// The running window: whether a request was left at path. It is deleted either way.
windowRaiseTake :: proc(path: string) -> bool {
	data, ok := readPrivateFileOnce(path, len(WINDOW_RAISE_REQUEST), context.temp_allocator)
	return ok && string(data) == WINDOW_RAISE_REQUEST
}

// main's second start on a profile that is locked: asks its window to come to the front.
// Returns whether it answered.
windowRaiseRunning :: proc() -> bool {
	handoffDir := linkHandoffDir(context.temp_allocator)
	if len(handoffDir) == 0 {
		return false
	}
	if err := os.make_directory_all(handoffDir, os.perm(0o700));
	   err != nil && !os.is_dir(handoffDir) {
		return false
	}
	// Before the request: the window may take it at once.
	windowRaiseAllow(handoffDir)
	profileDir := getConfigDir()
	defer delete(profileDir)
	return windowRaiseRequest(
		windowRaisePath(handoffDir, profileDir),
		WINDOW_RAISE_WAIT_MS * time.Millisecond,
	)
}

// The GUI's poll for requests to its window. Only a real window has one (app.odin): neither
// --headless nor --ui-script answers, so a start on their profile gets the error.
WindowRaiseWatch :: struct {
	path:     string, // Owned; empty when there is nothing to watch
	polledAt: time.Tick,
}

WindowRaiseWatch_init :: proc(watch: ^WindowRaiseWatch) {
	handoffDir := linkHandoffDir(context.temp_allocator)
	if len(handoffDir) == 0 {
		return
	}
	profileDir := getConfigDir()
	defer delete(profileDir)
	watch.path = windowRaisePath(handoffDir, profileDir, context.allocator)
}

WindowRaiseWatch_deinit :: proc(watch: ^WindowRaiseWatch) {
	delete(watch.path)
	watch^ = {}
}

// Whether another start asked for the window since the last call, looking at most every
// LINK_HANDOFF_POLL_MS.
WindowRaiseWatch_poll :: proc(watch: ^WindowRaiseWatch) -> bool {
	if len(watch.path) == 0 {
		return false
	}
	now := time.tick_now()
	if watch.polledAt != {} &&
	   time.tick_diff(watch.polledAt, now) < LINK_HANDOFF_POLL_MS * time.Millisecond {
		return false
	}
	watch.polledAt = now
	return windowRaiseTake(watch.path)
}

// When the window last came to the front by itself; zero for never.
WindowRaises :: struct {
	raisedAt:     time.Tick,
	linkRaisedAt: time.Tick,
}

// Whether a link may bring the window to the front at now, and if so notes that it did.
WindowRaises_takeLink :: proc(raises: ^WindowRaises, now: time.Tick) -> bool {
	if raises.linkRaisedAt != {} &&
	   time.tick_diff(raises.linkRaisedAt, now) < WINDOW_RAISE_LINK_INTERVAL {
		return false
	}
	raises.linkRaisedAt = now
	raises.raisedAt = now
	return true
}

// Whether the focus that the window got at now comes from a raise.
WindowRaises_broughtFocus :: proc(raises: WindowRaises, now: time.Tick) -> bool {
	since := time.tick_diff(raises.raisedAt, now)
	return raises.raisedAt != {} && since < WINDOW_RAISE_FOCUS_WAIT
}

// Brings the window to the front as far as the desktop lets it, and asks for attention when it
// did not get the focus.
windowRaise :: proc(window: ^SDL.Window) {
	if .MINIMIZED in SDL.GetWindowFlags(window) {
		_ = SDL.RestoreWindow(window)
	}
	_ = SDL.RaiseWindow(window)
	windowAskAttention(window)
}

// Marks the window in the task bar, or however the desktop does it, unless the user is in it.
windowAskAttention :: proc(window: ^SDL.Window) {
	if .INPUT_FOCUS not_in SDL.GetWindowFlags(window) {
		// Ends by itself once the window has the focus.
		_ = SDL.FlashWindow(window, .UNTIL_FOCUSED)
	}
}
