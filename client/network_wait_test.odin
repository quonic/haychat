#+test
package client

import "../common"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "vendor:ENet"

// The longest wait here. One that ends sooner did so for its reason; one that lasts this long
// missed what should have ended it, and its test fails.
@(private = "file")
LONGEST :: 5 * time.Second
// Only calculated with, never waited for.
@(private = "file")
NEVER :: 10 * time.Minute
@(private = "file")
TEST_LIMIT :: 30 * time.Second

@(private = "file")
NetworkWaitTest :: struct {
	config:     Config,
	transports: [1]ClientServerTransport,
	keys:       common.TransportState, // the server's
	server:     ^ENet.Host,
	peer:       ^ENet.Peer, // the client, as the server sees it
	worker:     ^ClientNetworkWorker,
}

// A worker without a thread and an established session over loopback, with nothing on its way.
@(private = "file")
networkWaitTestStart :: proc(t: ^testing.T) -> ^NetworkWaitTest {
	testing.set_fail_timeout(t, TEST_LIMIT)
	h := new(NetworkWaitTest)
	server := Server {
		id   = 1,
		name = "Wait Test",
		host = "localhost",
		port = common.DEFAULT_SERVER_PORT,
	}
	servers := make([dynamic]Server)
	append(&servers, server)
	h.config = testConfigWithServers(servers)
	ok: bool
	h.transports[0], h.keys, ok = buildEstablishedTransportPair(server, h.config)
	assert(ok, "expected transport pair setup to succeed")
	transport := &h.transports[0]
	transport.connection.status = .Established
	transport.sessionGeneration = 1

	assert(clientEnsureENetInitialized(), "expected ENet to initialise")
	address: ENet.Address
	assert(ENet.address_set_host(&address, "127.0.0.1") == 0, "expected 127.0.0.1 to resolve")
	h.server = ENet.host_create(&address, 1, STARTUP_AUTH_CHANNEL_COUNT, 0, 0)
	transport.enetHost = ENet.host_create(nil, 1, STARTUP_AUTH_CHANNEL_COUNT, 0, 0)
	assert(h.server != nil && transport.enetHost != nil, "expected two ENet hosts")
	address.port = h.server.address.port
	transport.enetPeer = ENet.host_connect(
		transport.enetHost,
		&address,
		STARTUP_AUTH_CHANNEL_COUNT,
		0,
	)
	connected := false
	for !connected || h.peer == nil {
		event: ENet.Event
		for ENet.host_service(transport.enetHost, &event, 0) > 0 {
			connected ||= event.type == .CONNECT
		}
		networkWaitTestServe(h)
		time.sleep(100 * time.Microsecond)
	}
	// No pings, whatever holds the test up.
	ENet.peer_ping_interval(transport.enetPeer, u32(NEVER / time.Millisecond))
	ENet.peer_ping_interval(h.peer, u32(NEVER / time.Millisecond))
	networkWaitTestQuiet(h)

	h.worker = new(ClientNetworkWorker)
	h.worker.transports = h.transports[:]
	h.worker.longestWait = LONGEST
	h.worker.wakeUp = networkWakeUpOpen()
	assert(h.worker.wakeUp != nil, "expected a wake-up socket over loopback")
	return h
}

@(private = "file")
networkWaitTestStop :: proc(h: ^NetworkWaitTest) {
	ClientNetworkWorker_stop(h.worker)
	ClientServerTransport_deinit(&h.transports[0])
	common.TransportState_deinit(&h.keys)
	ENet.host_destroy(h.server)
	Config_deinit(&h.config)
	free(h)
}

@(private = "file")
networkWaitTestServe :: proc(h: ^NetworkWaitTest) {
	event: ENet.Event
	for ENet.host_service(h.server, &event, 0) > 0 {
		#partial switch event.type {
		case .CONNECT:
			h.peer = event.peer
		case .RECEIVE:
			ENet.packet_destroy(event.packet)
		}
	}
}

