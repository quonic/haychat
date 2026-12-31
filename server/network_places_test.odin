package server

import "core:fmt"
import "core:testing"
import "core:time"
import "vendor:ENet"

// #419 with real ENet hosts on loopback. Each group of peers is one host on an address of its own
// (127.0.0.2 and on), which is what the server sees as one computer.

@(private = "file")
PLACES :: 4 * NETWORK_PEERS_PER_CAPACITY_UNIT // what a server has by default

@(private = "file")
PlacesTest :: struct {
	host:         ^ENet.Host,
	peerManager:  PeerManager,
	places:       NetworkPlaces,
	voiceRelay:   VoiceRelay,
	videoRelay:   VideoRelay,
	state:        NetworkLoopState,
	mainEndpoint: IPC_Endpoint,
	signInAfter:  time.Duration, // how long the router takes to sign a peer in; 0 for never
	signingIn:    [dynamic]PlacesTestSignIn,
	signedIn:     int,
}

@(private = "file")
PlacesTestSignIn :: struct {
	peerID: u32,
	at:     time.Tick,
}

@(private = "file")
PlacesTestPeers :: struct {
	host:      ^ENet.Host,
	connected: int,
	ended:     int,
}

@(private = "file")
placesTestInit :: proc(
	t: ^testing.T,
	h: ^PlacesTest,
	addressPercent := DEFAULT_SIGN_IN_IP_PERCENT,
	totalPercent := DEFAULT_SIGN_IN_PERCENT,
) {
	networkEndpoint: IPC_Endpoint
	h.mainEndpoint, networkEndpoint = networkTestInitNetworkIPC(t)
	assert(ENet.initialize() == 0, "expected ENet to initialise")
	address: ENet.Address
	assert(ENet.address_set_host(&address, "127.0.0.1") == 0, "expected 127.0.0.1")
	h.host = ENet.host_create(&address, PLACES, NETWORK_CHANNEL_COUNT, 0, 0)
	assert(h.host != nil, "expected a host on 127.0.0.1")
	h.peerManager = PeerManager_init()
	NetworkPlaces_init(&h.places, h.host, addressPercent, totalPercent)
	h.state = NetworkLoopState {
		peerManager = &h.peerManager,
		enetHost    = h.host,
		ipcEndpoint = networkEndpoint,
		voiceRelay  = &h.voiceRelay,
		videoRelay  = &h.videoRelay,
		places      = &h.places,
	}
}

@(private = "file")
placesTestDeinit :: proc(h: ^PlacesTest) {
	NetworkPlaces_deinit(&h.places)
	PeerManager_deinit(&h.peerManager)
	ENet.host_destroy(h.host)
	delete(h.signingIn)
}

// count peers on 127.0.0.last start to connect, all at once.
@(private = "file")
placesTestConnect :: proc(h: ^PlacesTest, last, count: int) -> (peers: PlacesTestPeers) {
	address: ENet.Address
	name := fmt.ctprintf("127.0.0.%d", last)
	assert(ENet.address_set_host(&address, name) == 0, "expected a loopback address")
	peers.host = ENet.host_create(&address, uint(count), NETWORK_CHANNEL_COUNT, 0, 0)
	assert(peers.host != nil, fmt.tprintf("expected a host on %s", name))
	target := h.host.address
	for _ in 0 ..< count {
		peer := ENet.host_connect(peers.host, &target, NETWORK_CHANNEL_COUNT, 0)
		assert(peer != nil, "expected the peer to start connecting")
	}
	ENet.host_flush(peers.host)
	return peers
}

// The longest wait for something that has to happen, on a busy machine too.
@(private = "file")
PLACES_WAIT :: 20 * time.Second
// How long to look whether more happens: ENet asks for a connection again after 0.5 s.
@(private = "file")
PLACES_LOOK :: 700 * time.Millisecond

// Runs the network loop's part and the groups until done says so or duration is over.
@(private = "file")
placesTestRun :: proc(
	h: ^PlacesTest,
	duration: time.Duration,
	groups: []^PlacesTestPeers,
	done: proc(h: ^PlacesTest, groups: []^PlacesTestPeers) -> bool = nil,
) {
	start := time.tick_now()
	for time.tick_since(start) < duration {
		assert(networkServiceENet(&h.state, 1), "expected the host to be serviced")
		for {
			msg, err := IPC_Client_poll(h.mainEndpoint)
			if err != nil {
				break
			}
			if connected, ok := msg.(NetworkPeerConnected); ok && h.signInAfter > 0 {
				append(&h.signingIn, PlacesTestSignIn{connected.peerId, time.tick_now()})
			}
			IPC__message_deinit(&msg)
		}
		for len(h.signingIn) > 0 && time.tick_since(h.signingIn[0].at) >= h.signInAfter {
			placesTestSignIn(h, h.signingIn[0].peerID)
			ordered_remove(&h.signingIn, 0)
		}
		for peers in groups {
			event: ENet.Event
			for ENet.host_service(peers.host, &event, 0) > 0 {
				#partial switch event.type {
				case .CONNECT:
					peers.connected += 1
				case .DISCONNECT:
					peers.ended += 1
				case .RECEIVE:
					ENet.packet_destroy(event.packet)
				}
			}
		}
		if done != nil && done(h, groups) {
			return
		}
	}
}

