package enetdatagram

import "core:testing"
import "core:time"
import "vendor:ENet"

// These tests run two or three real ENet hosts on 127.0.0.1, so they also check what the ENet
// library that is really linked does, and that its peer has the fields where the bindings say.

TEST_CHANNEL_RELIABLE :: 0
TEST_CHANNEL_DATAGRAM :: 1
TEST_CHANNEL_COUNT :: 2
TEST_DATAGRAMS :: 64
// Generous for a loaded machine; every loop stops as soon as it has what it waits for.
TEST_DEADLINE :: 15 * time.Second

// One connection of the host under test: its own peer, and the other side.
TestConnection :: struct {
	peer:       ^ENet.Peer,
	remoteHost: ^ENet.Host,
	remotePeer: ^ENet.Peer,
	received:   int, // datagrams that arrived at the other side
}

@(private = "file")
testServiceRemote :: proc(connection: ^TestConnection) {
	event: ENet.Event
	for ENet.host_service(connection.remoteHost, &event, 0) > 0 {
		if event.type != .RECEIVE {
			continue
		}
		if event.channelID == TEST_CHANNEL_DATAGRAM {
			connection.received += 1
		}
		ENet.packet_destroy(event.packet)
	}
}

@(private = "file")
testServiceHost :: proc(host: ^ENet.Host) -> (connected: ^ENet.Peer) {
	event: ENet.Event
	for ENet.host_service(host, &event, 0) > 0 {
		#partial switch event.type {
		case .CONNECT:
			connected = event.peer
		case .RECEIVE:
			ENet.packet_destroy(event.packet)
		}
	}
	return connected
}

@(private = "file")
testHost :: proc() -> ^ENet.Host {
	assert(ENet.initialize() == 0, "expected ENet to initialise")
	address := ENet.Address{}
	assert(ENet.address_set_host(&address, "127.0.0.1") == 0, "expected 127.0.0.1 to resolve")
	host := ENet.host_create(&address, 4, TEST_CHANNEL_COUNT, 0, 0)
	assert(host != nil, "expected an ENet host on 127.0.0.1")
	return host
}

// Connects a new remote host to host. Every round trip takes at least 20 ms, so that the first
// ones ENet measures are longer than their variance; otherwise it never closes the throttle.
@(private = "file")
testConnect :: proc(host: ^ENet.Host) -> TestConnection {
	connection: TestConnection
	connection.remoteHost = ENet.host_create(nil, 1, TEST_CHANNEL_COUNT, 0, 0)
	assert(connection.remoteHost != nil, "expected a second ENet host")
	target := host.address
	connection.remotePeer = ENet.host_connect(connection.remoteHost, &target, TEST_CHANNEL_COUNT, 0)
	assert(connection.remotePeer != nil, "expected the second host to start connecting")
	start := time.tick_now()
	for connection.peer == nil && time.tick_since(start) < TEST_DEADLINE {
		testServiceRemote(&connection)
		connection.peer = testServiceHost(host)
		time.sleep(20 * time.Millisecond)
	}
	assert(connection.peer != nil, "expected a connection on 127.0.0.1 within 15 s")
	return connection
}

// Sends reliable packets whose acknowledgements all come back later than ENet expects of this
// peer: a link whose round trip time rises, with nothing lost.
@(private = "file")
testRaiseRoundTripTime :: proc(host: ^ENet.Host, connection: ^TestConnection) {
	PACKETS :: 40
	peer := connection.peer
	assert(
		peer.lastRoundTripTime > peer.lastRoundTripTimeVariance,
		"expected round trips longer than their variance, or ENet keeps the throttle open",
	)
	expected := peer.lastRoundTripTime + 2 * peer.lastRoundTripTimeVariance
	content := [?]u8{1}
	for _ in 0 ..< PACKETS {
		packet := ENet.packet_create(raw_data(content[:]), len(content), {.RELIABLE})
		assert(ENet.peer_send(peer, TEST_CHANNEL_RELIABLE, packet) == 0, "reliable packet")
	}
	ENet.host_flush(host)
	time.sleep(time.Duration(expected + 30) * time.Millisecond)
	start := time.tick_now()
	for peer.reliableDataInTransit > 0 && time.tick_since(start) < TEST_DEADLINE {
		testServiceRemote(connection)
		testServiceHost(host)
		time.sleep(time.Millisecond)
	}
	assert(peer.reliableDataInTransit == 0, "expected every reliable packet acknowledged")
}