// Both sides until everything is acknowledged and the client's socket stays empty.
@(private = "file")
networkWaitTestQuiet :: proc(h: ^NetworkWaitTest) {
	transport := &h.transports[0]
	quiet := 0
	for quiet < 20 {
		event: ENet.Event
		for ENet.host_service(transport.enetHost, &event, 0) > 0 {
		}
		networkWaitTestServe(h)
		isEmpty :=
			transport.enetPeer.sentReliableCommands.sentinel.next ==
				&transport.enetPeer.sentReliableCommands.sentinel &&
			h.peer.sentReliableCommands.sentinel.next == &h.peer.sentReliableCommands.sentinel
		quiet = isEmpty ? quiet + 1 : 0
		time.sleep(100 * time.Microsecond)
	}
}

// Reliable packets on the voice channel: the client counts each, and drops it.
@(private = "file")
networkWaitTestSend :: proc(h: ^NetworkWaitTest, count: int) {
	bytes := [?]u8{1, 2, 3}
	for _ in 0 ..< count {
		packet := ENet.packet_create(&bytes[0], len(bytes), {.RELIABLE})
		assert(ENet.peer_send(h.peer, STARTUP_AUTH_CHANNEL_VOICE, packet) == 0, "expected to send")
	}
	ENet.host_flush(h.server)
}

@(private = "file")
networkWaitTestReceived :: proc(h: ^NetworkWaitTest) -> u64 {
	ClientNetworkWorker_lock(h.worker)
	defer ClientNetworkWorker_unlock(h.worker)
	return h.transports[0].voiceStats.datagramsReceived
}

@(private = "file")
NetworkWaitTestThread :: struct {
	h:      ^NetworkWaitTest,
	action: proc(h: ^NetworkWaitTest),
	ended:  bool, // atomic: the wait is over, perhaps before the thread saw it
}

// Waits on this thread while another one, once the wait began, does action under the worker's lock.
@(private = "file")
networkWaitTestDuring :: proc(
	h: ^NetworkWaitTest,
	action: proc(h: ^NetworkWaitTest),
) -> NetworkWaitResult {
	other := NetworkWaitTestThread {
		h      = h,
		action = action,
	}
	started := thread.create_and_start_with_data(&other, proc(data: rawptr) {
		other := (^NetworkWaitTestThread)(data)
		for !sync.atomic_load(&other.ended) {
			ClientNetworkWorker_lock(other.h.worker)
			sleeping := other.h.worker.sleeping
			if sleeping {
				other.action(other.h)
			}
			ClientNetworkWorker_unlock(other.h.worker)
			if sleeping {
				return
			}
			time.sleep(100 * time.Microsecond)
		}
	}, context)
	result := ClientNetworkWorker_wait(h.worker)
	sync.atomic_store(&other.ended, true)
	thread.join(started)
	thread.destroy(started)
	return result
}

@(test)
testNetworkWaitEndsWithAPacket :: proc(t: ^testing.T) {
	h := networkWaitTestStart(t)
	defer networkWaitTestStop(h)
	result := networkWaitTestDuring(h, proc(h: ^NetworkWaitTest) {
		networkWaitTestSend(h, 1)
	})
	testing.expect_value(t, result, NetworkWaitResult.Packet)
	// It is still there for the pass, and a packet from before the wait ends it too.
	testing.expect_value(t, ClientNetworkWorker_wait(h.worker), NetworkWaitResult.Packet)
	ClientNetworkWorker_servicePass(h.worker)
	testing.expect_value(t, networkWaitTestReceived(h), 1)
}

// What a pass finds came since the one before, and is noted as of that: a computer that slept in
// between heard nothing from the server meanwhile. Without an answer the time stays.
@(test)
testNetworkWorkerNotesWhenTheServerWasHeard :: proc(t: ^testing.T) {
	h := networkWaitTestStart(t)
	defer networkWaitTestStop(h)
	transport := &h.transports[0]
	ClientNetworkWorker_servicePass(h.worker)
	BEFORE_THE_SLEEP :: 1_000
	ENet.peer_ping(transport.enetPeer)
	ENet.host_flush(transport.enetHost)
	for heard := transport.heardAt; transport.heardAt == heard; {
		networkWaitTestServe(h)
		h.worker.passedAt = BEFORE_THE_SLEEP
		ClientNetworkWorker_servicePass(h.worker)
		time.sleep(time.Millisecond)
	}
	testing.expect_value(t, transport.heardAt, BEFORE_THE_SLEEP)
	testing.expect(t, h.worker.passedAt > BEFORE_THE_SLEEP, "expected the pass's own time noted")
	ClientNetworkWorker_servicePass(h.worker)
	testing.expect_value(t, transport.heardAt, BEFORE_THE_SLEEP)
}

