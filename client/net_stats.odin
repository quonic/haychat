package client

import ENet "vendor:ENet"

// What one session sent and received per ENet channel (#244: the harness's net-stats, so live
// measurements can count bytes). Sizes are the payloads handed to ENet and taken from it: no
// ENet, UDP or IP headers, no acknowledgements or resends. Every send and receive site counts
// with the network worker lock held, as it is for the transport anyway; the counters start
// over at every connection attempt (ClientServerTransport_clearSessionRuntimeState).
ClientNetChannelCounters :: struct {
	sentPackets:     u64,
	sentBytes:       u64,
	receivedPackets: u64,
	receivedBytes:   u64,
}

ClientNetStats :: struct {
	channels: [STARTUP_AUTH_CHANNEL_COUNT]ClientNetChannelCounters,
}

ClientNetStats_countSent :: proc(stats: ^ClientNetStats, channelID: u8, bytes: int) {
	if int(channelID) >= len(stats.channels) {
		return
	}
	stats.channels[channelID].sentPackets += 1
	stats.channels[channelID].sentBytes += u64(bytes)
}

ClientNetStats_countReceived :: proc(stats: ^ClientNetStats, event: ^ENet.Event) {
	if event.packet == nil || int(event.channelID) >= len(stats.channels) {
		return
	}
	stats.channels[event.channelID].receivedPackets += 1
	stats.channels[event.channelID].receivedBytes += u64(event.packet.dataLength)
}

// Sends one reliable packet on the session's peer and counts it. Needs the lock.
ClientServerTransport_sendReliable :: proc(
	transport: ^ClientServerTransport,
	channelID: u8,
	packetBytes: []u8,
) -> bool {
	if !ClientServerTransport_sendENetPacket(
		transport.enetHost,
		transport.enetPeer,
		channelID,
		packetBytes,
	) {
		return false
	}
	ClientNetStats_countSent(&transport.netStats, channelID, len(packetBytes))
	return true
}
