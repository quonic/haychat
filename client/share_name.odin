package client

// Windows' long form for the names of files on a network share (#380).
//
// Windows opens a name of 260 UTF-16 units and more only when it starts with \\?\, for a share with
// \\?\UNC\. core:os gives long names on a disk that form, but leaves \\host\share\... as it is, so
// that a file with such a name could not be saved. It takes //host/share/... of 248 bytes and more
// for a name on a disk, and makes one of it that is never found.
//
// The file transfers (attachment_transfer.odin) name every file they write through
// transferFileName, and so does the mark of a saved file (saved_file_mark.odin).

import "core:strings"

// The first length that Windows refuses, in UTF-16 units: with the zero at the end, 259 fit.
WINDOWS_NAME_LIMIT :: 260

// What to hand core:os for the file at path (temp, or path itself).
transferFileName :: proc(path: string) -> string {
	when ODIN_OS == .Windows {
		return windowsShareName(path)
	} else {
		return path
	}
}

// path so that core:os and Windows open it if it is on a share (temp), else path itself.
//
// In the long form Windows takes a name as it is. So this drops what Windows would: doubled
// separators and ".". A name with "..", or a part that ends in a dot or a space, which Windows
// drops, does not get the long form, and stays too long.
windowsShareName :: proc(path: string) -> string {
	SHARE :: `\\`
	if len(path) <= len(SHARE) ||
	   !windowsIsSeparator(path[0]) ||
	   !windowsIsSeparator(path[1]) ||
	   windowsIsSeparator(path[2]) {
		return path
	}
	rest := path[len(SHARE):]
	// \\?\ and \\.\ are no hosts: a name in the long form already, or a device.
	if (rest[0] == '?' || rest[0] == '.') && (len(rest) == 1 || windowsIsSeparator(rest[1])) {
		return path
	}
	short := path
	if !strings.has_prefix(path, SHARE) {
		short = strings.concatenate({SHARE, rest}, context.temp_allocator)
	}
	if windowsNameLength(path) < WINDOWS_NAME_LIMIT {
		return short
	}

	long := strings.builder_make(context.temp_allocator)
	strings.write_string(&long, `\\?\UNC`)
	parts := 0
	for len(rest) > 0 {
		end := 0
		for end < len(rest) && !windowsIsSeparator(rest[end]) {
			end += 1
		}
		part := rest[:end]
		rest = rest[min(end + 1, len(rest)):]
		if part == "" {
			continue
		}
		if part == "." {
			// Before the share Windows takes it for the share's name, and finds none.
			if parts < 2 {
				return short
			}
			continue
		}
		// A stream's name comes after a colon, and Windows drops them before it too.
		file := part
		if colon := strings.index_byte(part, ':'); colon >= 0 {
			file = part[:colon]
		}
		for name in ([]string{part, file}) {
			if strings.has_suffix(name, ".") || strings.has_suffix(name, " ") {
				return short
			}
		}
		parts += 1
		strings.write_byte(&long, '\\')
		strings.write_string(&long, part)
	}
	return strings.to_string(long)
}

@(private = "file")
windowsIsSeparator :: proc(character: u8) -> bool {
	return character == '\\' || character == '/'
}

// In UTF-16 units, which Windows counts.
@(private = "file")
windowsNameLength :: proc(name: string) -> int {
	length := 0
	for character in name {
		length += 2 if character > 0xFFFF else 1
	}
	return length
}
