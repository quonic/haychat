package enetdatagram

// Sends voice and video datagrams: unreliable and unsequenced, so that a late one still reaches
// the receiver's buffers and ENet neither repeats nor reorders anything.
//
// ENet drops packets like these of its own accord (#335). Every acknowledgement of a reliable
// packet tells it a round trip time. One above the lowest of the last five seconds plus twice
// its variance lowers peer.packetThrottle by 2 of 32, and that share of the unreliable packets
// is then thrown away when it is their turn, after peer_send said yes. ENet takes the rise for
// congestion, but a game on the same Wi-Fi or a busy computer causes it too, and a file on the
// same connection can bring the throttle down to 0, which silences voice.
//
// So send opens the throttle again for every datagram. That is enough, because ENet sends what
// is queued before it reads the next acknowledgement, in host_flush and in host_service.
// peer_throttle_configure would be the other way, and is not used for two reasons:
//   - The other side can set those values for this one (THROTTLE_CONFIGURE, and the client's
//     CONNECT), signed in or not. What it sets does not matter here.
//   - The throttle also narrows the window of reliable packets, which is all that chat and files
//     have against a link that is too slow. Without voice or video it stays as it is. While they
//     are sent the window is open too: a file next to a call on a link of about 0.35 Mbit/s or
//     less then loses the connection more often (simulated), but the call was no use there before.
//
// It is a package of its own so that only the client and the server link ENet, not everything
// that uses common.

import "vendor:ENet"

// Queues a copy of datagram for peer; the caller flushes. False when ENet refused it.
//
// drops, when given, goes up by one for a datagram that never left. With the throttle open two
// things still do that: a peer that announced a limit for its own incoming bandwidth, which ENet
// enforces once a second, and a connection that ended while the datagram was queued. ENet writes
// to it whenever it frees the packet, so drops must live as long as the peer's host. A datagram
// that the socket had no room for counts as sent: ENet does not tell them apart.
send :: proc(peer: ^ENet.Peer, channelID: u8, datagram: []u8, drops: ^u64 = nil) -> bool {
	if peer == nil || len(datagram) == 0 {
		return false
	}
	packet := ENet.packet_create(raw_data(datagram), uint(len(datagram)), {.UNSEQUENCED})
	if packet == nil {
		return false
	}
	if ENet.peer_send(peer, channelID, packet) != 0 {
		ENet.packet_destroy(packet)
		return false
	}
	packet.userData = drops
	packet.freeCallback = countUnsentPacket
	peer.packetThrottle = ENet.PEER_PACKET_THROTTLE_SCALE
	return true
}

@(private)
countUnsentPacket :: proc "c" (packet: ^ENet.Packet) {
	flags := transmute(ENet.PacketFlags)packet.flags
	drops := cast(^u64)packet.userData
	if drops != nil && .FLAG_SENT not_in flags {
		drops^ += 1
	}
}