// Services both sides until the remote has count datagrams, or none came for half a second.
@(private = "file")
testReceive :: proc(host: ^ENet.Host, connection: ^TestConnection, count: int) {
	last := time.tick_now()
	for connection.received < count && time.tick_since(last) < 500 * time.Millisecond {
		before := connection.received
		testServiceHost(host)
		testServiceRemote(connection)
		if connection.received != before {
			last = time.tick_now()
		}
		time.sleep(time.Millisecond)
	}
}

@(private = "file")
testDisconnect :: proc(connection: TestConnection) {
	ENet.peer_disconnect_now(connection.remotePeer, 0)
	ENet.host_destroy(connection.remoteHost)
}

// The defect and the fix on one connection: after the round trip time has risen, ENet throws
// away datagrams that peer_send took, and those that send queued all arrive.
@(test)
testARisingRoundTripTimeCostsNoDatagrams :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 60 * time.Second)
	host := testHost()
	defer ENet.host_destroy(host)
	connection := testConnect(host)
	defer testDisconnect(connection)
	assert(
		connection.peer.packetThrottle == ENet.PEER_PACKET_THROTTLE_SCALE &&
		connection.peer.packetThrottleInterval == ENet.PEER_PACKET_THROTTLE_INTERVAL,
		"expected a new peer with ENet's defaults; do the bindings match the library?",
	)
	datagram := [?]u8{1, 2, 3, 4}

	testRaiseRoundTripTime(host, &connection)
	throttle := connection.peer.packetThrottle
	assert(throttle < 16, "expected ENet to close the throttle, or this test shows nothing")
	for _ in 0 ..< TEST_DATAGRAMS {
		packet := ENet.packet_create(raw_data(datagram[:]), len(datagram), {.UNSEQUENCED})
		sent := ENet.peer_send(connection.peer, TEST_CHANNEL_DATAGRAM, packet)
		assert(sent == 0, "expected peer_send to take the datagram")
	}
	testReceive(host, &connection, TEST_DATAGRAMS)
	testing.expectf(
		t,
		connection.received < TEST_DATAGRAMS / 2,
		"expected ENet to drop most of %d datagrams at throttle %d, but %d arrived",
		TEST_DATAGRAMS,
		throttle,
		connection.received,
	)

	connection.received = 0
	drops: u64
	for _ in 0 ..< TEST_DATAGRAMS {
		// As if late acknowledgements came between any two of them.
		connection.peer.packetThrottle = 0
		assert(send(connection.peer, TEST_CHANNEL_DATAGRAM, datagram[:], &drops), "send")
		ENet.host_flush(host)
	}
	testReceive(host, &connection, TEST_DATAGRAMS)
	testing.expectf(
		t,
		connection.received == TEST_DATAGRAMS && drops == 0,
		"expected all %d datagrams to arrive, got %d (%d dropped by ENet)",
		TEST_DATAGRAMS,
		connection.received,
		drops,
	)
}

// A peer sets the throttle's values for the other side, with no word from the application. The
// worst it can ask for does not touch the datagrams.
@(test)
testAPeerCannotCloseTheThrottle :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 60 * time.Second)
	host := testHost()
	defer ENet.host_destroy(host)
	connection := testConnect(host)
	defer testDisconnect(connection)

	ENet.peer_throttle_configure(connection.remotePeer, 60_000, 0, ENet.PEER_PACKET_THROTTLE_SCALE)
	start := time.tick_now()
	for connection.peer.packetThrottleInterval != 60_000 && time.tick_since(start) < TEST_DEADLINE {
		testServiceRemote(&connection)
		testServiceHost(host)
		time.sleep(time.Millisecond)
	}
	assert(
		connection.peer.packetThrottleDeceleration == ENet.PEER_PACKET_THROTTLE_SCALE,
		"expected the other side's values at this side's peer",
	)
	testRaiseRoundTripTime(host, &connection)
	assert(connection.peer.packetThrottle == 0, "expected the throttle shut at one late answer")

	drops: u64
	datagram := [?]u8{1, 2, 3, 4}
	for _ in 0 ..< TEST_DATAGRAMS {
		assert(send(connection.peer, TEST_CHANNEL_DATAGRAM, datagram[:], &drops), "send")
	}
	ENet.host_flush(host)
	testReceive(host, &connection, TEST_DATAGRAMS)
	testing.expectf(
		t,
		connection.received == TEST_DATAGRAMS && drops == 0,
		"expected all %d datagrams to arrive, got %d (%d dropped by ENet)",
		TEST_DATAGRAMS,
		connection.received,
		drops,
	)
}