@(test)
testNetworkWaitEndsForWhatAnotherThreadLeaves :: proc(t: ^testing.T) {
	Case :: struct {
		name:   string,
		action: proc(h: ^NetworkWaitTest),
	}
	cases := [?]Case {
		{"a connection asked for", proc(h: ^NetworkWaitTest) {
				ClientServerTransport_requestConnect(&h.transports[0], time.Tick{})
			}},
		{"a session that failed outside a pass", proc(h: ^NetworkWaitTest) {
				h.transports[0].transport.phase = .Failed
			}},
		{"a packet to send again", proc(h: ^NetworkWaitTest) {
				transport := &h.transports[0]
				byte: [1]u8
				sent := ClientServerTransport_sendENetPacket(
					transport.enetHost,
					transport.enetPeer,
					STARTUP_AUTH_CHANNEL_CHAT,
					byte[:],
				)
				assert(sent, "expected to send")
			}},
	}
	for test in cases {
		h := networkWaitTestStart(t)
		result := networkWaitTestDuring(h, test.action)
		testing.expectf(
			t,
			result == .Woken,
			"%s: expected a wake-up, got %v",
			test.name,
			result,
		)
		networkWaitTestStop(h)
	}
}

// Taking the lock for something that changes nothing, as a voice frame does 50 times a second and
// a video fragment far more often, leaves the worker asleep.
@(test)
testNetworkWaitGoesOnWhenNothingIsDue :: proc(t: ^testing.T) {
	h := networkWaitTestStart(t)
	defer networkWaitTestStop(h)
	h.worker.longestWait = 300 * time.Millisecond
	result := networkWaitTestDuring(h, proc(h: ^NetworkWaitTest) {
		transport := &h.transports[0]
		datagram := [?]u8{1, 2, 3}
		sent := ClientServerTransport_queueDatagram(
			transport,
			STARTUP_AUTH_CHANNEL_VOICE,
			datagram[:],
		)
		assert(sent, "expected to send")
		ENet.host_flush(transport.enetHost)
	})
	testing.expect_value(t, result, NetworkWaitResult.TimedOut)
}

// The same while a packet waits for its acknowledgement, when the wait ends with ENet's timer. That
// counts in whole milliseconds: compared to the nanosecond, about half of the waits ended early.
@(test)
testNetworkWaitGoesOnWhileAPacketIsInFlight :: proc(t: ^testing.T) {
	h := networkWaitTestStart(t)
	defer networkWaitTestStop(h)
	transport := &h.transports[0]
	byte: [1]u8
	sent := ClientServerTransport_sendENetPacket(
		transport.enetHost,
		transport.enetPeer,
		STARTUP_AUTH_CHANNEL_CHAT,
		byte[:],
	)
	assert(sent, "expected to send")
	WAITS :: 40
	woken := 0
	for _ in 0 ..< WAITS {
		transport.enetPeer.nextTimeout = ENet.time_get() + 20
		result := networkWaitTestDuring(h, proc(h: ^NetworkWaitTest) {
			// Anywhere in a millisecond.
			time.sleep(time.Duration(time.tick_now()._nsec % 1000) * time.Microsecond)
		})
		woken += result == .Woken ? 1 : 0
	}
	// Not none: a thread that is held up between its two clocks sees a difference too.
	testing.expectf(t, woken <= WAITS / 5, "%d of %d waits ended early", woken, WAITS)
}

// A wake-up ends one wait. Left in the socket it would end every later one at once.
@(test)
testNetworkWaitTakesItsWakeUp :: proc(t: ^testing.T) {
	h := networkWaitTestStart(t)
	defer networkWaitTestStop(h)
	result := networkWaitTestDuring(h, proc(h: ^NetworkWaitTest) {
		ClientNetworkWorker_wake(h.worker)
		ClientNetworkWorker_wake(h.worker)
	})
	testing.expect_value(t, result, NetworkWaitResult.Woken)
	h.worker.longestWait = 50 * time.Millisecond
	testing.expect_value(t, ClientNetworkWorker_wait(h.worker), NetworkWaitResult.TimedOut)
}

