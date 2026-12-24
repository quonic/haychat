#+build windows
package systemfont

import "core:strings"
import "core:sys/windows"

systemFinder :: proc() -> Finder {
	path: windows.LPWSTR
	defer windows.CoTaskMemFree(path)
	id := windows.FOLDERID_Fonts
	if windows.SHGetKnownFolderPath(&id, 0, nil, &path) < 0 {
		return listFinder("", nil)
	}
	directory, _ := windows.wstring_to_utf8(windows.wstring(path), -1, context.temp_allocator)
	return listFinder(strings.clone(directory), WINDOWS_FONTS[:])
}
