package client

import "core:sys/linux"
import "vendor:ENet"

// Waits until one of sockets has something to read or timeoutMS passed, and sets readable for each
// that has. False when the wait itself failed.
@(private)
networkPollSockets :: proc(sockets: []ENet.Socket, readable: []bool, timeoutMS: i32) -> bool {
	entries := make([]linux.Poll_Fd, len(sockets), context.temp_allocator)
	for socket, index in sockets {
		entries[index] = {
			fd     = linux.Fd(socket),
			events = {.IN},
		}
	}
	count, errno := linux.poll(entries, timeoutMS)
	if errno == .EINTR {
		return true
	}
	if errno != .NONE {
		return false
	}
	found := false
	for entry, index in entries {
		readable[index] = .IN in entry.revents
		found ||= readable[index]
	}
	// Only an error is reported, which would end every wait at once.
	return count == 0 || found
}
