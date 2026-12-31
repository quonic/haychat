package server

import "base:runtime"
import "core:fmt"
import "core:time"
import "vendor:ENet"

// Who may take a place at the ENet host (#419). The host has a fixed number of places
// (NETWORK_PEERS_PER_CAPACITY_UNIT), and a peer has one from its first datagram on, long before
// anybody knows who it is. So one computer without an account could take them all and say nothing.
//
// - A peer that is not signed in shares what the members leave free: its address may hold
//   HAYCHAT_SIGN_IN_IP_PERCENT of the places without a member, and all such peers together
//   HAYCHAT_SIGN_IN_PERCENT. The rest is for the addresses that somebody signed in from since the
//   service started, so members get back in while strangers fill their share.
// - What counts is the place and not what the peer does with it: a connection that is still being
//   made, one that says nothing, a sign-up form, and a peer that was told to leave and is not gone.
// - Past a limit the peer's CONNECT is left unanswered, as ENet does when no place is free. To say
//   why would take a place. ENet's client asks again after 0.5, 1.5 and 3.5 s, so when a whole
//   server comes back at once, those who are too many wait in line. While a sign-in takes less than
//   about half a second none of them needs a new attempt.
// - A peer that does not finish connecting, or was told to leave before it signed in, loses its
//   place after NETWORK_PLACE_GRACE. ENet waits for the peer in both cases, and how long is for the
//   peer to say: it can claim a round trip of half a minute.
//
// How long a peer may take to sign in is the router's to say (MainRouterState_expireSignIns): only
// it knows a sign-up form from a silent peer.

// The client gives up a connection that is not made after 5 s (CONNECT_TIMEOUT).
NETWORK_PLACE_GRACE :: 5 * time.Second
NETWORK_PLACE_SWEEP_INTERVAL :: time.Second

// The most member addresses that are remembered, as for the other limits by address; the one that
// signed in longest ago is forgotten first.
NETWORK_MEMBER_ADDRESSES_MAX :: 4096

// What the server knows about one place of the host. It is about the connection with connectID; for
// any other the place is new.
NetworkPlace :: struct {
	connectID:    u32,
	signedIn:     bool,
	halfOpenFrom: time.Tick, // zero, or since when the sweep has seen it unfinished
	leavingFrom:  time.Tick, // zero, or when the router told it to leave
}

NetworkPlaces :: struct {
	host:            ^ENet.Host,
	places:          []NetworkPlace, // one for each of host.peers
	// Shares in percent; 100 turns one off (loadSignInLimitConfig).
	addressPercent:  int,
	totalPercent:    int,
	// The addresses that somebody signed in from, and when last.
	memberAddresses: map[RegistrationAddress]time.Tick,
	addressRefusals: LogRepeats,
	totalRefusals:   LogRepeats,
	sweptAt:         time.Tick,
	ctx:             runtime.Context, // for the callback, which ENet calls without one
}

NetworkPlaceRefusal :: enum u8 {
	None,
	Address, // too many from this address are not signed in
	Total, // too many are not signed in, and nobody signed in from this address yet
}

// ENet's callback gets nothing but the host. One network loop runs on a thread.
@(private = "file", thread_local)
networkPlacesOfThread: ^NetworkPlaces

// places must stay where it is until NetworkPlaces_deinit.
NetworkPlaces_init :: proc(
	places: ^NetworkPlaces,
	host: ^ENet.Host,
	addressPercent: int,
	totalPercent: int,
) {
	places^ = NetworkPlaces {
		host           = host,
		places         = make([]NetworkPlace, int(host.peerCount)),
		addressPercent = addressPercent,
		totalPercent   = totalPercent,
		ctx            = context,
	}
	networkPlacesOfThread = places
	host.intercept = networkPlaces__intercept
}

NetworkPlaces_deinit :: proc(places: ^NetworkPlaces) {
	if places.host != nil {
		places.host.intercept = nil
	}
	if networkPlacesOfThread == places {
		networkPlacesOfThread = nil
	}
	delete(places.places)
	delete(places.memberAddresses)
	places^ = {}
}

// The record of peer's place, new when it was another connection's.
@(private = "file")
NetworkPlaces_of :: proc(places: ^NetworkPlaces, peer: ^ENet.Peer) -> ^NetworkPlace {
	place := &places.places[int(peer.incomingPeerID)]
	if place.connectID != peer.connectID {
		place^ = NetworkPlace {
			connectID = peer.connectID,
		}
	}
	return place
}

// The router signed the peer in: its place is a member's, and so is its address from now on.
NetworkPlaces_signedIn :: proc(places: ^NetworkPlaces, peer: ^ENet.Peer, now: time.Tick) {
	NetworkPlaces_of(places, peer).signedIn = true
	address := registrationAddressFromENet(peer.address)
	if address not_in places.memberAddresses &&
	   len(places.memberAddresses) >= NETWORK_MEMBER_ADDRESSES_MAX {
		oldest: RegistrationAddress
		oldestAt: time.Tick
		for candidate, at in places.memberAddresses {
			if oldestAt == {} || time.tick_diff(at, oldestAt) > 0 {
				oldest, oldestAt = candidate, at
			}
		}
		delete_key(&places.memberAddresses, oldest)
	}
	places.memberAddresses[address] = now
}

// The router told the peer to leave. A member keeps the time ENet gives it, for what is still on
// its way to them.
NetworkPlaces_leaving :: proc(places: ^NetworkPlaces, peer: ^ENet.Peer, now: time.Tick) {
	place := NetworkPlaces_of(places, peer)
	if place.leavingFrom == {} {
		place.leavingFrom = now
	}
}

