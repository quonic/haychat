package client

import "core:os"
import "core:strings"
import win "core:sys/windows"

// The Windows half of delete_profile.odin. Windows has no call that takes a directory and a name in
// it. But a directory that is open without FILE_SHARE_DELETE can be neither renamed nor deleted, so
// as long as it is, its path leads to it and to nothing else. A link or a junction is told by its
// own attributes (a reparse point), before it is opened and again on what was opened.

// The longest path that Windows has, in UTF-16.
@(private = "file")
WINDOWS_PATH_MAX :: 32767

DeleteDirectory :: struct {
	handle: win.HANDLE,
	path:   string, // Owned, verbatim (windows_path.odin)
}

// The profile itself may be a link: where it is was the user's choice.
deleteDirectoryOpen :: proc(path: string) -> (directory: DeleteDirectory, err: os.Error) {
	absolute := os.get_absolute_path(path, context.allocator) or_return
	defer delete(absolute)
	verbatim := windowsVerbatimPath(absolute)
	handle := deleteOpenHandle(verbatim, 0)
	if handle == win.INVALID_HANDLE_VALUE {
		err = deleteLastError()
		delete(verbatim)
		return
	}
	// Where the links on the way lead now. A network drive may not say it.
	final := make([]u16, WINDOWS_PATH_MAX)
	defer delete(final)
	size := win.GetFinalPathNameByHandleW(
		handle,
		cstring16(raw_data(final)),
		win.DWORD(len(final)),
		0,
	)
	if size > 0 && int(size) < len(final) {
		if name, nameErr := win.utf16_to_utf8(final[:size], context.allocator);
		   nameErr == nil && len(name) > 0 {
			delete(verbatim)
			verbatim = name
		}
	}
	return {handle, verbatim}, nil
}

// name in parent, opened when it is a directory. Anything else, a link to one too, is none.
deleteDirectoryInside :: proc(
	parent: ^DeleteDirectory,
	name: string,
) -> (
	directory: DeleteDirectory,
	isDirectory: bool,
	err: os.Error,
) {
	path := strings.concatenate({parent.path, "\\", name})
	attributes := win.GetFileAttributesW(deleteWide(path))
	if attributes == win.INVALID_FILE_ATTRIBUTES {
		err = deleteLastError()
		delete(path)
		return
	}
	if !deleteIsPlainDirectory(attributes) {
		delete(path)
		return
	}
	handle := deleteOpenHandle(path, win.FILE_FLAG_OPEN_REPARSE_POINT)
	if handle == win.INVALID_HANDLE_VALUE {
		err = deleteLastError()
		delete(path)
		return
	}
	information: win.BY_HANDLE_FILE_INFORMATION
	if !win.GetFileInformationByHandle(handle, &information) {
		err = deleteLastError()
	}
	if err != nil || !deleteIsPlainDirectory(information.dwFileAttributes) {
		win.CloseHandle(handle)
		delete(path)
		return
	}
	return {handle, path}, true, nil
}

// Also after an error, so far as they were read. The caller frees them.
deleteDirectoryNames :: proc(
	directory: ^DeleteDirectory,
) -> (
	names: [dynamic]string,
	err: os.Error,
) {
	pattern := strings.concatenate({directory.path, "\\*"})
	defer delete(pattern)
	found: win.WIN32_FIND_DATAW
	search := win.FindFirstFileW(deleteWide(pattern), &found)
	if search == win.INVALID_HANDLE_VALUE {
		return names, deleteLastError()
	}
	defer win.FindClose(search)
	for {
		name, nameErr := win.wstring_to_utf8(
			cstring16(&found.cFileName[0]),
			-1,
			context.allocator,
		)
		// An empty one would be the directory itself again.
		if nameErr != nil || name == "" || name == "." || name == ".." {
			delete(name)
		} else {
			append(&names, name)
		}
		if !win.FindNextFileW(search, &found) {
			code := win.GetLastError()
			return names, nil if code == win.ERROR_NO_MORE_FILES else os.Platform_Error(code)
		}
	}
}

// again: another try may go better.
deleteDirectoryEntry :: proc(
	parent: ^DeleteDirectory,
	name: string,
	isDirectory: bool,
) -> (
	err: os.Error,
	again: bool,
) {
	path := strings.concatenate({parent.path, "\\", name})
	defer delete(path)
	wide := deleteWide(path)
	attributes := win.GetFileAttributesW(wide)
	if attributes == win.INVALID_FILE_ATTRIBUTES {
		return deleteLastError(), false
	}
	if attributes & win.FILE_ATTRIBUTE_READONLY != 0 {
		// Of the link itself, if it is one.
		win.SetFileAttributesW(wide, attributes &~ win.FILE_ATTRIBUTE_READONLY)
	}
	// A link or a junction to a directory is deleted like an empty one, and what it leads to stays.
	deleted :=
		attributes & win.FILE_ATTRIBUTE_DIRECTORY != 0 \
		? win.RemoveDirectoryW(wide) \
		: win.DeleteFileW(wide)
	if deleted {
		return nil, false
	}
	err = deleteLastError()
	// A directory is not empty as long as somebody has a deleted file in it open.
	DIR_NOT_EMPTY :: os.Platform_Error(145)
	return err, fileErrorIsBlocked(err) || err == DIR_NOT_EMPTY || deleteErrorIsInUse(err)
}

