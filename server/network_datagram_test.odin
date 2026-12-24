package server

import "core:testing"
import "core:time"
import "vendor:ENet"

// The relay's datagrams go out while ENet's packet throttle is shut, on both channels (#335;
// common/enetdatagram has the tests that shut it with a round trip time that really rises), and
// what never left is counted.
@(test)
testRelayedDatagramsPassAShutThrottle :: proc(t: ^testing.T) {
	DATAGRAMS :: 32
	DEADLINE :: 15 * time.Second
	testing.set_fail_timeout(t, 60 * time.Second)
	assert(ENet.initialize() == 0, "expected ENet to initialise")
	address := ENet.Address{}
	assert(ENet.address_set_host(&address, "127.0.0.1") == 0, "expected 127.0.0.1 to resolve")
	host := ENet.host_create(&address, 1, NETWORK_CHANNEL_COUNT, 0, 0)
	clientHost := ENet.host_create(nil, 1, NETWORK_CHANNEL_COUNT, 0, 0)
	assert(host != nil && clientHost != nil, "expected two ENet hosts on 127.0.0.1")
	defer ENet.host_destroy(host)
	defer ENet.host_destroy(clientHost)
	target := host.address
	clientPeer := ENet.host_connect(clientHost, &target, NETWORK_CHANNEL_COUNT, 0)
	assert(clientPeer != nil, "expected the client host to start connecting")

	peer: ^ENet.Peer
	received: [NetworkChannel]int
	service :: proc(host, clientHost: ^ENet.Host, received: ^[NetworkChannel]int) -> ^ENet.Peer {
		connected: ^ENet.Peer
		event: ENet.Event
		for ENet.host_service(host, &event, 0) > 0 {
			if event.type == .CONNECT {
				connected = event.peer
			}
		}
		for ENet.host_service(clientHost, &event, 0) > 0 {
			if event.type == .RECEIVE {
				received[NetworkChannel(event.channelID)] += 1
				ENet.packet_destroy(event.packet)
			}
		}
		time.sleep(time.Millisecond)
		return connected
	}
	start := time.tick_now()
	for peer == nil && time.tick_since(start) < DEADLINE {
		peer = service(host, clientHost, &received)
	}
	assert(peer != nil, "expected a connection on 127.0.0.1 within 15 s")

	peerManager := PeerManager_init()
	defer PeerManager_deinit(&peerManager)
	assert(PeerManager_addPeer(&peerManager, {id = 7, enetPeer = peer}), "expected the peer")
	voiceRelay: VoiceRelay
	videoRelay: VideoRelay
	state := NetworkLoopState {
		peerManager = &peerManager,
		enetHost    = host,
		voiceRelay  = &voiceRelay,
		videoRelay  = &videoRelay,
	}
	datagram := [?]u8{1, 2, 3, 4}
	for _ in 0 ..< DATAGRAMS {
		peer.packetThrottle = 0
		assert(networkLoop__voiceSend(&state, 7, datagram[:]), "expected voice to queue")
		peer.packetThrottle = 0
		assert(networkLoop__videoSend(&state, 7, datagram[:]), "expected video to queue")
		ENet.host_flush(host)
	}
	start = time.tick_now()
	for received[.Voice] + received[.Video] < 2 * DATAGRAMS && time.tick_since(start) < DEADLINE {
		service(host, clientHost, &received)
	}
	testing.expectf(
		t,
		received[.Voice] == DATAGRAMS && received[.Video] == DATAGRAMS,
		"expected %d voice and video datagrams each, got %v",
		DATAGRAMS,
		received,
	)
	testing.expect(
		t,
		voiceRelay.stats.enetDrops == 0 && videoRelay.stats.enetDrops == 0,
		"expected ENet to drop nothing",
	)

	assert(networkLoop__voiceSend(&state, 7, datagram[:]), "expected voice to queue")
	assert(networkLoop__videoSend(&state, 7, datagram[:]), "expected video to queue")
	assert(networkLoop__videoSend(&state, 7, datagram[:]), "expected video to queue")
	ENet.peer_reset(peer)
	testing.expectf(
		t,
		voiceRelay.stats.enetDrops == 1 && videoRelay.stats.enetDrops == 2,
		"expected what was queued when the connection ended to be counted by kind, got %d and %d",
		voiceRelay.stats.enetDrops,
		videoRelay.stats.enetDrops,
	)
	testing.expect(
		t,
		!networkLoop__voiceSend(&state, 7, datagram[:]) &&
		!networkLoop__videoSend(&state, 8, datagram[:]),
		"expected no send to a peer without a connection, nor to one that does not exist",
	)
	published, loaded: VoiceRelayStats
	VoiceRelayStats_publish(&published, voiceRelay.stats)
	loaded = VoiceRelayStats_load(&published)
	publishedVideo, loadedVideo: VideoRelayStats
	VideoRelayStats_publish(&publishedVideo, videoRelay.stats)
	loadedVideo = VideoRelayStats_load(&publishedVideo)
	testing.expect(
		t,
		loaded.enetDrops == 1 && loadedVideo.enetDrops == 2,
		"expected the drops in the published counters",
	)
}