// A peer that announces next to no incoming bandwidth loses some of its own datagrams, once a
// second, and each is counted. Another peer of the same host loses nothing.
@(test)
testAPeersBandwidthLimitIsItsOwnLoss :: proc(t: ^testing.T) {
	ROUNDS :: 150 // of 20 ms: three seconds, so ENet's pass over the limits comes at least twice
	testing.set_fail_timeout(t, 60 * time.Second)
	host := testHost()
	defer ENet.host_destroy(host)
	limited, other := testConnect(host), testConnect(host)
	defer testDisconnect(limited)
	defer testDisconnect(other)

	// A real client announces what its host was created with; here it lies about this one peer.
	limited.remotePeer.outgoingBandwidth = 1
	ENet.host_bandwidth_limit(limited.remoteHost, 1, 0)
	start := time.tick_now()
	for limited.peer.incomingBandwidth != 1 && time.tick_since(start) < TEST_DEADLINE {
		testServiceRemote(&limited)
		testServiceRemote(&other)
		testServiceHost(host)
		time.sleep(time.Millisecond)
	}
	assert(limited.peer.incomingBandwidth == 1, "expected the limit at this side's peer")

	limited.received, other.received = 0, 0
	limitedDrops, otherDrops: u64
	datagram: [200]u8
	for _ in 0 ..< ROUNDS {
		assert(send(limited.peer, TEST_CHANNEL_DATAGRAM, datagram[:], &limitedDrops), "send")
		assert(send(other.peer, TEST_CHANNEL_DATAGRAM, datagram[:], &otherDrops), "send")
		testServiceHost(host)
		testServiceRemote(&limited)
		testServiceRemote(&other)
		time.sleep(20 * time.Millisecond)
	}
	testReceive(host, &limited, ROUNDS - int(limitedDrops))
	testReceive(host, &other, ROUNDS)
	testing.expectf(
		t,
		other.received == ROUNDS && otherDrops == 0,
		"expected the other peer to get all %d datagrams, got %d (%d dropped)",
		ROUNDS,
		other.received,
		otherDrops,
	)
	testing.expectf(
		t,
		limitedDrops > 0 && limited.received == ROUNDS - int(limitedDrops),
		"expected every datagram of the limited peer to arrive or to be counted, got %d of %d " +
		"and %d dropped",
		limited.received,
		ROUNDS,
		limitedDrops,
	)
	testing.expectf(
		t,
		limitedDrops < ROUNDS / 4,
		"expected a loss once a second only, got %d of %d datagrams",
		limitedDrops,
		ROUNDS,
	)
}

// A datagram that is still queued when the connection ends was never sent. One that ENet
// refuses, because there is no connection, is the caller's to count.
@(test)
testDatagramsOfAnEndedConnectionAreCounted :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 60 * time.Second)
	host := testHost()
	defer ENet.host_destroy(host)
	connection := testConnect(host)
	defer testDisconnect(connection)

	drops: u64
	datagram := [?]u8{1, 2, 3, 4}
	assert(send(connection.peer, TEST_CHANNEL_DATAGRAM, datagram[:], &drops), "send")
	assert(send(connection.peer, TEST_CHANNEL_DATAGRAM, datagram[:]), "send without a counter")
	ENet.peer_reset(connection.peer)
	testing.expectf(t, drops == 1, "expected the queued datagram to be counted, got %d", drops)
	testing.expect(
		t,
		!send(connection.peer, TEST_CHANNEL_DATAGRAM, datagram[:], &drops) && drops == 1,
		"expected a datagram without a connection to be refused and not counted as dropped",
	)
}
