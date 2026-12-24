package client

// Profile paths of 260 characters and more on Windows (#310). Win32 takes them only in the
// verbatim form, "\\?\" and an absolute path with backslashes. core:os makes it by itself for an
// absolute path that starts with a drive, but not for a relative one, nor for one on a network
// share, nor for a call that HayChat makes itself. So the profile's directory is made absolute
// (initConfigHome), and the profile lock asks for the form here.

import "core:strings"

// The verbatim form of an absolute path without "." and ".." in it, as os.get_absolute_path
// gives it. Pure, so it is tested on every system.
windowsVerbatimPath :: proc(absolutePath: string, allocator := context.allocator) -> string {
	path, _ := strings.replace_all(absolutePath, "/", "\\", context.temp_allocator)
	switch {
	case strings.has_prefix(path, `\\?\`), strings.has_prefix(path, `\\.\`):
		return strings.clone(path, allocator)
	case strings.has_prefix(path, `\\`):
		return strings.concatenate({`\\?\UNC\`, path[2:]}, allocator)
	case len(path) >= 3 && path[1] == ':' && path[2] == '\\':
		return strings.concatenate({`\\?\`, path}, allocator)
	}
	// Not absolute: Windows would look for a file of that name in no directory at all.
	return strings.clone(path, allocator)
}
