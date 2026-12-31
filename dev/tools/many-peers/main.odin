package many_peers

// many-peers: one computer with many connections to a server. dev/registration-proof.sh fills a
// server's places with them (#419), and lets a whole server come back after a restart.
//
//   odin run dev/tools/many-peers -- MODE SOURCE_IP COUNT SERVER_IP:PORT
//
// MODE is what each connection does:
//
//   silent     connects and says nothing
//   hello      sends its ClientHello and nothing after it
//   half-open  asks for the connection and never answers the server
//   member     signs in, with a key and a name of its own, and stays
//
// They all come from SOURCE_IP, an address of this machine (127.0.0.2 and on are). One that ends is
// made again: a member waits as HayChat's client does (1, 2, 4 and up to 30 s), the others do not.
// It prints "holding N" when the number of connections it has changes, for members only when all of
// them are signed in and when none is any more. half-open cannot know and prints "asking". It runs
// until it is killed, and exits 1 when it cannot go on and 2 on a usage error. Only for a throwaway
// server: member makes accounts on an Open one.

import "../../../common"
import "core:crypto/ecdh"
import "core:crypto/mlkem"
import "core:encoding/cbor"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strconv"
import "core:time"
import "vendor:ENet"

COUNT_MAX :: 1024
// The control channel and how many there are, as the client has them (client/transport.odin).
CONTROL_CHANNEL :: 1
CHANNEL_COUNT :: 6
IDLE_SLEEP :: time.Millisecond
HALF_OPEN_INTERVAL :: time.Second

// client/connection.odin's.
CONNECT_TIMEOUT :: 5 * time.Second
HANDSHAKE_TIMEOUT :: 10 * time.Second
RECONNECT_BASE_DELAY :: time.Second
RECONNECT_MAX_DELAY :: 30 * time.Second

Mode :: enum {
	Silent,
	Hello,
	HalfOpen,
	Member,
}

MODE_NAMES := [Mode]string {
	.Silent   = "silent",
	.Hello    = "hello",
	.HalfOpen = "half-open",
	.Member   = "member",
}

Phase :: enum {
	Waiting,
	Connecting,
	SigningIn,
	Holding,
}

Peer :: struct {
	host:        ^ENet.Host,
	enetPeer:    ^ENet.Peer,
	phase:       Phase,
	nextAttempt: time.Tick,
	deadline:    time.Tick,
	failures:    int,
	// member and hello
	nickname:    string,
	privateKey:  common.IdentityPrivateKeyBytes,
	publicKey:   common.IdentityPublicKeyBytes,
	hello:       common.ClientHello,
	ephemeral:   ecdh.Private_Key,
	kem:         mlkem.Decapsulation_Key,
	transport:   common.TransportState,
}

Crowd :: struct {
	mode:    Mode,
	source:  ENet.Address,
	server:  ENet.Address,
	peers:   []Peer,
	holding: int,
}

main :: proc() {
	crowd, count := parseArguments()
	if ENet.initialize() != 0 {
		fail("could not start ENet")
	}
	crowd.peers = make([]Peer, count)
	for &peer, index in crowd.peers {
		peer.nickname = fmt.aprintf("many-%d-%d", os.get_pid(), index)
		keyOK: bool
		peer.privateKey, peer.publicKey, keyOK = common.generateIdentityKeyPair()
		if !keyOK {
			fail("could not make a key")
		}
	}
	if crowd.mode == .HalfOpen {
		fmt.println("asking")
		for {
			askAndLeave(&crowd)
		}
	}
	for {
		moved := false
		for &peer in crowd.peers {
			moved |= servicePeer(&crowd, &peer, time.tick_now())
		}
		if !moved {
			time.sleep(IDLE_SLEEP)
		}
		free_all(context.temp_allocator)
	}
}

parseArguments :: proc() -> (crowd: Crowd, count: int) {
	if len(os.args) != 5 {
		usage()
	}
	modeOK := false
	for name, mode in MODE_NAMES {
		if name == os.args[1] {
			crowd.mode, modeOK = mode, true
		}
	}
	source, sourceOK := net.parse_ip4_address(os.args[2])
	countOK: bool
	count, countOK = strconv.parse_int(os.args[3], 10)
	server, serverOK := net.parse_endpoint(os.args[4])
	serverAddress, isIPv4 := server.address.(net.IP4_Address)
	if !modeOK ||
	   !sourceOK ||
	   !countOK ||
	   count < 1 ||
	   count > COUNT_MAX ||
	   !serverOK ||
	   !isIPv4 ||
	   server.port == 0 {
		usage()
	}
	// ENet's address is in network byte order, as net's bytes are.
	crowd.source = {
		host = transmute(u32)source,
	}
	crowd.server = {
		host = transmute(u32)serverAddress,
		port = u16(server.port),
	}
	return crowd, count
}

// Asks for every connection and goes away before the server answers.
askAndLeave :: proc(crowd: ^Crowd) {
	for &peer in crowd.peers {
		startConnect(crowd, &peer)
		ENet.host_flush(peer.host)
		ENet.host_destroy(peer.host)
		peer.host = nil
	}
	time.sleep(HALF_OPEN_INTERVAL)
}

startConnect :: proc(crowd: ^Crowd, peer: ^Peer) {
	source := crowd.source
	peer.host = ENet.host_create(&source, 1, CHANNEL_COUNT, 0, 0)
	if peer.host == nil {
		fail("could not open a port on the source address")
	}
	server := crowd.server
	peer.enetPeer = ENet.host_connect(peer.host, &server, CHANNEL_COUNT, 0)
	if peer.enetPeer == nil {
		fail("could not start a connection")
	}
}

