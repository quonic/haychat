package client

import "core:testing"
import "core:time"
import "vendor:ENet"

// A client's voice and video go out while ENet's packet throttle is shut (#335; the tests of
// common/enetdatagram shut it with a round trip time that really rises). What never left is in
// the counters of voice-stats and video-stats once the connection is gone.
@(test)
testClientDatagramsPassAShutThrottle :: proc(t: ^testing.T) {
	DATAGRAMS :: 32
	DEADLINE :: 15 * time.Second
	testing.set_fail_timeout(t, 60 * time.Second)
	assert(clientEnsureENetInitialized(), "expected ENet to initialise")
	address := ENet.Address{}
	assert(ENet.address_set_host(&address, "127.0.0.1") == 0, "expected 127.0.0.1 to resolve")
	serverHost := ENet.host_create(&address, 1, STARTUP_AUTH_CHANNEL_COUNT, 0, 0)
	assert(serverHost != nil, "expected a loopback ENet server host")
	defer ENet.host_destroy(serverHost)

	// Connects like a real client, up to the CONNECT event.
	transport: ClientServerTransport
	defer ClientServerTransport_releaseENetSession(&transport)
	transport.enetHost = ENet.host_create(nil, 1, STARTUP_AUTH_CHANNEL_COUNT, 0, 0)
	assert(transport.enetHost != nil, "expected a client ENet host")
	transport.enetPackets = new(ClientENetPackets)
	target := serverHost.address
	transport.enetPeer = ENet.host_connect(
		transport.enetHost,
		&target,
		STARTUP_AUTH_CHANNEL_COUNT,
		0,
	)
	assert(transport.enetPeer != nil, "expected the client to start connecting")

	voice, video: int
	connected := false
	start := time.tick_now()
	service :: proc(
		transport: ^ClientServerTransport,
		server: ^ENet.Host,
		voice, video: ^int,
	) -> bool {
		connected := false
		event: ENet.Event
		for ENet.host_service(transport.enetHost, &event, 0) > 0 {
			connected ||= event.type == .CONNECT
		}
		for ENet.host_service(server, &event, 0) > 0 {
			if event.type == .RECEIVE {
				voice^ += 1 if event.channelID == STARTUP_AUTH_CHANNEL_VOICE else 0
				video^ += 1 if event.channelID == STARTUP_AUTH_CHANNEL_VIDEO else 0
				ENet.packet_destroy(event.packet)
			}
		}
		time.sleep(time.Millisecond)
		return connected
	}
	for !connected && time.tick_since(start) < DEADLINE {
		connected = service(&transport, serverHost, &voice, &video)
	}
	assert(connected, "expected a connection on 127.0.0.1 within 15 s")

	datagram := [?]u8{1, 2, 3, 4}
	for _ in 0 ..< DATAGRAMS {
		transport.enetPeer.packetThrottle = 0
		assert(ClientServerTransport_sendVoiceDatagram(&transport, datagram[:]), "voice")
		transport.enetPeer.packetThrottle = 0
		assert(ClientServerTransport_sendVideoDatagram(&transport, datagram[:]), "video")
		ClientServerTransport_flushVideo(&transport)
	}
	start = time.tick_now()
	for voice + video < 2 * DATAGRAMS && time.tick_since(start) < DEADLINE {
		service(&transport, serverHost, &voice, &video)
	}
	testing.expectf(
		t,
		voice == DATAGRAMS && video == DATAGRAMS,
		"expected %d voice and video datagrams each, got %d and %d",
		DATAGRAMS,
		voice,
		video,
	)
	testing.expect(
		t,
		transport.voiceStats.enetDropped == 0 && transport.videoStats.enetDropped == 0,
		"expected ENet to drop nothing",
	)

	// Video waits for its flush, and here the connection ends first.
	assert(ClientServerTransport_sendVideoDatagram(&transport, datagram[:]), "video")
	ClientServerTransport_releaseENetSession(&transport)
	testing.expectf(
		t,
		transport.voiceStats.enetDropped == 0 && transport.videoStats.enetDropped == 1,
		"expected one lost video datagram, got %d voice and %d video",
		transport.voiceStats.enetDropped,
		transport.videoStats.enetDropped,
	)
	sent := transport.netStats.channels
	testing.expect(
		t,
		sent[STARTUP_AUTH_CHANNEL_VOICE].sentPackets == DATAGRAMS &&
		sent[STARTUP_AUTH_CHANNEL_VIDEO].sentPackets == DATAGRAMS + 1,
		"expected every datagram handed to ENet in the byte counters of its channel",
	)
	testing.expect(
		t,
		!ClientServerTransport_sendVoiceDatagram(&transport, datagram[:]) &&
		!ClientServerTransport_sendVideoDatagram(&transport, datagram[:]),
		"expected no send without a connection",
	)
}
