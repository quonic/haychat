package link_opener

// haychat-link-opener: what Windows starts for a haychat:// link (#311, Windows only).
//
// haychat-client.exe is a console program, for its log, --headless and the diagnostics. For one
// that a browser starts, Windows opens a terminal window. That closes as soon as the link went to
// the HayChat window that already runs, and then Windows puts that window in front by itself:
// before it has read the link, and however often it came to the front already.
//
// This program has no console (-subsystem:windows). It starts the client next to it with the
// link, without a terminal window, lets it take the foreground, and ends. The client does the
// rest, as it does when it is started with a link itself (client/mime-handler.odin).
//
// Any web page can open a link. It is passed on only when it is the one argument there is and has
// only characters that a HayChat link can have, so it can neither leave its quotes nor become
// another option of the client's. For any other link the client gets UNUSABLE_LINK, a fixed text,
// and says that the link cannot be used (#348).

import "core:strings"

CLIENT_NAME :: "haychat-client.exe"
// As in client/invite_link.odin; testLinkOpenerTakesEveryLink (client) compares them.
LINK_SCHEME :: "haychat://"
LINK_MAX_BYTES :: 512
UNUSABLE_LINK :: LINK_SCHEME + "#"

// What to start the client with for these arguments (without the program's name): the link,
// borrowed from them, or UNUSABLE_LINK. ok is false when no link was opened.
linkForClient :: proc(args: []string) -> (link: string, ok: bool) {
	if len(args) == 0 || !hasLinkScheme(args[0]) {
		return "", false
	}
	if taken, takenOK := linkOfArguments(args); takenOK {
		return taken, true
	}
	return UNUSABLE_LINK, true
}

@(private = "file")
hasLinkScheme :: proc(text: string) -> bool {
	return(
		len(text) >= len(LINK_SCHEME) &&
		strings.equal_fold(text[:len(LINK_SCHEME)], LINK_SCHEME)
	)
}

// The link in the arguments (without the program's name), borrowed; ok is false when there is
// anything else in them.
linkOfArguments :: proc(args: []string) -> (link: string, ok: bool) {
	if len(args) != 1 {
		return "", false
	}
	link = args[0]
	if len(link) > LINK_MAX_BYTES || !hasLinkScheme(link) {
		return "", false
	}
	for index in 0 ..< len(link) {
		// A quote would end the argument, and so would a backslash before the closing one.
		if link[index] <= ' ' || link[index] >= 0x7f || link[index] == '"' || link[index] == '\\' {
			return "", false
		}
	}
	return link, true
}

// The folder of path, with the separator at its end, borrowed from it.
folderOf :: proc(path: string) -> string {
	return path[:strings.last_index_any(path, "\\/") + 1]
}

// The client next to ownPath, this program's own.
clientPathNextTo :: proc(ownPath: string, allocator := context.allocator) -> string {
	return strings.concatenate({folderOf(ownPath), CLIENT_NAME}, allocator)
}

// The client's command line for a link of linkOfArguments. A Windows path has no quotes.
clientCommandLine :: proc(
	clientPath, link: string,
	allocator := context.allocator,
) -> string {
	return strings.concatenate({"\"", clientPath, "\" \"", link, "\""}, allocator)
}