// Why the file at path cannot be read, when core:os said err. again: another try may go better.
deleteReadProblem :: proc(
	path: string,
	err: os.Error,
) -> (
	problem: DeleteReadProblem,
	again: bool,
) {
	err := err
	if err == .Permission_Denied {
		// core:os says this for a file that another program has open and for one that HayChat may
		// not read. Windows tells them apart.
		err = deleteReadError(path)
		if err == nil || err == os.General_Error.Not_Exist {
			return .InUse, true // It was, until just now.
		}
	}
	// What a deletion waits for too (deleteDirectoryEntry). Some scanners refuse a file for as long
	// as they read it, which looks like one that HayChat may not read.
	switch {
	case deleteErrorIsInUse(err):
		return .InUse, true
	case fileErrorIsBlocked(err):
		return .NotAllowed, true
	}
	return .Other, false
}

// What Windows itself says when the file at path is opened for reading, or nil.
@(private = "file")
deleteReadError :: proc(path: string) -> os.Error {
	absolute := os.get_absolute_path(path, context.allocator) or_return
	defer delete(absolute)
	verbatim := windowsVerbatimPath(absolute)
	defer delete(verbatim)
	handle := win.CreateFileW(
		deleteWide(verbatim),
		win.GENERIC_READ,
		win.FILE_SHARE_READ | win.FILE_SHARE_WRITE | win.FILE_SHARE_DELETE,
		nil,
		win.OPEN_EXISTING,
		win.FILE_ATTRIBUTE_NORMAL,
		nil,
	)
	if handle == win.INVALID_HANDLE_VALUE {
		return deleteLastError()
	}
	win.CloseHandle(handle)
	return nil
}

// Whether err says that somebody has the file open: another one shares it with nobody, has locked a
// part of it, or has a file open that was deleted.
@(private = "file")
deleteErrorIsInUse :: proc(err: os.Error) -> bool {
	SHARING_VIOLATION, LOCK_VIOLATION :: os.Platform_Error(32), os.Platform_Error(33)
	DELETE_PENDING :: os.Platform_Error(303)
	return err == SHARING_VIOLATION || err == LOCK_VIOLATION || err == DELETE_PENDING
}

// Not through a link: one that is the profile stays, like the directory that it leads to.
deleteEmptyDirectory :: proc(path: string) -> os.Error {
	absolute := os.get_absolute_path(path, context.allocator) or_return
	defer delete(absolute)
	verbatim := windowsVerbatimPath(absolute)
	defer delete(verbatim)
	wide := deleteWide(verbatim)
	if !deleteIsPlainDirectory(win.GetFileAttributesW(wide)) || win.RemoveDirectoryW(wide) {
		return nil
	}
	return deleteLastError()
}

deleteDirectoryClose :: proc(directory: ^DeleteDirectory) {
	if len(directory.path) > 0 {
		win.CloseHandle(directory.handle)
		delete(directory.path)
	}
	directory^ = {}
}

@(private = "file")
deleteIsPlainDirectory :: proc(attributes: win.DWORD) -> bool {
	return(
		attributes != win.INVALID_FILE_ATTRIBUTES &&
		attributes & win.FILE_ATTRIBUTE_DIRECTORY != 0 &&
		attributes & win.FILE_ATTRIBUTE_REPARSE_POINT == 0 \
	)
}

@(private = "file")
deleteOpenHandle :: proc(path: string, flags: win.DWORD) -> win.HANDLE {
	return win.CreateFileW(
		deleteWide(path),
		win.FILE_LIST_DIRECTORY | win.FILE_READ_ATTRIBUTES,
		win.FILE_SHARE_READ | win.FILE_SHARE_WRITE,
		nil,
		win.OPEN_EXISTING,
		win.FILE_FLAG_BACKUP_SEMANTICS | flags,
		nil,
	)
}

@(private = "file")
deleteWide :: proc(path: string) -> win.LPCWSTR {
	return win.utf8_to_wstring(path, context.temp_allocator)
}

@(private = "file")
deleteLastError :: proc() -> os.Error {
	code := win.GetLastError()
	switch code {
	case win.ERROR_FILE_NOT_FOUND, win.ERROR_PATH_NOT_FOUND:
		return .Not_Exist
	}
	return os.Platform_Error(code)
}
