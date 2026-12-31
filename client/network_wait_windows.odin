package client

import win32 "core:sys/windows"
import "vendor:ENet"

// Waits until one of sockets has something to read or timeoutMS passed, and sets readable for each
// that has.
@(private)
networkPollSockets :: proc(
	sockets: []ENet.Socket,
	readable: []bool,
	timeoutMS: i32,
) -> NetworkPollResult {
	if len(sockets) == 0 {
		return .Failed // WSAPoll refuses an empty list.
	}
	entries := make([]win32.WSA_POLLFD, len(sockets), context.temp_allocator)
	for socket, index in sockets {
		entries[index] = {
			fd     = win32.SOCKET(socket),
			events = win32.POLLRDNORM,
		}
	}
	// A socket closed during the wait ends it, with POLLNVAL. One that was closed before does not,
	// as long as another is open: WSAPoll sets POLLNVAL, waits the whole time and returns 0. With
	// none open it fails at once.
	count := win32.WSAPoll(raw_data(entries), win32.c_ulong(len(entries)), timeoutMS)
	if count < 0 {
		return .Failed
	}
	found, closed: bool
	for entry, index in entries {
		readable[index] = entry.revents & win32.POLLRDNORM != 0
		found ||= readable[index]
		closed ||= entry.revents & win32.POLLNVAL != 0
	}
	if count == 0 || found {
		return .Waited
	}
	// Only an error is reported, which would end every wait at once.
	return closed ? .Closed : .Failed
}