@(private = "file")
placesTestSignIn :: proc(h: ^PlacesTest, peerID: u32) {
	peer, ok := PeerManager_getPeer(&h.peerManager, peerID)
	assert(ok, "expected the peer to be there")
	NetworkPlaces_signedIn(&h.places, peer.enetPeer, time.tick_now())
	h.signedIn += 1
}

@(private = "file")
placesTestTaken :: proc(h: ^PlacesTest) -> (taken: int) {
	for index in 0 ..< PLACES {
		if h.host.peers[index].state != .DISCONNECTED {
			taken += 1
		}
	}
	return taken
}

// The case of #419: one computer asks for every place and says nothing. It gets half, however often
// it asks, and somebody else gets in at once.
@(test)
testSilentPeersOfOneAddressLeaveRoom :: proc(t: ^testing.T) {
	h: PlacesTest
	placesTestInit(t, &h)
	defer placesTestDeinit(&h)

	flood := placesTestConnect(&h, 2, PLACES)
	defer ENet.host_destroy(flood.host)
	placesTestRun(
		&h,
		PLACES_WAIT,
		{&flood},
		proc(h: ^PlacesTest, groups: []^PlacesTestPeers) -> bool {
			return groups[0].connected == PLACES / 2
		},
	)
	placesTestRun(&h, PLACES_LOOK, {&flood})
	assert(
		flood.connected == PLACES / 2 && placesTestTaken(&h) == PLACES / 2,
		fmt.tprintf("expected half of the places taken, got %d", flood.connected),
	)

	other := placesTestConnect(&h, 3, 1)
	defer ENet.host_destroy(other.host)
	placesTestRun(
		&h,
		PLACES_WAIT,
		{&flood, &other},
		proc(h: ^PlacesTest, groups: []^PlacesTestPeers) -> bool {return groups[1].connected == 1},
	)
	assert(other.connected == 1, "expected another address to connect")
}

// Several addresses together get three quarters. The rest is for an address that somebody signed in
// from, and that one is held to its share too.
@(test)
testStrangersLeaveRoomForMembers :: proc(t: ^testing.T) {
	h: PlacesTest
	placesTestInit(t, &h)
	defer placesTestDeinit(&h)
	h.places.memberAddresses[registrationAddressFromIPv4({127, 0, 0, 9})] = time.tick_now()

	groups: [4]PlacesTestPeers
	for &group, index in groups {
		group = placesTestConnect(&h, 2 + index, PLACES)
	}
	defer for group in groups {
		ENet.host_destroy(group.host)
	}
	all := [?]^PlacesTestPeers{&groups[0], &groups[1], &groups[2], &groups[3]}
	placesTestRun(
		&h,
		PLACES_WAIT,
		all[:],
		proc(h: ^PlacesTest, groups: []^PlacesTestPeers) -> bool {
			return placesTestTaken(h) == PLACES * 3 / 4
		},
	)
	placesTestRun(&h, PLACES_LOOK, all[:])
	assert(
		placesTestTaken(&h) == PLACES * 3 / 4,
		fmt.tprintf("expected three quarters taken, got %d", placesTestTaken(&h)),
	)
	stranger := placesTestConnect(&h, 8, 1)
	defer ENet.host_destroy(stranger.host)
	members := placesTestConnect(&h, 9, 4)
	defer ENet.host_destroy(members.host)
	placesTestRun(
		&h,
		PLACES_WAIT,
		{&stranger, &members},
		proc(h: ^PlacesTest, groups: []^PlacesTestPeers) -> bool {return groups[1].connected == 4},
	)
	assert(
		stranger.connected == 0 && members.connected == 4,
		fmt.tprintf("expected 0 and 4, got %d and %d", stranger.connected, members.connected),
	)
}

