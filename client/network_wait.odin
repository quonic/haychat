package client

import "core:sync"
import "core:time"
import "vendor:ENet"

// How the network worker waits between two passes (#135): on the servers' sockets and on a socket
// of its own, the wake-up, until a packet arrives, something is due, or another thread changed
// something under the lock that is due sooner than the worker meant to look.
//
// No caller has to remember the wake-up. ClientNetworkWorker_unlock compares what is due now with
// what the sleeping worker waits for, so whatever a thread did under the lock counts. What was sent
// is on the wire by then (every send flushes); the worker only has to know when to send it again.
//
// The wake-up is a UDP socket connected to itself on 127.0.0.1, made and read with ENet's own
// socket procedures, so Linux and Windows differ only in networkPollSockets. Where it does not
// work (no loopback, or a program that filters it) and when a wait fails, the worker looks every
// NETWORK_WORKER_FALLBACK_WAIT.

// The longest wait. ENet needs a pass now and then for its pings (every 500 ms).
NETWORK_WORKER_MAX_WAIT :: 100 * time.Millisecond
NETWORK_WORKER_FALLBACK_WAIT :: 5 * time.Millisecond
// The shortest wait for an acknowledgement that is overdue, whatever ENet's timer says: it may stay
// in the past for a moment.
NETWORK_WORKER_RESEND_WAIT :: 5 * time.Millisecond
@(private = "file")
WAKE_UP_CHECK_MS :: 200

NetworkWaitResult :: enum u8 {
	Due, // there was work already
	Packet, // a server's socket has something to read
	Woken, // another thread woke the worker, or closed a socket it waited on
	TimedOut,
	Fallback, // the wait was not possible: slept instead
}

@(private)
NetworkPollResult :: enum u8 {
	Waited,
	Closed, // the wait ended for a closed socket, and none has something to read
	Failed,
}

// Makes the wake-up socket and checks that a datagram comes through.
@(private)
networkWakeUpOpen :: proc() -> Maybe(ENet.Socket) {
	if !clientEnsureENetInitialized() {
		return nil
	}
	socket := ENet.socket_create(.DATAGRAM)
	if socket == ENet.SOCKET_NULL {
		return nil
	}
	address: ENet.Address
	readable: [1]bool
	if ENet.address_set_host(&address, "127.0.0.1") == 0 &&
	   ENet.socket_bind(socket, &address) == 0 &&
	   ENet.socket_get_address(socket, &address) == 0 &&
	   ENet.socket_connect(socket, &address) == 0 &&
	   ENet.socket_set_option(socket, .NONBLOCK, 1) == 0 &&
	   networkWakeUpSend(socket) &&
	   networkPollSockets({socket}, readable[:], WAKE_UP_CHECK_MS) == .Waited &&
	   readable[0] {
		networkWakeUpDrain(socket)
		return socket
	}
	ENet.socket_destroy(socket)
	return nil
}

@(private = "file")
networkWakeUpSend :: proc(socket: ENet.Socket) -> bool {
	datagram: [1]u8
	buffer := ENet.Buffer {
		data       = &datagram[0],
		dataLength = len(datagram),
	}
	return ENet.socket_send(socket, nil, &buffer, 1) == len(datagram)
}

@(private = "file")
networkWakeUpDrain :: proc(socket: ENet.Socket) {
	datagram: [1]u8
	buffer := ENet.Buffer {
		data       = &datagram[0],
		dataLength = len(datagram),
	}
	for ENet.socket_receive(socket, nil, &buffer, 1) > 0 {
	}
}

// Ends the worker's wait, or its next one. Any thread may call it while the worker exists.
ClientNetworkWorker_wake :: proc(worker: ^ClientNetworkWorker) {
	if wakeUp, ok := worker.wakeUp.?; ok {
		_ = networkWakeUpSend(wakeUp)
	}
}

// How long transport can go without a pass, at most longest. Needs the lock.
@(private = "file")
ClientServerTransport_untilDue :: proc(
	transport: ^ClientServerTransport,
	now: time.Tick,
	longest: time.Duration,
) -> time.Duration {
	wait := longest
	switch transport.connection.status {
	case .Idle, .Failed:
		return longest
	case .Disconnected:
		wait = min(wait, time.tick_diff(now, transport.connection.nextAttemptAt))
	case .Connecting, .Handshaking:
		wait = min(wait, time.tick_diff(now, transport.connection.deadline))
	case .Established:
		// Something ended the session outside a pass.
		if !ClientServerTransport_isConnected(transport) {
			return 0
		}
		if ClientServerTransport_envelopePartIsDue(transport) {
			return 0
		}
	case .Registering:
	}
	if ClientServerTransport_hasLiveENetSession(transport) {
		// The last pass stopped at its limit with packets left that ENet has read already, so
		// the socket does not tell of them.
		if !enetListIsEmpty(&transport.enetHost.dispatchQueue) {
			return 0
		}
		peer := transport.enetPeer
		if !enetListIsEmpty(&peer.sentReliableCommands) {
			resend := time.Duration(i32(peer.nextTimeout - ENet.time_get())) * time.Millisecond
			wait = min(wait, max(resend, NETWORK_WORKER_RESEND_WAIT))
		}
	}
	return max(wait, 0)
}

