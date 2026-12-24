package client

// Windows' mark for a file that came from the internet (#352).
//
// A browser writes it next to every download, as a second stream of the file with the name
// Zone.Identifier. Windows then asks before it starts such a program (SmartScreen), and Office
// opens such a document in Protected View. A file that somebody else sent is no different, so
// every file saved from a message or a report gets it: on its part file, as soon as there is one
// (clientTransferOpenPart), because a client that is killed leaves that behind with bytes that
// nobody has checked. The mark stays when the bytes are written and when the file gets its name.
// What the user exports, a key backup or their settings, is their own and gets none.
//
// Only the zone is in it. A browser also names the address a file came from, which here would
// leave the server's address, or whom one talks to, beside the file.
//
// Other systems have nothing of the kind that programs heed. There a saved file is only for the
// user, and not one that can be started.

import "core:os"
import "core:strings"

SAVED_FILE_MARK_STREAM :: ":Zone.Identifier"
// Zone 3 is the internet.
SAVED_FILE_MARK :: "[ZoneTransfer]\r\nZoneId=3\r\n"

// Marks the file at path. The seam that tests replace.
SavedFileMarkProc :: #type proc(path: string) -> os.Error

savedFileMark :: proc(path: string) -> os.Error {
	when ODIN_OS == .Windows {
		return savedFileMarkWrite(path)
	} else {
		return nil
	}
}

// Writes the mark's stream, which on any other system would be a file with that name. It fails
// where the file system has no streams (FAT, some network drives).
savedFileMarkWrite :: proc(path: string) -> os.Error {
	return os.write_entire_file_from_string(savedFileMarkStream(path), SAVED_FILE_MARK)
}

// The name of the mark's stream (temp). It is longer than the file's own, and Windows opens names
// of 260 characters and more only in the form \\?\, which core:os gives them, but not to those on a
// share: there the file was saved and its mark was not.
savedFileMarkStream :: proc(path: string) -> string {
	SHARE :: `\\`
	stream := strings.concatenate({path, SAVED_FILE_MARK_STREAM}, context.temp_allocator)
	if len(stream) < 260 ||
	   !strings.has_prefix(stream, SHARE) ||
	   strings.has_prefix(stream, `\\?\`) ||
	   strings.has_prefix(stream, `\\.\`) {
		return stream
	}
	// In that form Windows takes a name as it is, so only with its own separators.
	share, _ := strings.replace_all(stream[len(SHARE):], "/", `\`, context.temp_allocator)
	return strings.concatenate({`\\?\UNC\`, share}, context.temp_allocator)
}