// On a server that is almost full, a share is one of what the members leave free.
@(test)
testSharesAreOfThePlacesWithoutAMember :: proc(t: ^testing.T) {
	h: PlacesTest
	placesTestInit(t, &h)
	defer placesTestDeinit(&h)
	h.signInAfter = time.Millisecond
	members := placesTestConnect(&h, 2, 20)
	defer ENet.host_destroy(members.host)
	more := placesTestConnect(&h, 3, 30)
	defer ENet.host_destroy(more.host)
	placesTestRun(
		&h,
		PLACES_WAIT,
		{&members, &more},
		proc(h: ^PlacesTest, groups: []^PlacesTestPeers) -> bool {return h.signedIn == 50},
	)
	assert(placesTestTaken(&h) == 50 && h.signedIn == 50, "expected 50 members")

	h.signInAfter = 0
	flood := placesTestConnect(&h, 4, PLACES)
	defer ENet.host_destroy(flood.host)
	placesTestRun(
		&h,
		PLACES_WAIT,
		{&members, &more, &flood},
		proc(h: ^PlacesTest, groups: []^PlacesTestPeers) -> bool {return groups[2].connected == 7},
	)
	placesTestRun(&h, PLACES_LOOK, {&members, &more, &flood})
	assert(
		flood.connected == 7,
		fmt.tprintf("expected 7 of the 14 places left, got %d", flood.connected),
	)
}

// A restart: everybody comes back in the same moment, from one address. Those who are too many wait
// in line and need no new attempt: ENet asks four times within the 5 s that the client gives one,
// the last time after 3.5 s. It would ask again after 7.5 s, so in before that is in by the fourth.
@(test)
testAFullServerBehindOneAddressComesBackAtOnce :: proc(t: ^testing.T) {
	h: PlacesTest
	placesTestInit(t, &h)
	defer placesTestDeinit(&h)
	h.signInAfter = 100 * time.Millisecond
	members := placesTestConnect(&h, 2, PLACES)
	defer ENet.host_destroy(members.host)
	start := time.tick_now()
	placesTestRun(
		&h,
		7 * time.Second,
		{&members},
		proc(h: ^PlacesTest, groups: []^PlacesTestPeers) -> bool {
			return groups[0].connected == PLACES
		},
	)
	assert(
		members.connected == PLACES && members.ended == 0,
		fmt.tprintf(
			"expected all %d back by their fourth try, got %d after %v",
			PLACES, members.connected, time.tick_since(start),
		),
	)
}

// 100 turns a share off.
@(test)
testSharesCanBeTurnedOff :: proc(t: ^testing.T) {
	placesTestExpectNoLimit(t, 100, 100, isMember = false)
}

// The share of all together is also that of an address that somebody signed in from.
@(test)
testAShareTurnedOffIsOffForMembers :: proc(t: ^testing.T) {
	placesTestExpectNoLimit(t, DEFAULT_SIGN_IN_IP_PERCENT, 100, isMember = true)
}

@(private = "file")
placesTestExpectNoLimit :: proc(
	t: ^testing.T,
	addressPercent, totalPercent: int,
	isMember: bool,
) {
	h: PlacesTest
	placesTestInit(t, &h, addressPercent, totalPercent)
	defer placesTestDeinit(&h)
	if isMember {
		h.places.memberAddresses[registrationAddressFromIPv4({127, 0, 0, 2})] = time.tick_now()
	}
	flood := placesTestConnect(&h, 2, PLACES)
	defer ENet.host_destroy(flood.host)
	placesTestRun(
		&h,
		PLACES_WAIT,
		{&flood},
		proc(h: ^PlacesTest, groups: []^PlacesTestPeers) -> bool {
			return groups[0].connected == PLACES
		},
	)
	assert(flood.connected == PLACES, "expected every place taken without the limits")
}

// A CONNECT that is never finished takes a place like any other, and loses it after the grace.
@(test)
testUnfinishedConnectionsCountAndEnd :: proc(t: ^testing.T) {
	h: PlacesTest
	placesTestInit(t, &h)
	defer placesTestDeinit(&h)
	flood := placesTestConnect(&h, 2, PLACES) // and never serviced again
	defer ENet.host_destroy(flood.host)
	placesTestRun(
		&h,
		PLACES_WAIT,
		{},
		proc(h: ^PlacesTest, groups: []^PlacesTestPeers) -> bool {
			return placesTestTaken(h) == PLACES / 2
		},
	)
	placesTestRun(&h, 100 * time.Millisecond, {})
	assert(placesTestTaken(&h) == PLACES / 2, "expected half of the places taken")
	assert(PeerManager_getPeerCount(&h.peerManager) == 0, "expected no connection made")

	now := time.tick_now()
	NetworkPlaces_sweep(&h.state, now)
	NetworkPlaces_sweep(&h.state, time.tick_add(now, NETWORK_PLACE_GRACE - time.Millisecond))
	assert(placesTestTaken(&h) == PLACES / 2, "expected them to have their time")
	NetworkPlaces_sweep(
		&h.state,
		time.tick_add(now, NETWORK_PLACE_GRACE + NETWORK_PLACE_SWEEP_INTERVAL),
	)
	assert(placesTestTaken(&h) == 0, "expected their places free")
}

