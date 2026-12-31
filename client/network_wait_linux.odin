package client

import "core:sys/linux"
import "vendor:ENet"

// Waits until one of sockets has something to read or timeoutMS passed, and sets readable for each
// that has.
@(private)
networkPollSockets :: proc(
	sockets: []ENet.Socket,
	readable: []bool,
	timeoutMS: i32,
) -> NetworkPollResult {
	entries := make([]linux.Poll_Fd, len(sockets), context.temp_allocator)
	for socket, index in sockets {
		entries[index] = {
			fd     = linux.Fd(socket),
			events = {.IN},
		}
	}
	count, errno := linux.poll(entries, timeoutMS)
	if errno == .EINTR {
		return .Waited
	}
	if errno != .NONE {
		return .Failed
	}
	found, closed: bool
	for entry, index in entries {
		readable[index] = .IN in entry.revents
		found ||= readable[index]
		closed ||= .NVAL in entry.revents
	}
	if count == 0 || found {
		return .Waited
	}
	// Only an error is reported, which would end every wait at once.
	return closed ? .Closed : .Failed
}
