package client

// The Windows half of makeNewDirectory (new_directory_linux.odin).

import "core:os"
import win "core:sys/windows"

makeNewDirectory :: proc(path: string) -> os.Error {
	absolute := os.get_absolute_path(path, context.allocator) or_return
	defer delete(absolute)
	verbatim := windowsVerbatimPath(absolute, context.allocator)
	defer delete(verbatim)
	wide := win.utf8_to_wstring(verbatim, context.allocator)
	defer free(rawptr(wide))
	if win.CreateDirectoryW(wide, nil) {
		return nil
	}
	switch code := win.GetLastError(); code {
	case win.ERROR_ALREADY_EXISTS:
		return .Exist
	case win.ERROR_PATH_NOT_FOUND:
		return .Not_Exist
	case:
		return os.Platform_Error(code)
	}
}
