package client

import win32 "core:sys/windows"
import "vendor:ENet"

// Waits until one of sockets has something to read or timeoutMS passed, and sets readable for each
// that has. False when the wait itself failed.
@(private)
networkPollSockets :: proc(sockets: []ENet.Socket, readable: []bool, timeoutMS: i32) -> bool {
	if len(sockets) == 0 {
		return false // WSAPoll refuses an empty list.
	}
	entries := make([]win32.WSA_POLLFD, len(sockets), context.temp_allocator)
	for socket, index in sockets {
		entries[index] = {
			fd     = win32.SOCKET(socket),
			events = win32.POLLRDNORM,
		}
	}
	count := win32.WSAPoll(raw_data(entries), win32.c_ulong(len(entries)), timeoutMS)
	if count < 0 {
		return false
	}
	found := false
	for entry, index in entries {
		readable[index] = entry.revents & win32.POLLRDNORM != 0
		found ||= readable[index]
	}
	// Only an error is reported, which would end every wait at once.
	return count == 0 || found
}
