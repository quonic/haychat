package client

import "../common/enetdatagram"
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

// What enetdatagram.send counts for one ENet host: voice frames and video datagrams that ENet
// threw away. The queued packets point here, so it is on the heap, where it stays when the
// transport moves (a changed server list, settings.odin). Needs the lock.
ClientENetDrops :: struct {
	voice: u64,
	video: u64,
}

// Queues one sealed voice or video datagram and counts it. The caller flushes, then collects the
// drops. Needs the lock.
ClientServerTransport_queueDatagram :: proc(
	transport: ^ClientServerTransport,
	channelID: u8,
	datagram: []u8,
) -> bool {
	if !ClientServerTransport_hasLiveENetSession(transport) {
		return false
	}
	drops: ^u64
	if transport.enetDrops != nil {
		drops = &transport.enetDrops.voice
		if channelID == STARTUP_AUTH_CHANNEL_VIDEO {
			drops = &transport.enetDrops.video
		}
	}
	if !enetdatagram.send(transport.enetPeer, channelID, datagram, drops) {
		return false
	}
	ClientNetStats_countSent(&transport.netStats, channelID, len(datagram))
	return true
}

// Moves what ENet dropped into the voice and video counters. Needs the lock.
ClientServerTransport_collectENetDrops :: proc(transport: ^ClientServerTransport) {
	if transport.enetDrops == nil {
		return
	}
	transport.voiceStats.enetDropped += transport.enetDrops.voice
	transport.videoStats.enetDropped += transport.enetDrops.video
	transport.enetDrops^ = {}
}
