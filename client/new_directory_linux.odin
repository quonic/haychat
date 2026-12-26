package client

import "core:os"
import "core:strings"
import "core:sys/linux"

// Makes a directory that is new for certain, only for the user (0700): an existing one, or a link
// to one, is .Exist. os.make_directory takes a directory that is there already as made.
makeNewDirectory :: proc(path: string) -> os.Error {
	cPath := strings.clone_to_cstring(path)
	defer delete(cPath)
	#partial switch err := linux.mkdir(cPath, {.IRUSR, .IWUSR, .IXUSR}); err {
	case .NONE:
		return nil
	case .EEXIST:
		return .Exist
	case .ENOENT:
		return .Not_Exist
	case:
		return os.Platform_Error(err)
	}
}