// A closed socket must not make the worker spin. poll ends each wait on one at once, so the first
// means another look and later ones a short sleep. WSAPoll ends a wait only for a socket that is
// closed during it (the next test), and waits its full time on one that was closed before.
@(test)
testNetworkWaitDoesNotSpinOnAClosedSocket :: proc(t: ^testing.T) {
	h := networkWaitTestStart(t)
	defer networkWaitTestStop(h)
	transport := &h.transports[0]
	socket := transport.enetHost.socket
	defer transport.enetHost.socket = socket
	// Never opened: the number of a closed one may belong to another test by now.
	CLOSED :: ENet.Socket(1 << 20)
	h.worker.longestWait = 50 * time.Millisecond

	expected := [?]NetworkWaitResult{.Woken, .Fallback, .Fallback}
	when ODIN_OS == .Windows {
		expected = {.TimedOut, .TimedOut, .TimedOut}
	}
	transport.enetHost.socket = CLOSED
	for want in expected {
		testing.expect_value(t, ClientNetworkWorker_wait(h.worker), want)
	}
	transport.enetHost.socket = socket
	testing.expect_value(t, ClientNetworkWorker_wait(h.worker), NetworkWaitResult.TimedOut)
	transport.enetHost.socket = CLOSED
	testing.expect_value(t, ClientNetworkWorker_wait(h.worker), expected[0])
}

when ODIN_OS == .Windows {
	// poll does not notice this one.
	@(test)
	testNetworkWaitEndsForASocketClosedDuringIt :: proc(t: ^testing.T) {
		h := networkWaitTestStart(t)
		defer networkWaitTestStop(h)
		transport := &h.transports[0]
		socket := transport.enetHost.socket
		defer transport.enetHost.socket = socket
		h.worker.longestWait = time.Second

		// A socket closed before WSAPoll began, on a busy machine, does not end the wait: again.
		result := NetworkWaitResult.TimedOut
		for attempt := 0; attempt < 5 && result == .TimedOut; attempt += 1 {
			address: ENet.Address
			opened := ENet.socket_create(.DATAGRAM)
			assert(opened != ENet.SOCKET_NULL, "expected a socket")
			assert(ENet.address_set_host(&address, "127.0.0.1") == 0, "expected 127.0.0.1")
			assert(ENet.socket_bind(opened, &address) == 0, "expected the socket to bind")
			transport.enetHost.socket = opened
			result = networkWaitTestDuring(h, proc(h: ^NetworkWaitTest) {
				time.sleep(100 * time.Millisecond)
				ENet.socket_destroy(h.transports[0].enetHost.socket)
			})
		}
		testing.expect_value(t, result, NetworkWaitResult.Woken)
	}
}

@(test)
testNetworkWaitIsAsLongAsNothingIsDue :: proc(t: ^testing.T) {
	h := networkWaitTestStart(t)
	defer networkWaitTestStop(h)
	h.worker.longestWait = NEVER
	transport := &h.transports[0]
	now := time.tick_now()
	expect :: proc(
		t: ^testing.T,
		h: ^NetworkWaitTest,
		now: time.Tick,
		want: time.Duration,
		loc := #caller_location,
	) {
		got := ClientNetworkWorker_untilDue(h.worker, now)
		testing.expectf(t, got == want, "expected a wait of %v, got %v", want, got, loc = loc)
	}
	expect(t, h, now, NEVER)

	transport.connection.status = .Connecting
	transport.connection.deadline = time.tick_add(now, 3 * time.Second)
	expect(t, h, now, 3 * time.Second)
	expect(t, h, time.tick_add(now, 4 * time.Second), 0)
	transport.connection.status = .Handshaking
	expect(t, h, now, 3 * time.Second)

	transport.connection.status = .Disconnected
	transport.connection.nextAttemptAt = time.tick_add(now, 2 * time.Second)
	expect(t, h, now, 2 * time.Second)
	transport.connection.nextAttemptAt = {}
	expect(t, h, now, 0)
	for status in ([?]ClientConnectionStatus{.Idle, .Failed}) {
		transport.connection.status = status
		expect(t, h, now, NEVER)
	}
	transport.connection.status = .Established

	// Part of an envelope, unless as many as may be are on their way.
	transport.enetPackets = new(ClientENetPackets)
	append(&transport.envelopeUploads, EnvelopeUpload{})
	expect(t, h, now, 0)
	transport.enetPackets.envelopeParts = ENVELOPE_PARTS_IN_FLIGHT
	expect(t, h, now, NEVER)
	ClientServerTransport_clearEnvelopeUploads(transport)

	// Never sooner than NETWORK_WORKER_RESEND_WAIT, even when ENet's timer is in the past.
	byte: [1]u8
	assert(
		ClientServerTransport_sendENetPacket(
			transport.enetHost,
			transport.enetPeer,
			STARTUP_AUTH_CHANNEL_CHAT,
			byte[:],
		),
		"expected to send",
	)
	transport.enetPeer.nextTimeout = ENet.time_get() - 1000
	expect(t, h, now, NETWORK_WORKER_RESEND_WAIT)
	transport.enetPeer.nextTimeout = ENet.time_get() + 60_000
	wait := ClientNetworkWorker_untilDue(h.worker, now)
	testing.expectf(
		t,
		wait > 30 * time.Second && wait <= time.Minute,
		"expected a wait until ENet sends again, got %v",
		wait,
	)
}

