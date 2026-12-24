package udp_tap

// udp-tap: passes a client's datagrams on to a server and back, and writes down every byte, as
// somebody on the network between them would see it. dev/sign-in-proof.sh searches the recording
// for what a sign-in must not show (#290).
//
//   odin run dev/tools/udp-tap -- SERVER_IP:PORT CAPTURE
//
// It listens on a free port of 127.0.0.1 and prints one line, "listening 127.0.0.1:PORT". What
// the clients send goes to the file CAPTURE.to-server and what the server answers to
// CAPTURE.to-client: the datagrams' contents one after the other, nothing between them, each
// written before it is passed on. Every client address gets a socket of its own towards the
// server, so a client that connects again looks like a new one there too. It runs until it is
// killed, and exits 1 when a socket or file fails and 2 on a usage error.

import "core:fmt"
import "core:net"
import "core:os"
import "core:time"

DATAGRAM_MAX_BYTES :: 65536
IDLE_SLEEP :: time.Millisecond

TapClient :: struct {
	address:  net.Endpoint,
	upstream: net.UDP_Socket,
}

Tap :: struct {
	server:   net.Endpoint,
	listener: net.UDP_Socket,
	clients:  [dynamic]TapClient,
	toServer: ^os.File,
	toClient: ^os.File,
}

main :: proc() {
	if len(os.args) != 3 {
		usage()
	}
	tap: Tap
	serverOK: bool
	tap.server, serverOK = net.parse_endpoint(os.args[1])
	if !serverOK || tap.server.port == 0 {
		usage()
	}
	tap.toServer = createCapture(os.args[2], "to-server")
	tap.toClient = createCapture(os.args[2], "to-client")

	listenErr: net.Network_Error
	tap.listener, listenErr = net.make_bound_udp_socket(net.IP4_Loopback, 0)
	if listenErr != nil {
		fail("could not open a port", listenErr)
	}
	address, addressErr := net.bound_endpoint(tap.listener)
	if addressErr != nil {
		fail("could not read the port", addressErr)
	}
	stopBlocking(tap.listener)
	fmt.printfln("listening 127.0.0.1:%d", address.port)

	buffer := make([]u8, DATAGRAM_MAX_BYTES)
	for {
		if !passOn(&tap, buffer) {
			time.sleep(IDLE_SLEEP)
		}
	}
}

// Passes on at most one datagram per socket. False when none was waiting.
passOn :: proc(tap: ^Tap, buffer: []u8) -> bool {
	moved := false
	if size, from, ok := receive(tap.listener, buffer); ok {
		moved = true
		record(tap.toServer, buffer[:size])
		send(clientFor(tap, from).upstream, buffer[:size], tap.server)
	}
	for client in tap.clients {
		if size, _, ok := receive(client.upstream, buffer); ok {
			moved = true
			record(tap.toClient, buffer[:size])
			send(tap.listener, buffer[:size], client.address)
		}
	}
	return moved
}

clientFor :: proc(tap: ^Tap, address: net.Endpoint) -> TapClient {
	for client in tap.clients {
		if client.address == address {
			return client
		}
	}
	upstream, err := net.make_unbound_udp_socket(.IP4)
	if err != nil {
		fail("could not open a socket towards the server", err)
	}
	stopBlocking(upstream)
	client := TapClient{address = address, upstream = upstream}
	append(&tap.clients, client)
	return client
}

// False when nothing is waiting. Any other error reads the same: a lost datagram is something
// ENet repairs, and a proof whose client gets nothing through fails by itself.
receive :: proc(socket: net.UDP_Socket, buffer: []u8) -> (size: int, from: net.Endpoint, ok: bool) {
	err: net.UDP_Recv_Error
	size, from, err = net.recv_udp(socket, buffer)
	return size, from, err == nil && size > 0
}

send :: proc(socket: net.UDP_Socket, datagram: []u8, to: net.Endpoint) {
	if _, err := net.send_udp(socket, datagram, to); err != nil {
		fmt.eprintfln("udp-tap: could not pass on a datagram: %v", err)
	}
}

// A recording with a hole proves nothing, so a failed write ends the tap.
record :: proc(file: ^os.File, datagram: []u8) {
	if written, err := os.write(file, datagram); err != nil || written != len(datagram) {
		fail("could not write the capture", err)
	}
}

createCapture :: proc(prefix, direction: string) -> ^os.File {
	path := fmt.aprintf("%s.%s", prefix, direction)
	defer delete(path)
	file, err := os.create(path)
	if err != nil {
		fail("could not create a capture file", err)
	}
	return file
}

stopBlocking :: proc(socket: net.UDP_Socket) {
	if err := net.set_blocking(socket, false); err != nil {
		fail("could not make a socket non-blocking", err)
	}
}

fail :: proc(message: string, reason: any) -> ! {
	fmt.eprintfln("udp-tap: %s: %v", message, reason)
	os.exit(1)
}

usage :: proc() -> ! {
	fmt.eprintln("usage: udp-tap SERVER_IP:PORT CAPTURE")
	os.exit(2)
}
