package server

import "../common"

// The video data plane (protocol 36, docs/plan/2026-11-29-video-and-screen-sharing.md 2.1 and
// 5.2). The network thread owns one VideoRelay. For now (V-A) it only holds each peer's video
// crypto halves, which the router hands over once at auth success (NetworkVideoSessionOpen),
// so they never stay in the router. It forwards nothing yet: channel 3 datagrams still reach the
// router, which drops them. V-B adds routes, subscriptions, buckets and forwarding here.
//
// Only the network thread touches it, so it has no mutex. Peers are heap allocated one by one,
// so a map rehash never copies key material, and each one is wiped before it is freed.

VideoRelayPeer :: struct {
	userId:    int,
	sessionID: common.SessionID,
	// The only live copy of this peer's video send state: the router's copy was zeroed by
	// TransportState_takeVideoState and the IPC message's copy is wiped when it is freed. A
	// second copy in use would reuse video nonces.
	send:      common.ChannelSendState,
	receive:   common.VideoReceiveState,
}

VideoRelay :: struct {
	peers: map[u32]^VideoRelayPeer,
}

VideoRelay_init :: proc(relay: ^VideoRelay) {
	relay^ = VideoRelay {
		peers = make(map[u32]^VideoRelayPeer),
	}
}

VideoRelay_deinit :: proc(relay: ^VideoRelay) {
	VideoRelay_reset(relay)
	delete(relay.peers)
	relay.peers = nil
}

@(private = "file")
VideoRelay__freePeer :: proc(peer: ^VideoRelayPeer) {
	common.ChannelSendState_wipe(&peer.send)
	common.VideoReceiveState_wipe(&peer.receive)
	free(peer)
}

// Forgets every peer and wipes every key. Used when the network service restarts
// (NetworkVoiceReset).
VideoRelay_reset :: proc(relay: ^VideoRelay) {
	for _, peer in relay.peers {
		VideoRelay__freePeer(peer)
	}
	clear(&relay.peers)
}

// Takes over the video halves in msg and wipes them there, so the relay's copy is the only one.
// A second open for the same peer replaces the first, wiping its keys.
VideoRelay_openSession :: proc(relay: ^VideoRelay, msg: ^NetworkVideoSessionOpen) {
	VideoRelay_removePeer(relay, msg.peerId)

	peer := new(VideoRelayPeer)
	peer.userId = msg.userId
	peer.sessionID = msg.sessionID
	peer.send = msg.send
	peer.receive = msg.receive
	common.ChannelSendState_wipe(&msg.send)
	common.VideoReceiveState_wipe(&msg.receive)
	relay.peers[msg.peerId] = peer
}

// Forgets peerId at once, wiping its keys. Called on disconnect, before the router hears of it.
VideoRelay_removePeer :: proc(relay: ^VideoRelay, peerId: u32) {
	peer, ok := relay.peers[peerId]
	if !ok {
		return
	}
	delete_key(&relay.peers, peerId)
	VideoRelay__freePeer(peer)
}

VideoRelay_hasPeer :: proc(relay: ^VideoRelay, peerId: u32) -> bool {
	return peerId in relay.peers
}