// One step of one connection. False when it had nothing to do.
servicePeer :: proc(crowd: ^Crowd, peer: ^Peer, now: time.Tick) -> bool {
	if peer.phase == .Waiting {
		if time.tick_diff(peer.nextAttempt, now) < 0 {
			return false
		}
		startConnect(crowd, peer)
		peer.phase = .Connecting
		peer.deadline = time.tick_add(now, CONNECT_TIMEOUT)
		return true
	}
	event: ENet.Event
	if ENet.host_service(peer.host, &event, 0) <= 0 {
		if peer.phase != .Holding && time.tick_diff(peer.deadline, now) >= 0 {
			endConnection(crowd, peer, now)
			return true
		}
		return false
	}
	switch event.type {
	case .CONNECT:
		if crowd.mode != .Silent {
			sendHello(peer)
		}
		if crowd.mode == .Member {
			peer.phase = .SigningIn
			peer.deadline = time.tick_add(now, HANDSHAKE_TIMEOUT)
		} else {
			hold(crowd, peer)
		}
	case .RECEIVE:
		if peer.phase == .SigningIn {
			signIn(crowd, peer, event.packet.data[:event.packet.dataLength])
		}
		ENet.packet_destroy(event.packet)
	case .DISCONNECT:
		endConnection(crowd, peer, now)
	case .NONE:
	}
	return true
}

hold :: proc(crowd: ^Crowd, peer: ^Peer) {
	peer.phase = .Holding
	peer.failures = 0
	crowd.holding += 1
	report(crowd)
}

endConnection :: proc(crowd: ^Crowd, peer: ^Peer, now: time.Tick) {
	held := peer.phase == .Holding
	ENet.host_destroy(peer.host)
	peer.host = nil
	common.TransportState_deinit(&peer.transport)
	peer.phase = .Waiting
	peer.nextAttempt = now
	if crowd.mode == .Member {
		delay := min(RECONNECT_BASE_DELAY << uint(min(peer.failures, 5)), RECONNECT_MAX_DELAY)
		peer.nextAttempt = time.tick_add(now, delay)
		peer.failures += 1
	}
	if held {
		crowd.holding -= 1
		report(crowd)
	}
}

report :: proc(crowd: ^Crowd) {
	if crowd.mode != .Member || crowd.holding == 0 || crowd.holding == len(crowd.peers) {
		fmt.printfln("holding %d", crowd.holding)
	}
}

sendHello :: proc(peer: ^Peer) {
	ephemeralOK, kemOK: bool
	peer.hello.version = common.protocolVersion
	peer.ephemeral, peer.hello.clientEphemeralPublicKey, ephemeralOK =
		common.generateKeyExchangeKeyPair()
	peer.hello.clientKemPublicKey, kemOK = common.generateTransportKemKeyPair(&peer.kem)
	if !ephemeralOK || !kemOK {
		fail("could not make a connection's keys")
	}
	send(peer, .ClientHello, peer.hello)
}

send :: proc(peer: ^Peer, messageType: common.MessageType, payload: any) {
	bytes, ok := common.buildPacketBytes(messageType, payload)
	if !ok {
		fail("could not write a packet")
	}
	defer delete(bytes)
	packet := ENet.packet_create(raw_data(bytes), len(bytes), {.RELIABLE})
	if ENet.peer_send(peer.enetPeer, CONTROL_CHANNEL, packet) != 0 {
		ENet.packet_destroy(packet) // the connection is going; its end comes as an event
	}
}

// A member's part of the sign-in: the answer to ServerHello, then ServerAuthSuccess.
signIn :: proc(crowd: ^Crowd, peer: ^Peer, bytes: []u8) {
	packet: common.Packet
	if cbor.unmarshal(bytes, &packet) != nil {
		fail("the server sent a packet that cannot be read")
	}
	defer delete(packet.payload)
	#partial switch packet.messageType {
	case .ServerHello:
		serverHello: common.ServerHello
		if cbor.unmarshal(packet.payload, &serverHello) != nil {
			fail("the server's hello cannot be read")
		}
		verified, verifiedOK := common.verifyServerHello(peer.hello, serverHello)
		if !verifiedOK {
			fail("the server's hello is not signed")
		}
		request, keys, requestOK := common.answerServerHello(
			verified,
			&peer.ephemeral,
			&peer.kem,
			peer.privateKey,
			common.ClientIdentityPayload {
				nickname = peer.nickname,
				clientDeviceKey = common.DevicePublicKeyBytes(peer.publicKey),
				claims = {accountKey = peer.publicKey},
			},
		)
		if !requestOK {
			fail("could not seal who signs in")
		}
		peer.transport = common.TransportState_init(.Client)
		common.TransportState_activate(&peer.transport, serverHello.sessionID, keys, .Trusted)
		common.DirectionalTransportKeys_wipe(&keys)
		send(peer, .ClientAuthRequest, request)
	case .EncryptedPacket:
		inner, openOK := common.openPacketForSession(&peer.transport, packet)
		if !openOK {
			fail("the server's answer cannot be opened")
		}
		defer delete(inner.payload)
		if inner.messageType == .ServerAuthSuccess {
			hold(crowd, peer)
			return
		}
		fmt.printfln("%s got %v instead of an account", peer.nickname, inner.messageType)
	case:
		// Refused; the server disconnects.
		fmt.printfln("%s got %v", peer.nickname, packet.messageType)
	}
}

usage :: proc() -> ! {
	fmt.eprintln(
		"usage: many-peers silent|hello|half-open|member SOURCE_IP COUNT SERVER_IP:PORT",
	)
	os.exit(2)
}

fail :: proc(reason: string) -> ! {
	fmt.eprintfln("many-peers: %s", reason)
	os.exit(1)
}