// One pass takes only so many packets. ENet has read the others by then, so the socket is empty
// and only its queue tells of them.
@(test)
testNetworkWaitSeesWhatAPassLeft :: proc(t: ^testing.T) {
	h := networkWaitTestStart(t)
	defer networkWaitTestStop(h)
	COUNT :: 2 * (CLIENT_VOICE_DATAGRAMS_PER_SERVICE + CLIENT_VIDEO_DATAGRAMS_PER_SERVICE) + 1
	networkWaitTestSend(h, COUNT)
	due := 0
	for networkWaitTestReceived(h) < COUNT {
		result := ClientNetworkWorker_wait(h.worker)
		testing.expect(t, result != .TimedOut, "expected the wait to end for a packet")
		due += result == .Due ? 1 : 0
		ClientNetworkWorker_servicePass(h.worker)
		networkWaitTestServe(h)
	}
	testing.expect(t, due > 0, "expected a pass to leave packets behind")
}

// The worker's own thread: packets, then the stop. One that it only sees at the end of its wait
// takes about as long as that.
@(test)
testNetworkWorkerLosesNoWakeUp :: proc(t: ^testing.T) {
	h := networkWaitTestStart(t)
	defer networkWaitTestStop(h)
	worker := h.worker
	worker.thread = thread.create_and_start_with_data(worker, ClientNetworkWorker_run, context)
	for round in 1 ..= 300 {
		sentAt := time.tick_now()
		networkWaitTestSend(h, 1)
		for networkWaitTestReceived(h) < u64(round) {
			networkWaitTestServe(h)
			time.sleep(10 * time.Microsecond)
		}
		took := time.tick_since(sentAt)
		testing.expectf(t, took < LONGEST / 2, "packet %d was seen after %v", round, took)
	}
	stopAt := time.tick_now()
	for sync.atomic_load(&worker.stopping) == false {
		ClientNetworkWorker_lock(worker)
		sleeping := worker.sleeping
		ClientNetworkWorker_unlock(worker)
		if sleeping {
			ClientNetworkWorker_stopThread(worker)
		}
		networkWaitTestServe(h)
		time.sleep(100 * time.Microsecond)
	}
	testing.expect(t, worker.thread == nil, "expected the thread to stop")
	took := time.tick_since(stopAt)
	testing.expectf(t, took < LONGEST / 2, "the thread stopped after %v", took)
}

@(test)
testNetworkWaitWithoutAWakeUpLooksOften :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, TEST_LIMIT)
	worker := ClientNetworkWorker {
		longestWait = LONGEST,
	}
	start := time.tick_now()
	result := ClientNetworkWorker_wait(&worker)
	took := time.tick_since(start)
	// Linux waits on no socket at all, Windows sleeps.
	testing.expectf(
		t,
		result == .TimedOut || result == .Fallback,
		"expected a short wait, got %v",
		result,
	)
	testing.expectf(t, took < LONGEST / 2, "the short wait took %v", took)
}
