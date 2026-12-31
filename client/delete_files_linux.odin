package client

import "core:os"
import "core:strings"
import "core:sys/linux"

// The Linux half of delete_profile.odin. A name is only ever used in a directory that is open
// (openat, unlinkat), so nothing that changes on the way there leads anywhere else, and O_NOFOLLOW
// takes no link for the directory that it leads to.

DeleteDirectory :: struct {
	handle: linux.Fd,
	isOpen: bool,
}

// The profile itself may be a link: where it is was the user's choice.
deleteDirectoryOpen :: proc(path: string) -> (directory: DeleteDirectory, err: os.Error) {
	cPath := strings.clone_to_cstring(path)
	defer delete(cPath)
	handle, errno := linux.open(cPath, {.DIRECTORY, .CLOEXEC})
	return {handle, errno == .NONE}, deleteError(errno)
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
	cName := strings.clone_to_cstring(name)
	defer delete(cName)
	flags := linux.Open_Flags{.DIRECTORY, .NOFOLLOW, .CLOEXEC}
	handle, errno := linux.openat(parent.handle, cName, flags)
	#partial switch errno {
	case .NONE:
		return {handle, true}, true, nil
	case .ENOTDIR, .ELOOP:
		return {}, false, nil
	}
	return {}, false, deleteError(errno)
}

// Also after an error, so far as they were read. The caller frees them.
deleteDirectoryNames :: proc(
	directory: ^DeleteDirectory,
) -> (
	names: [dynamic]string,
	err: os.Error,
) {
	buffer := make([]u8, 32 * 1024)
	defer delete(buffer)
	for {
		size, errno := linux.getdents(directory.handle, buffer)
		if errno != .NONE {
			return names, deleteError(errno)
		}
		if size <= 0 {
			return names, nil
		}
		offset := 0
		for entry in linux.dirent_iterate_buf(buffer[:size], &offset) {
			name := linux.dirent_name(entry)
			if name != "." && name != ".." {
				append(&names, strings.clone(name))
			}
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
	cName := strings.clone_to_cstring(name)
	defer delete(cName)
	flags := linux.FD_Flags{.REMOVEDIR} if isDirectory else linux.FD_Flags{}
	return deleteError(linux.unlinkat(parent.handle, cName, flags)), false
}

// Not through a link.
deleteEmptyDirectory :: proc(path: string) -> os.Error {
	cPath := strings.clone_to_cstring(path)
	defer delete(cPath)
	return deleteError(linux.rmdir(cPath))
}

// Why the file at path cannot be read, when core:os said err. again: another try may go better.
deleteReadProblem :: proc(
	path: string,
	err: os.Error,
) -> (
	problem: DeleteReadProblem,
	again: bool,
) {
	return .NotAllowed if err == .Permission_Denied else .Other, false
}

deleteDirectoryClose :: proc(directory: ^DeleteDirectory) {
	if directory.isOpen {
		linux.close(directory.handle)
	}
	directory^ = {}
}

@(private = "file")
deleteError :: proc(errno: linux.Errno) -> os.Error {
	#partial switch errno {
	case .NONE:
		return nil
	case .ENOENT:
		return .Not_Exist
	}
	return os.Platform_Error(errno)
}