// The connection ended and its place is free.
NetworkPlaces_freed :: proc(places: ^NetworkPlaces, peer: ^ENet.Peer) {
	places.places[int(peer.incomingPeerID)] = {}
}

// The place at index is taken by somebody who is not signed in.
@(private = "file")
NetworkPlaces_isStranger :: proc(places: ^NetworkPlaces, index: int) -> bool {
	place := places.places[index]
	return !place.signedIn || place.connectID != places.host.peers[index].connectID
}

// Whether percent of the places that no member has is taken: held of them, with free ones left.
networkShareIsTaken :: proc(held, free, percent: int) -> bool {
	return percent < 100 && held * (100 - percent) >= free * percent
}

// Whether a new connection from address may take a place. It looks at every place once, as ENet
// does for every CONNECT.
NetworkPlaces_refusal :: proc(
	places: ^NetworkPlaces,
	address: RegistrationAddress,
) -> NetworkPlaceRefusal {
	free, strangers, fromAddress := 0, 0, 0
	for index in 0 ..< len(places.places) {
		peer := &places.host.peers[index]
		if peer.state == .DISCONNECTED {
			free += 1
		} else if NetworkPlaces_isStranger(places, index) {
			strangers += 1
			if registrationAddressFromENet(peer.address) == address {
				fromAddress += 1
			}
		}
	}
	if free == 0 {
		return .None // ENet has no place to give, and leaves the CONNECT unanswered itself
	}
	addressPercent := places.addressPercent
	isMember := address in places.memberAddresses
	if isMember {
		// Many members may share one address, and come back together.
		addressPercent = max(addressPercent, places.totalPercent)
	}
	if networkShareIsTaken(fromAddress, free, addressPercent) {
		return .Address
	}
	if !isMember && networkShareIsTaken(strangers, free, places.totalPercent) {
		return .Total
	}
	return .None
}

// Whether a datagram asks for a new connection: such a one names no peer yet.
networkDatagramIsConnect :: proc "contextless" (datagram: []u8) -> bool {
	if len(datagram) < 2 {
		return false
	}
	// ENetProtocolHeader.peerID, big-endian: two flags, two bits of the session, twelve bits of
	// the peer.
	peerID := u16(datagram[0]) << 8 | u16(datagram[1])
	return peerID & 0x0fff == ENet.PROTOCOL_MAXIMUM_PEER_ID
}

// ENet asks for each datagram before it reads it: 1 leaves it unread. ENet would give a place away
// before anybody else is asked.
@(private = "file")
networkPlaces__intercept :: proc "c" (host: ^ENet.Host, event: ^ENet.Event) -> i32 {
	places := networkPlacesOfThread
	if places == nil ||
	   places.host != host ||
	   !networkDatagramIsConnect(host.receivedData[:host.receivedDataLength]) {
		return 0
	}
	context = places.ctx
	address := registrationAddressFromENet(host.receivedAddress)
	refusal := NetworkPlaces_refusal(places, address)
	if refusal == .None {
		return 0
	}
	NetworkPlaces_logRefusal(places, address, refusal, time.tick_now())
	return 1
}

// Nobody else says why: the client only sees that the server does not answer. A minute has one line
// for each reason, however many are refused.
@(private = "file")
NetworkPlaces_logRefusal :: proc(
	places: ^NetworkPlaces,
	address: RegistrationAddress,
	refusal: NetworkPlaceRefusal,
	now: time.Tick,
) {
	repeats := refusal == .Address ? &places.addressRefusals : &places.totalRefusals
	leftOut, write := LogRepeats_next(repeats, now)
	if !write {
		return
	}
	buffer: [64]u8
	logAfterRepeats(
		leftOut,
		"[Network] Left a connection from %s unanswered: too many connections %s are not signed in",
		registrationAddressText(address, buffer[:]),
		refusal == .Address ? "from this address" : "in all",
	)
}

// Frees the places of peers that take too long to connect or to leave. Once a second at most.
NetworkPlaces_sweep :: proc(state: ^NetworkLoopState, now: time.Tick) {
	places := state.places
	if places == nil {
		return
	}
	if places.sweptAt != {} &&
	   time.tick_diff(places.sweptAt, now) < NETWORK_PLACE_SWEEP_INTERVAL {
		return
	}
	places.sweptAt = now
	for index in 0 ..< len(places.places) {
		peer := &places.host.peers[index]
		if peer.state == .DISCONNECTED {
			places.places[index] = {}
			continue
		}
		place := NetworkPlaces_of(places, peer)
		if peer.state == .ACKNOWLEDGING_CONNECT {
			// Nobody has heard of this peer yet.
			if place.halfOpenFrom == {} {
				place.halfOpenFrom = now
			} else if time.tick_diff(place.halfOpenFrom, now) >= NETWORK_PLACE_GRACE {
				ENet.peer_reset(peer)
				places.places[index] = {}
			}
			continue
		}
		if place.signedIn ||
		   place.leavingFrom == {} ||
		   time.tick_diff(place.leavingFrom, now) < NETWORK_PLACE_GRACE {
			continue
		}
		// A reset is silent, so what ENet's event would do is done here.
		handlePeerDisconnect(
			state.peerManager,
			peer,
			state.ipcEndpoint,
			state.voiceRelay,
			state.videoRelay,
		)
		ENet.peer_reset(peer)
		places.places[index] = {}
	}
}