@(private = "file")
enetListIsEmpty :: proc(list: ^ENet.List) -> bool {
	return list.sentinel.next == &list.sentinel
}

// How long the worker may wait now. Needs the lock.
@(private)
ClientNetworkWorker_untilDue :: proc(
	worker: ^ClientNetworkWorker,
	now: time.Tick,
) -> time.Duration {
	wait := worker.longestWait
	for &transport in worker.transports {
		wait = min(wait, ClientServerTransport_untilDue(&transport, now, wait))
	}
	return wait
}

// What every holder of the lock leaves behind it: the transfer workers hear of a session that ended
// or began, and a sleeping worker is woken when something is due before it would look. Needs the
// lock.
@(private)
ClientNetworkWorker_noteChanges :: proc(worker: ^ClientNetworkWorker) {
	for &transport in worker.transports {
		session := ClientServerTransport_isConnected(&transport) ? transport.sessionGeneration : 0
		if session != transport.notedSession {
			transport.notedSession = session
			if transport.transfers != nil {
				ClientTransferWorker_sessionChanged(transport.transfers)
			}
		}
	}
	if worker.sleeping {
		now := time.tick_now()
		// ENet's timer counts whole milliseconds, so the same moment may look up to one sooner.
		due := ClientNetworkWorker_untilDue(worker, now) + time.Millisecond
		if time.tick_diff(now, worker.sleepsUntil) > due {
			// Once is enough: it looks at everything then.
			worker.sleeping = false
			ClientNetworkWorker_wake(worker)
		}
	}
}

// Waits until the next pass is worth making. Only the worker's own thread calls it.
@(private)
ClientNetworkWorker_wait :: proc(worker: ^ClientNetworkWorker) -> NetworkWaitResult {
	sockets := make([dynamic]ENet.Socket, 0, len(worker.transports) + 1, context.temp_allocator)
	sync.mutex_lock(&worker.mutex)
	now := time.tick_now()
	wait := ClientNetworkWorker_untilDue(worker, now)
	if wait <= 0 {
		sync.mutex_unlock(&worker.mutex)
		return .Due
	}
	wakeUp, hasWakeUp := worker.wakeUp.?
	if hasWakeUp {
		append(&sockets, wakeUp)
	} else {
		wait = min(wait, NETWORK_WORKER_FALLBACK_WAIT)
	}
	// Another thread may close one of these during the wait. It wakes the worker for that.
	for &transport in worker.transports {
		if transport.enetHost != nil {
			append(&sockets, transport.enetHost.socket)
		}
	}
	worker.sleeping = true
	worker.sleepsUntil = time.tick_add(now, wait)
	sync.mutex_unlock(&worker.mutex)

	readable := make([]bool, len(sockets), context.temp_allocator)
	// Rounded up, or the last part of a millisecond would be a busy loop.
	timeoutMS := i32((wait + time.Millisecond - 1) / time.Millisecond)
	result := networkPollSockets(sockets[:], readable, timeoutMS)
	// On Windows a socket closed during the wait ends it before the wake-up does. On Linux one that
	// was closed just before does. The next pass drops or replaces it; one that stays would make a
	// busy loop on Linux.
	closedNow := result == .Closed && !worker.closedBefore
	worker.closedBefore = result == .Closed
	if result != .Waited && !closedNow {
		time.sleep(min(wait, NETWORK_WORKER_FALLBACK_WAIT))
	}

	sync.mutex_lock(&worker.mutex)
	worker.sleeping = false
	sync.mutex_unlock(&worker.mutex)
	if closedNow {
		return .Woken
	}
	if result != .Waited {
		return .Fallback
	}
	if hasWakeUp && readable[0] {
		networkWakeUpDrain(wakeUp)
		return .Woken
	}
	for hasPacket in readable {
		if hasPacket {
			return .Packet
		}
	}
	return .TimedOut
}
