#+feature dynamic-literals
package client

import "../common"
import "core:bytes"
import "core:crypto/ecdh"
import "core:crypto/mlkem"
import "core:encoding/base64"
import "core:encoding/hex"
import "core:fmt"
import "core:testing"

// Protocol 56 (#290): the client says who it is only sealed, and only to a server whose key it
// checked. These tests read the packets that it hands to the network.

@(private = "file")
PRIVATE_SIGN_IN_NAME :: "Hedwig-Haymaker"

@(private = "file")
privateSignInTransport :: proc(
	config: ^Config,
	pinned := "",
	fingerprint := "",
) -> ClientServerTransport {
	config^ = testConfigWithServers(
		{
			Server {
				id = 5601,
				name = "Private",
				host = "localhost",
				port = 1,
				pinned_server_public_key = pinned,
				pinned_server_fingerprint = fingerprint,
			},
		},
	)
	delete(config.display_name)
	config.display_name = fmt.aprint(PRIVATE_SIGN_IN_NAME)
	transport, message, ok := ClientServerTransport_init(config.servers[0], config^)
	assert(ok, message)
	assert(transport.nickname == PRIVATE_SIGN_IN_NAME, "expected the name of the test")
	return transport
}

// Whether packet has the name or one of the two keys, as they are or written in hex or base64.
@(private = "file")
privateSignInFinds :: proc(packet: []u8, transport: ^ClientServerTransport) -> string {
	account, device := transport.clientIdentityPublicKey, transport.clientDeviceKey
	name := transport.nickname
	hidden := [?]struct {
		what:  string,
		bytes: []u8,
	} {
		{"the name", transmute([]u8)name},
		{"the identity key", account[:]},
		{"the device key", device[:]},
	}
	for entry in hidden {
		if bytes.contains(packet, entry.bytes) {
			return entry.what
		}
		if bytes.contains(packet, hex.encode(entry.bytes, context.temp_allocator)) {
			return fmt.tprintf("%s in hex", entry.what)
		}
		text, _ := base64.encode(entry.bytes, allocator = context.temp_allocator)
		if bytes.contains(packet, transmute([]u8)text) {
			return fmt.tprintf("%s in base64", entry.what)
		}
	}
	return ""
}

@(test)
testNoPacketOfTheSignInShowsWhoConnects :: proc(t: ^testing.T) {
	config: Config
	transport := privateSignInTransport(&config)
	defer Config_deinit(&config)
	defer ClientServerTransport_deinit(&transport)
	serverPrivateKey, serverPublicKey, identityOK := common.generateIdentityKeyPair()
	assert(identityOK, "expected a server identity key")

	hello, helloOK := ClientServerTransport_beginHandshake(&transport)
	defer delete(hello)
	assert(helloOK, "expected a ClientHello")
	// The search finds what is there: the hello's own key is.
	ephemeral := transport.clientEphemeralPublicKey
	assert(bytes.contains(hello, ephemeral[:]), "expected the hello's key to be found")
	found := privateSignInFinds(hello, &transport)
	testing.expectf(t, found == "", "expected ClientHello not to show %s", found)

	serverHello, handshake := buildServerHelloPacketBytes(
		&transport,
		serverPrivateKey,
		serverPublicKey,
	)
	defer common.ServerHandshake_wipe(&handshake)
	defer delete(serverHello)
	result, ok := ClientServerTransport_handleIncomingPacket(&transport, serverHello)
	defer delete(result.responsePacketBytes)
	assert(ok && result.hasResponse, "expected a ClientAuthRequest")
	found = privateSignInFinds(result.responsePacketBytes, &transport)
	testing.expectf(t, found == "", "expected ClientAuthRequest not to show %s", found)

	// One hello, one identity: another ServerHello after it ends the attempt without an answer.
	again, repeated := ClientServerTransport_handleIncomingPacket(&transport, serverHello)
	testing.expect(
		t,
		!repeated && !again.hasResponse && transport.transport.phase == .Failed,
		"expected a second ServerHello refused",
	)
}

// A server that is not the pinned one, and anybody who changes the pinned one's answer on the way,
// is told nothing: the client stops before it seals anything.
@(test)
testOnlyThePinnedServerHearsWhoConnects :: proc(t: ^testing.T) {
	serverPrivateKey, serverPublicKey, identityOK := common.generateIdentityKeyPair()
	otherPrivateKey, otherPublicKey, otherOK := common.generateIdentityKeyPair()
	assert(identityOK && otherOK, "expected server identity keys")
	pinned := common.identityPublicKeyToHex(serverPublicKey)
	defer delete(pinned)
	fingerprint := common.fingerprintToHex(common.fingerprintIdentityPublicKey(serverPublicKey))
	defer delete(fingerprint)

	Case :: struct {
		what:     string,
		other:    bool,
		changed:  bool,
		accepted: bool,
		error:    string,
	}
	cases := [?]Case {
		{what = "the pinned server", accepted = true},
		{what = "another server", other = true, error = SERVER_KEY_CHANGED_MESSAGE},
		{
			what = "a changed answer of the pinned server",
			changed = true,
			error = "server hello signature verification failed",
		},
	}
	for entry in cases {
		config: Config
		transport := privateSignInTransport(&config, pinned, fingerprint)
		defer Config_deinit(&config)
		defer ClientServerTransport_deinit(&transport)
		hello, helloOK := ClientServerTransport_beginHandshake(&transport)
		delete(hello)
		assert(helloOK, "expected a ClientHello")
		answer, handshake := buildServerHelloPacketBytes(
			&transport,
			entry.other ? otherPrivateKey : serverPrivateKey,
			entry.other ? otherPublicKey : serverPublicKey,
		)
		defer common.ServerHandshake_wipe(&handshake)
		defer delete(answer)
		if entry.changed {
			// The last byte of the packet is the signature's.
			answer[len(answer) - 1] ~= 1
		}
		result, ok := ClientServerTransport_handleIncomingPacket(&transport, answer)
		defer delete(result.responsePacketBytes)
		testing.expectf(
			t,
			ok == entry.accepted &&
			result.hasResponse == entry.accepted &&
			transport.pendingKeysReady == entry.accepted &&
			transport.lastError == entry.error,
			"%s: expected accepted %v and the error %q, got %v, an answer %v and %q",
			entry.what,
			entry.accepted,
			entry.error,
			ok,
			result.hasResponse,
			transport.lastError,
		)
		// A refused server does not get a second attempt out of the same keys either.
		zeroKem: mlkem.Decapsulation_Key
		zeroEphemeral: ecdh.Private_Key
		ClientServerTransport_handleDisconnect(&transport)
		testing.expectf(
			t,
			transport.clientKemPrivateKey == zeroKem &&
			transport.clientEphemeralPrivateKey == zeroEphemeral,
			"%s: expected the attempt's private keys to be cleared",
			entry.what,
		)
	}
}