// A peer that was told to leave and does not go loses its place, and the router hears of it. A
// member is left to ENet, which still has something to deliver.
@(test)
testPeersThatDoNotLeaveLoseTheirPlace :: proc(t: ^testing.T) {
	h: PlacesTest
	placesTestInit(t, &h)
	defer placesTestDeinit(&h)
	peers := placesTestConnect(&h, 2, 3)
	defer ENet.host_destroy(peers.host)
	placesTestRun(
		&h,
		PLACES_WAIT,
		{&peers},
		proc(h: ^PlacesTest, groups: []^PlacesTestPeers) -> bool {
			return PeerManager_getPeerCount(&h.peerManager) == 3
		},
	)
	assert(PeerManager_getPeerCount(&h.peerManager) == 3, "expected three connections")
	placesTestSignIn(&h, 1)
	// The peers are not serviced any more, so none answers.
	networkLoop__disconnectPeer(&h.state, NetworkDisconnectPeer{peerId = 1})
	networkLoop__disconnectPeer(&h.state, NetworkDisconnectPeer{peerId = 2})
	now := time.tick_now()
	NetworkPlaces_sweep(&h.state, now)
	assert(PeerManager_getPeerCount(&h.peerManager) == 3, "expected all three still there")
	NetworkPlaces_sweep(&h.state, time.tick_add(now, NETWORK_PLACE_GRACE + time.Millisecond))

	_, member := PeerManager_getPeer(&h.peerManager, 1)
	_, stranger := PeerManager_getPeer(&h.peerManager, 2)
	_, silent := PeerManager_getPeer(&h.peerManager, 3)
	assert(member && !stranger && silent, "expected only the stranger gone")
	assert(placesTestTaken(&h) == 2, "expected one place free")
	msg, err := IPC_Client_poll(h.mainEndpoint)
	gone, isGone := msg.(NetworkPeerDisconnected)
	assert(err == nil && isGone && gone.peerId == 2, "expected the router to hear of it")
}

@(test)
testNetworkShareIsTaken :: proc(t: ^testing.T) {
	cases := [?]struct {
		held, free, percent: int,
		taken:               bool,
	} {
		{0, 64, 50, false},
		{31, 33, 50, false},
		{32, 32, 50, true},
		{47, 17, 75, false},
		{48, 16, 75, true},
		{0, 1, 50, false}, // the last place is not kept from somebody who has none
		{1, 1, 50, true},
		{63, 1, 100, false},
	}
	for c in cases {
		testing.expectf(
			t,
			networkShareIsTaken(c.held, c.free, c.percent) == c.taken,
			"expected %d held, %d free at %d%% to be %v",
			c.held,
			c.free,
			c.percent,
			c.taken,
		)
	}
}

// Only a datagram that names no peer asks for a place; everything else is passed on unread.
@(test)
testNetworkDatagramIsConnect :: proc(t: ^testing.T) {
	testing.expect(t, networkDatagramIsConnect({0x8f, 0xff, 0, 0}), "expected a CONNECT")
	testing.expect(t, networkDatagramIsConnect({0x0f, 0xff}), "expected one without a time")
	testing.expect(t, !networkDatagramIsConnect({0x80, 0x3f, 0, 0}), "expected peer 63's")
	testing.expect(t, !networkDatagramIsConnect({0xb0, 0x00}), "expected peer 0's")
	testing.expect(t, !networkDatagramIsConnect({0x8f}), "expected half a header to be passed on")
	testing.expect(t, !networkDatagramIsConnect({}), "expected an empty one to be passed on")
}

@(test)
testMemberAddressesAreBounded :: proc(t: ^testing.T) {
	h: PlacesTest
	placesTestInit(t, &h)
	defer placesTestDeinit(&h)
	start := time.tick_now()
	peer := &h.host.peers[0]
	for index in 0 ..= NETWORK_MEMBER_ADDRESSES_MAX {
		peer.address.host = u32(index + 1)
		NetworkPlaces_signedIn(
			&h.places,
			peer,
			time.tick_add(start, time.Duration(index) * time.Second),
		)
	}
	first := registrationAddressFromENet({host = 1})
	second := registrationAddressFromENet({host = 2})
	assert(len(h.places.memberAddresses) == NETWORK_MEMBER_ADDRESSES_MAX, "expected the bound")
	assert(
		first not_in h.places.memberAddresses && second in h.places.memberAddresses,
		"expected the one that signed in longest ago forgotten",
	)
}
