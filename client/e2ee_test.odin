package client

import "../common"
import "core:crypto/mlkem"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// Client tests for the account encryption keys (e2ee-design.md 12.3): the key store file, the
// pins (first use, a changed identity key blocking, a new encryption key accepted, rollback and
// bad signatures refused), publishing once per session, batched fetches,
// verification, and the view models.

E2EE_TEST_SERVER :: 971
E2EE_TEST_SELF :: 1
E2EE_TEST_BOB :: 2
E2EE_TEST_CAROL :: 3

// What the stubbed bridges saw. Guarded by e2eeSendBridgeTestMutex.
@(private = "file")
e2eeTestPublished: [dynamic]common.DeviceKeyBundle
@(private = "file")
e2eeTestFetches: [dynamic][dynamic]int
@(private = "file")
e2eeTestDigestRequests: [dynamic][dynamic]int

@(private = "file")
e2eeTestPublishBridge :: proc(
	transport: ^ClientServerTransport,
	bundle: common.DeviceKeyBundle,
) -> bool {
	// Tests run in parallel and every Connected publishes: only this file's server is recorded,
	// and the others get what the real bridge gives a transport that is not connected.
	if transport.serverID != E2EE_TEST_SERVER {
		return false
	}
	append(&e2eeTestPublished, bundle)
	return true
}

@(private = "file")
e2eeTestFetchBridge :: proc(transport: ^ClientServerTransport, userIDs: []int) -> bool {
	if transport.serverID != E2EE_TEST_SERVER {
		return false
	}
	ids := make([dynamic]int, 0, len(userIDs))
	append(&ids, ..userIDs)
	append(&e2eeTestFetches, ids)
	return true
}

@(private = "file")
e2eeTestFetchDigestsBridge :: proc(transport: ^ClientServerTransport, userIDs: []int) -> bool {
	if transport.serverID != E2EE_TEST_SERVER {
		return false
	}
	ids := make([dynamic]int, 0, len(userIDs))
	append(&ids, ..userIDs)
	append(&e2eeTestDigestRequests, ids)
	return true
}

// Swaps the bridges in; call the returned cleanup (deferred) to restore them.
@(private = "file")
e2eeTestBridgesBegin :: proc() {
	sync.mutex_lock(&e2eeSendBridgeTestMutex)
	e2eePublishBridge = e2eeTestPublishBridge
	e2eeFetchBridge = e2eeTestFetchBridge
	e2eeFetchDigestsBridge = e2eeTestFetchDigestsBridge
}

@(private = "file")
e2eeTestBridgesEnd :: proc() {
	e2eeTestFetchesClear()
	delete(e2eeTestFetches)
	e2eeTestFetches = nil
	delete(e2eeTestDigestRequests)
	e2eeTestDigestRequests = nil
	delete(e2eeTestPublished)
	e2eeTestPublished = nil
	e2eePublishBridge = ClientServerTransport_publishEncryptionKey
	e2eeFetchBridge = ClientServerTransport_fetchUserKeys
	e2eeFetchDigestsBridge = ClientServerTransport_fetchUserKeyDigests
	sync.mutex_unlock(&e2eeSendBridgeTestMutex)
}

@(private = "file")
e2eeTestFetchesClear :: proc() {
	for ids in e2eeTestFetches {
		delete(ids)
	}
	clear(&e2eeTestFetches)
	for ids in e2eeTestDigestRequests {
		delete(ids)
	}
	clear(&e2eeTestDigestRequests)
}

E2EETestPeer :: struct {
	userID:     int,
	privateKey: common.IdentityPrivateKeyBytes,
	publicKey:  common.IdentityPublicKeyBytes,
}

@(private = "file")
e2eeTestPeer :: proc(userID: int) -> E2EETestPeer {
	privateKey, publicKey, ok := common.generateIdentityKeyPair()
	assert(ok, "expected a peer identity key")
	return E2EETestPeer{userID = userID, privateKey = privateKey, publicKey = publicKey}
}

// A signed version 2 bundle for peer with a fresh encryption key and ML-KEM key.
@(private = "file")
e2eeTestBundle :: proc(peer: E2EETestPeer, createdAt: u64 = 1_700_000_000) -> common.UserKeyBundle {
	keyPair, keyOK := common.generateEncryptionKeyPair()
	assert(keyOK, "expected an encryption key pair")
	defer common.EncryptionKeyPair_wipe(&keyPair)
	return e2eeTestBundleWith(peer, keyPair.publicKey, e2eeTestKEMSeed(), createdAt)
}

@(private = "file")
e2eeTestKEMSeed :: proc() -> common.KEMSeedBytes {
	seed, ok := common.generateKEMSeed()
	assert(ok, "expected an ML-KEM seed")
	return seed
}

// A signed version 2 bundle for peer with the given keys.
@(private = "file")
e2eeTestBundleWith :: proc(
	peer: E2EETestPeer,
	encryptionPublicKey: common.EncryptionPublicKeyBytes,
	kemSeed: common.KEMSeedBytes,
	createdAt: u64,
) -> common.UserKeyBundle {
	bundle, signErr := common.signEncryptionKeyBundleFromSeed(
		peer.privateKey,
		encryptionPublicKey,
		kemSeed,
		createdAt,
	)
	assert(signErr == .None, fmt.tprintf("expected the bundle to be signed, got %v", signErr))
	return common.UserKeyBundle {
		userId = peer.userID,
		identityPublicKey = bundle.identityPublicKey,
		encryptionPublicKey = bundle.encryptionPublicKey,
		createdAt = bundle.createdAt,
		signature = bundle.signature,
		kemAlgorithm = bundle.kemAlgorithm,
		kemPublicKey = bundle.kemPublicKey,
		bundleVersion = common.KEY_BUNDLE_VERSION_ACCOUNT,
	}
}

// bundle's keys as a client since protocol 50 (#86) publishes them: version 3, signed for the
// server with serverKey by the device with peer's private key. One that is not the account key has
// to name a list.
@(private = "file")
e2eeTestDeviceBundle :: proc(
	peer: E2EETestPeer,
	accountKey, serverKey: common.IdentityPublicKeyBytes,
	bundle: common.UserKeyBundle,
	createdAt: u64,
) -> common.UserKeyBundle {
	lists: common.DeviceListNames
	if peer.publicKey != accountKey {
		lists.count = 1
		lists.names[0][0] = 1
	}
	signed, err := common.signDeviceKeyBundle(
		peer.privateKey,
		accountKey,
		lists,
		serverKey,
		bundle.encryptionPublicKey,
		bundle.kemPublicKey,
		createdAt,
	)
	assert(err == .None, fmt.tprintf("expected the bundle to be signed, got %v", err))
	return common.UserKeyBundle_fromDeviceKeyBundle(signed, accountKey, bundle.userId)
}

// A version 1 pin (key store format 4: no ML-KEM digest) of bundle's keys.
@(private = "file")
e2eeTestV1Pin :: proc(bundle: common.UserKeyBundle, createdAt: u64) -> KeyPin {
	pin := testKeyPin(bundle)
	pin.bundles[0].createdAt = createdAt
	pin.bundles[0].kemAlgorithm = .None
	pin.bundles[0].kemDigest = {}
	return pin
}

// A connected state on E2EE_TEST_SERVER with a pinned server key, signed in as SELF, with bob
// and carol in the directory (bob and carol with bundles). The key store lives in memory.
@(private = "file")
e2eeTestState :: proc(bob, carol: E2EETestPeer) -> State {
	_, serverKey, _ := common.generateIdentityKeyPair()
	server := testDirectServer(E2EE_TEST_SERVER)
	serverHex := common.identityPublicKeyToHex(serverKey)
	defer delete(serverHex)
	fingerprintHex := common.fingerprintToHex(common.fingerprintIdentityPublicKey(serverKey))
	defer delete(fingerprintHex)
	server.pinned_server_public_key = serverHex
	server.pinned_server_fingerprint = fingerprintHex
	state := testUpdateStateForServer(server)
	testApplyConnectedAs(&state, E2EE_TEST_SERVER, E2EE_TEST_SELF, false)
	e2eeTestFetchesClear()
	testApplyUserList(
		&state,
		E2EE_TEST_SERVER,
		{id = E2EE_TEST_SELF, nickname = "self", isOnline = true},
		{
			id = E2EE_TEST_BOB,
			nickname = "bob",
			isOnline = true,
			identityPublicKey = bob.publicKey,
			encryptionKey = .Current,
		},
		{
			id = E2EE_TEST_CAROL,
			nickname = "carol",
			identityPublicKey = carol.publicKey,
			encryptionKey = .Current,
		},
	)
	return state
}

@(private = "file")
e2eeTestReceive :: proc(
	state: ^State,
	keys: []common.UserKeyBundle,
	missing: []int = nil,
	outdated: []int = nil,
) {
	event := ClientTransportRuntimeEvent {
		kind     = .UserKeysReceived,
		serverID = E2EE_TEST_SERVER,
	}
	append(&event.userKeys, ..keys)
	append(&event.missingUserIDs, ..missing)
	append(&event.outdatedUserIDs, ..outdated)
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

// ServerUserKeyDigests (protocol 43).
@(private = "file")
e2eeTestReceiveDigests :: proc(
	state: ^State,
	digests: []common.UserKeyDigest,
	missing: []int = nil,
	outdated: []int = nil,
) {
	event := ClientTransportRuntimeEvent {
		kind     = .UserKeyDigestsReceived,
		serverID = E2EE_TEST_SERVER,
	}
	append(&event.userKeyDigests, ..digests)
	append(&event.missingUserIDs, ..missing)
	append(&event.outdatedUserIDs, ..outdated)
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

// What a restart and the next sign-in leave: the pins without their ML-KEM keys, nothing heard
// from the server yet, and the digests asked for.
@(private = "file")
e2eeTestRestart :: proc(state: ^State) {
	e2ee := State_e2eeServer(state, E2EE_TEST_SERVER)
	for &pin in e2ee.store.pins {
		KeyPin_forgetKEMKeys(&pin)
	}
	ServerE2EEState_forgetUsers(e2ee)
	e2eeTestFetchesClear()
	testApplyConnectedAs(state, E2EE_TEST_SERVER, E2EE_TEST_SELF, false)
}

// Exactly one fetch went out, for userID alone.
@(private = "file")
e2eeTestFetchedOnly :: proc(userID: int) -> bool {
	return len(e2eeTestFetches) == 1 &&
		len(e2eeTestFetches[0]) == 1 &&
		e2eeTestFetches[0][0] == userID
}

@(private = "file")
e2eeTestInfo :: proc(state: ^State, userID: int) -> E2EEPeerKeyInfo {
	return State_e2eePeerKeyInfo(state, E2EE_TEST_SERVER, userID)
}

@(test)
testKeyStoreRoundTripsAndRefusesToOverwriteWhatItCannotRead :: proc(t: ^testing.T) {
	_ = t
	_, serverKey, _ := common.generateIdentityKeyPair()
	_, otherServerKey, _ := common.generateIdentityKeyPair()
	bob := e2eeTestPeer(E2EE_TEST_BOB)
	bundle := e2eeTestBundle(bob)

	store := KeyStore {
		loaded          = true,
		serverPublicKey = serverKey,
		writable        = true,
	}
	defer KeyStore_deinit(&store)
	KeyStore_setPin(&store, testKeyPin(bundle, verified = true))
	append(&store.directConversations, KeyStoreFileDirectConversation{E2EE_TEST_BOB, true})
	roomHead := common.RoomLogHead {
		version = 4,
	}
	for index in 0 ..< len(roomHead.hash) {
		roomHead.hash[index] = u8(index * 3 + 1)
	}
	assert(KeyStore_setRoomHead(&store, 7, roomHead), "expected a room head stored")
	data, ok := keyStoreEncode(store)
	assert(ok, "expected the store to encode")
	defer delete(data)
	assert(
		strings.contains(string(data), `"format": 6`) &&
		strings.contains(string(data), `"log_head_hash"`) &&
		strings.contains(string(data), `"users"`) &&
		strings.contains(string(data), `"rooms"`) &&
		strings.contains(string(data), `"room_chains"`) &&
		strings.contains(string(data), `"direct_conversations"`),
		fmt.tprintf("expected the format and every section, got %s", string(data)),
	)

	parsed := keyStoreParse(data, serverKey)
	defer KeyStore_deinit(&parsed)
	assert(parsed.writable, fmt.tprintf("expected a writable store, got %q", parsed.loadError))
	assert(
		len(parsed.pins) == 1 &&
		testKeyPinText(&parsed.pins[0]) == testKeyPinText(&store.pins[0]),
		fmt.tprintf("expected bob's pin to survive, got %v", parsed.pins),
	)
	assert(
		len(parsed.directConversations) == 1 && parsed.directConversations[0].encrypted,
		"expected the reserved sections to survive",
	)
	assert(
		KeyStore_roomHead(parsed, 7) == roomHead && KeyStore_roomHead(parsed, 8).version == 0,
		"expected room 7's head to survive (format 3)",
	)
	// Heads only move forward.
	older := roomHead
	older.version = 3
	assert(!KeyStore_setRoomHead(&parsed, 7, older), "expected an older head refused")
	assert(!KeyStore_setRoomHead(&parsed, 7, roomHead), "expected the same head to be no change")
	// A format 1 file (E1) loads as is and stays writable.
	formatOne, _ := strings.replace(
		string(data),
		`"format": 6`,
		`"format": 1`,
		1,
		context.temp_allocator,
	)
	olderStore := keyStoreParse(transmute([]u8)formatOne, serverKey)
	defer KeyStore_deinit(&olderStore)
	assert(
		olderStore.writable && KeyStore_conversationEncrypted(olderStore, E2EE_TEST_BOB),
		fmt.tprintf("expected a format 1 store to load writable, got %q", olderStore.loadError),
	)

	// A store for another server key, a newer format, bad JSON, and a damaged entry are all
	// used read-only and never written back.
	text := string(data)
	newer, _ := strings.replace(text, `"format": 6`, `"format": 7`, 1, context.temp_allocator)
	badRoom, _ := strings.replace(
		text,
		`"room_id": 7`,
		`"room_id": 0`,
		1,
		context.temp_allocator,
	)
	damaged, _ := strings.replace(
		text,
		`"user_id": 2`,
		`"user_id": -2`,
		1,
		context.temp_allocator,
	)
	Case :: struct {
		label:     string,
		data:      string,
		serverKey: common.IdentityPublicKeyBytes,
		pins:      int,
	}
	cases := [?]Case {
		{"another server's store", text, otherServerKey, 0},
		{"a newer format", newer, serverKey, 1},
		{"invalid JSON", "{not json", serverKey, 0},
		{"a damaged entry", damaged, serverKey, 0},
		{"a damaged room entry", badRoom, serverKey, 1},
	}
	for testCase in cases {
		readOnly := keyStoreParse(transmute([]u8)testCase.data, testCase.serverKey)
		defer KeyStore_deinit(&readOnly)
		assert(
			!readOnly.writable && len(readOnly.loadError) > 0,
			fmt.tprintf("expected %s to be read-only", testCase.label),
		)
		assert(
			len(readOnly.pins) == testCase.pins,
			fmt.tprintf("expected %d pins from %s, got %d", testCase.pins, testCase.label,
				len(readOnly.pins)),
		)
		readOnly.path = strings.clone("/nonexistent/never-written.json")
		saved, _ := KeyStore_save(&readOnly)
		assert(!saved, fmt.tprintf("expected %s never to be saved", testCase.label))
	}

	// Only a fingerprint names a file, so nothing outside the directory can be named.
	assert(keyStorePath("/keys", "../../etc/passwd") == "", "expected a bad fingerprint refused")
	assert(keyStorePath("", strings.repeat("a", 64, context.temp_allocator)) == "",
		"expected no path without a directory")
	path := keyStorePath("/keys", strings.repeat("ab", 32, context.temp_allocator))
	defer delete(path)
	separator := "\\" when ODIN_OS == .Windows else "/"
	fingerprint := strings.repeat("ab", 32, context.temp_allocator)
	assert(
		path == fmt.tprintf("/keys%s%s.json", separator, fingerprint),
		fmt.tprintf("expected the fingerprint's file, got %q", path),
	)
}

// The store on disk: a save writes a 0600 file atomically, a load reads it back, and a file the
// client cannot read is left exactly as it was.
@(test)
testKeyStoreFileIsWrittenAtomicallyAndNeverOverwrittenWhenUnreadable :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux {
		_ = t
		return
	}
	tempDir := configTestCreateTempDir("hc_client_key_store")
	defer configTestRemovePathIfExists(tempDir)
	dir := configTestJoinPath({tempDir, "keys"})
	fingerprint := strings.repeat("cd", 32, context.temp_allocator)
	_, serverKey, _ := common.generateIdentityKeyPair()
	bob := e2eeTestPeer(E2EE_TEST_BOB)

	store := keyStoreLoad(keyStorePath(dir, fingerprint), serverKey)
	defer KeyStore_deinit(&store)
	assert(store.writable && len(store.pins) == 0, "expected a missing file to be an empty store")
	KeyStore_setPin(&store, testKeyPin(e2eeTestBundle(bob)))
	saved, reason := KeyStore_save(&store)
	assert(saved, fmt.tprintf("expected the store saved, got %q", reason))
	info, statErr := os.stat(store.path, context.temp_allocator)
	assert(statErr == nil, "expected the key store file")
	assert(info.mode & os.perm(0o077) == {}, fmt.tprintf("expected 0600, got %v", info.mode))
	configTestExpectNoTemporaryFile(store.path)

	loaded := keyStoreLoad(keyStorePath(dir, fingerprint), serverKey)
	defer KeyStore_deinit(&loaded)
	assert(
		loaded.writable &&
		len(loaded.pins) == 1 &&
		loaded.pins[0].known.accountKey == bob.publicKey,
		"expected bob's pin back from the file",
	)

	// A damaged file is never overwritten, whatever happens to the pins in memory.
	damaged := "{\"format\": 1, \"users\": [ broken"
	assert(
		os.write_entire_file_from_bytes(store.path, transmute([]u8)damaged) == nil,
		"expected the damaged file written",
	)
	readOnly := keyStoreLoad(keyStorePath(dir, fingerprint), serverKey)
	defer KeyStore_deinit(&readOnly)
	KeyStore_setPin(&readOnly, KeyPin_init(E2EE_TEST_CAROL, bob.publicKey))
	refused, _ := KeyStore_save(&readOnly)
	after, _ := os.read_entire_file_from_path(store.path, context.temp_allocator)
	assert(!refused && string(after) == damaged, "expected the damaged file left as it was")
}

@(test)
testBundleVerdictsFollowTheTrustRules :: proc(t: ^testing.T) {
	_ = t
	e2eeTestBridgesBegin()
	defer e2eeTestBridgesEnd()
	bob := e2eeTestPeer(E2EE_TEST_BOB)
	mallory := e2eeTestPeer(E2EE_TEST_BOB)
	first := e2eeTestBundle(bob, 100)
	tampered := first
	tampered.createdAt += 1
	smallOrder := first
	smallOrder.encryptionPublicKey = {}
	noIdentity := first
	noIdentity.identityPublicKey = {}
	// Bundles that differ only in the ML-KEM key.
	sameX25519 :: proc(
		peer: E2EETestPeer,
		bundle: common.UserKeyBundle,
		at: u64,
	) -> common.UserKeyBundle {
		return e2eeTestBundleWith(peer, bundle.encryptionPublicKey, e2eeTestKEMSeed(), at)
	}
	otherKEMSame := sameX25519(bob, first, first.createdAt)
	otherKEMOlder := sameX25519(bob, first, 50)
	otherKEMNewer := sameX25519(bob, first, 200)
	// A version 1 bundle (signed by bob, no ML-KEM key) offered for a version 2 pin.
	downgrade := first
	{
		keyPair, keyOK := common.generateEncryptionKeyPair()
		assert(keyOK, "expected an encryption key pair")
		v1, v1OK := common.signEncryptionKeyBundleV1(bob.privateKey, keyPair.publicKey, 300)
		assert(v1OK, "expected a version 1 bundle")
		downgrade = common.UserKeyBundle {
			userId              = E2EE_TEST_BOB,
			identityPublicKey   = v1.identityPublicKey,
			encryptionPublicKey = v1.encryptionPublicKey,
			createdAt           = v1.createdAt,
			signature           = v1.signature,
		}
	}
	// Protocol 50 (#86): the same keys signed for the server by the account key as a device.
	state := e2eeTestState(bob, e2eeTestPeer(E2EE_TEST_CAROL))
	defer State_deinit(&state)
	store := &State_e2eeServer(&state, E2EE_TEST_SERVER).store
	serverKey := store.serverPublicKey
	device :: proc(
		peer: E2EETestPeer,
		serverKey: common.IdentityPublicKeyBytes,
		bundle: common.UserKeyBundle,
	) -> common.UserKeyBundle {
		return e2eeTestDeviceBundle(
			peer,
			bundle.identityPublicKey,
			serverKey,
			bundle,
			bundle.createdAt,
		)
	}
	deviceFirst := device(bob, serverKey, first)
	noVersion := first
	noVersion.bundleVersion = 0
	Pinned :: enum {
		Nothing,
		First, // The keys of first
		Version1, // The same without the ML-KEM key, older
		Version1AsOld, // The same without the ML-KEM key, not older
	}
	// What bob's key state is after the bundle. The bundle's keys are the ones in use unless it
	// blocks.
	Case :: struct {
		label:     string,
		pinned:    Pinned,
		directory: common.IdentityPublicKeyBytes,
		bundle:    common.UserKeyBundle,
		state:     E2EEKeyState,
	}
	cases := [?]Case {
		{"a first bundle", .Nothing, bob.publicKey, first, .Unverified},
		{"a first bundle without a directory key", .Nothing, {}, first, .Unverified},
		{"a first bundle under another directory key", .Nothing, mallory.publicKey, first,
			.InvalidKey},
		{"the pinned bundle", .First, bob.publicKey, first, .Verified},
		{"a newer encryption key", .First, bob.publicKey, e2eeTestBundle(bob, 200), .Verified},
		{"an older encryption key", .First, bob.publicKey, e2eeTestBundle(bob, 50),
			.InvalidKey},
		{"another identity key", .First, bob.publicKey, e2eeTestBundle(mallory, 300),
			.KeyChanged},
		{"a bad signature", .First, bob.publicKey, tampered, .InvalidKey},
		{"a bad signature on first use", .Nothing, bob.publicKey, tampered, .InvalidKey},
		{"a small-order key", .Nothing, bob.publicKey, smallOrder, .InvalidKey},
		{"no identity key", .Nothing, {}, noIdentity, .InvalidKey},
		{"a version 1 pin's keys with ML-KEM, newer", .Version1, bob.publicKey, first,
			.Verified},
		{"a version 1 pin's keys with ML-KEM, not newer", .Version1AsOld, bob.publicKey, first,
			.InvalidKey},
		{"a version 1 pin and a newer X25519 key", .Version1, bob.publicKey,
			e2eeTestBundle(bob, 200), .Verified},
		{"another ML-KEM key, same createdAt", .First, bob.publicKey, otherKEMSame,
			.InvalidKey},
		{"another ML-KEM key, older", .First, bob.publicKey, otherKEMOlder, .InvalidKey},
		{"another ML-KEM key, newer", .First, bob.publicKey, otherKEMNewer, .Verified},
		{"a version 1 bundle for a version 2 pin", .First, bob.publicKey, downgrade,
			.InvalidKey},
		{"a version 1 bundle for a version 1 pin", .Version1, bob.publicKey, downgrade,
			.InvalidKey},
		{"a first version 3 bundle", .Nothing, bob.publicKey, deviceFirst, .Unverified},
		{"the pinned keys in a version 3 bundle", .First, bob.publicKey, deviceFirst, .Verified},
		{"a version 1 pin's keys in a version 3 bundle", .Version1, bob.publicKey, deviceFirst,
			.Verified},
		{"newer keys in a version 3 bundle", .First, bob.publicKey,
			device(bob, serverKey, e2eeTestBundle(bob, 200)), .Verified},
		{"a version 3 bundle for another server", .First, bob.publicKey,
			device(bob, mallory.publicKey, first), .InvalidKey},
		{"a version 3 bundle of a device nobody knows", .First, bob.publicKey,
			device(mallory, serverKey, first), .InvalidKey},
		{"a bundle without a version", .First, bob.publicKey, noVersion, .InvalidKey},
	}
	for testCase in cases {
		testRemovePin(store, E2EE_TEST_BOB)
		ServerE2EEState_forgetUsers(State_e2eeServer(&state, E2EE_TEST_SERVER))
		pin: KeyPin
		switch testCase.pinned {
		case .Nothing:
		case .First:
			pin = testKeyPin(first, verified = true)
		case .Version1, .Version1AsOld:
			pin = e2eeTestV1Pin(first, testCase.pinned == .Version1 ? 90 : 100)
			pin.verified = true
		}
		before := ""
		if testCase.pinned != .Nothing {
			before = testKeyPinText(&pin)
			KeyStore_setPin(store, pin)
		}
		testApplyUserList(
			&state,
			E2EE_TEST_SERVER,
			{
				id = E2EE_TEST_BOB,
				nickname = "bob",
				identityPublicKey = testCase.directory,
				encryptionKey = .Current,
			},
		)
		e2eeTestReceive(&state, {testCase.bundle})
		info := e2eeTestInfo(&state, E2EE_TEST_BOB)
		assert(
			info.state == testCase.state,
			fmt.tprintf("expected %s to be %v, got %v", testCase.label, testCase.state,
				info.state),
		)
		kept, hasPin := KeyStore_pin(store, E2EE_TEST_BOB)
		if testCase.state == .Unverified || testCase.state == .Verified {
			assert(
				info.canEncrypt &&
				info.encryptionPublicKey == testCase.bundle.encryptionPublicKey &&
				e2eeTestKEMKeyIs(&state, testCase.bundle),
				fmt.tprintf("expected %s in use, got %v", testCase.label, info),
			)
		} else {
			assert(
				!info.canEncrypt &&
				hasPin == (testCase.pinned != .Nothing) &&
				(!hasPin || testKeyPinText(kept) == before),
				fmt.tprintf("expected %s to change no pin", testCase.label),
			)
		}
	}
}

// Protocol 39 (#246): a format 4 store's version 1 pin is upgraded by a version 2 bundle of the
// same keys, keeps verified and its safety number, and is saved as format 6 with the ML-KEM digest; the key itself stays in memory only.
@(test)
testE2EEUpgradesAVersion1PinAndKeepsVerified :: proc(t: ^testing.T) {
	_ = t
	e2eeTestBridgesBegin()
	defer e2eeTestBridgesEnd()
	bob := e2eeTestPeer(E2EE_TEST_BOB)
	carol := e2eeTestPeer(E2EE_TEST_CAROL)
	state := e2eeTestState(bob, carol)
	defer State_deinit(&state)

	upgraded := e2eeTestBundle(bob, 1_700_000_100)
	e2ee := State_e2eeServer(&state, E2EE_TEST_SERVER)
	hex :: proc(bytes: []u8) -> string {
		context.allocator = context.temp_allocator
		return common.encodeBytesToHex(bytes)
	}
	formatFour := fmt.tprintf(
		`{{"format": 4, "server_public_key": "%s", "users": [{{"user_id": %d, ` +
		`"identity_public_key": "%s", "encryption_public_key": "%s", ` +
		`"encryption_key_created_at": 1700000000, "verified": true, "first_seen": 1}}]}}`,
		hex(e2ee.store.serverPublicKey[:]),
		E2EE_TEST_BOB,
		hex(bob.publicKey[:]),
		hex(upgraded.encryptionPublicKey[:]),
	)
	serverKey := e2ee.store.serverPublicKey
	KeyStore_deinit(&e2ee.store)
	e2ee.store = keyStoreParse(transmute([]u8)formatFour, serverKey)
	assert(
		e2ee.store.writable && len(e2ee.store.pins) == 1,
		fmt.tprintf("expected a format 4 store to load writable, got %q", e2ee.store.loadError),
	)
	pin, _ := KeyStore_pin(&e2ee.store, E2EE_TEST_BOB)
	assert(!KeyPin_hasKEM(pin^) && pin.verified, "expected a verified version 1 pin")
	// Saved again as format 6, a version 1 pin writes no ML-KEM fields.
	v1Data, v1OK := keyStoreEncode(e2ee.store)
	assert(v1OK, "expected the store with a version 1 pin to encode")
	assert(
		strings.contains(string(v1Data), `"format": 6`) &&
		!strings.contains(string(v1Data), "kem_"),
		fmt.tprintf("expected a version 1 pin without ML-KEM fields, got %s", string(v1Data)),
	)
	delete(v1Data)
	safetyBefore, safetyOK := State_e2eeSafetyNumber(&state, E2EE_TEST_SERVER, E2EE_TEST_BOB)
	assert(safetyOK, "expected a safety number for the version 1 pin")
	assert(
		State_e2eePeerKEMKeyLoaded(&state, E2EE_TEST_SERVER, E2EE_TEST_BOB) == nil,
		"expected no ML-KEM key for a version 1 pin",
	)

	e2eeTestReceive(&state, {upgraded})
	info := e2eeTestInfo(&state, E2EE_TEST_BOB)
	assert(
		info.state == .Verified && info.canEncrypt,
		fmt.tprintf("expected the upgrade to keep the pin verified, got %v",
			info.state),
	)
	assert(
		info.kemAlgorithm == .MLKEM768 && info.kemKeyLoaded && info.createdAt == upgraded.createdAt,
		"expected the pin to hold the ML-KEM key now",
	)
	assert(e2eeTestKEMKeyIs(&state, upgraded), "expected bob's ML-KEM key loaded")
	safetyAfter, _ := State_e2eeSafetyNumber(&state, E2EE_TEST_SERVER, E2EE_TEST_BOB)
	assert(safetyAfter == safetyBefore, "expected the safety number unchanged")

	// Saved as format 6 with the digest, never the key.
	data, ok := keyStoreEncode(e2ee.store)
	assert(ok, "expected the store to encode")
	defer delete(data)
	digest := common.kemPublicKeyDigest(upgraded.kemPublicKey)
	keyHex := common.encodeBytesToHex(upgraded.kemPublicKey[:])
	defer delete(keyHex)
	assert(
		strings.contains(string(data), `"format": 6`) &&
		strings.contains(string(data), `"kem_algorithm": 1`) &&
		strings.contains(string(data), fmt.tprintf(`"kem_public_key_sha256": "%s"`,
			hex(digest[:]))) &&
		!strings.contains(string(data), keyHex),
		"expected format 6 with the ML-KEM digest and without the key",
	)
	// Loaded again (a restart): the digest is back, the key is not in memory.
	reloaded := keyStoreParse(data, serverKey)
	defer KeyStore_deinit(&reloaded)
	assert(
		reloaded.writable &&
		len(reloaded.pins) == 1 &&
		len(reloaded.pins[0].bundles) == 1 &&
		reloaded.pins[0].bundles[0].kemAlgorithm == .MLKEM768 &&
		reloaded.pins[0].bundles[0].kemDigest == digest &&
		reloaded.pins[0].bundles[0].kemKey == nil,
		"expected the digest reloaded and no key in memory",
	)
	// A format 6 entry with half of the ML-KEM fields, or an unknown algorithm, is damaged.
	noDigest, _ := strings.replace(string(data), `"kem_public_key_sha256"`, `"other"`, 1,
		context.temp_allocator)
	unknown, _ := strings.replace(string(data), `"kem_algorithm": 1`, `"kem_algorithm": 2`, 1,
		context.temp_allocator)
	for damaged in ([?]string{noDigest, unknown}) {
		readOnly := keyStoreParse(transmute([]u8)damaged, serverKey)
		defer KeyStore_deinit(&readOnly)
		assert(
			!readOnly.writable && len(readOnly.pins) == 0,
			"expected a damaged ML-KEM entry to make the store read-only",
		)
	}
}

// Whether the ML-KEM key an envelope to the bundle's account would wrap to is the bundle's.
@(private = "file")
e2eeTestKEMKeyIs :: proc(state: ^State, bundle: common.UserKeyBundle) -> bool {
	key := State_e2eePeerKEMKeyLoaded(state, E2EE_TEST_SERVER, bundle.userId)
	if key == nil {
		return false
	}
	encoded: common.KEMPublicKeyBytes
	mlkem.encapsulation_key_bytes(key, encoded[:])
	return encoded == bundle.kemPublicKey
}

// After a restart the pins hold only digests: a pinned peer is Pending with no key to seal to,
// one fetch asks for every peer named, a bundle whose key hashes to the digest fills it, and one
// with another ML-KEM key that is not newer is refused and loads nothing.
@(test)
testE2EELoadsPinnedKEMKeysOnlyByDigest :: proc(t: ^testing.T) {
	_ = t
	e2eeTestBridgesBegin()
	defer e2eeTestBridgesEnd()
	bob := e2eeTestPeer(E2EE_TEST_BOB)
	carol := e2eeTestPeer(E2EE_TEST_CAROL)
	state := e2eeTestState(bob, carol)
	defer State_deinit(&state)

	bobBundle := e2eeTestBundle(bob, 1_700_000_000)
	carolBundle := e2eeTestBundle(carol, 1_700_000_000)
	e2eeTestReceive(&state, {bobBundle, carolBundle})
	e2ee := State_e2eeServer(&state, E2EE_TEST_SERVER)
	for &pin in e2ee.store.pins {
		assert(pin.bundles[0].kemKey != nil, "expected first use to load the ML-KEM key")
		// What a restart leaves: the digest only.
		KeyPin_forgetKEMKeys(&pin)
	}
	e2eeTestFetchesClear()

	both := [?]int{E2EE_TEST_BOB, E2EE_TEST_CAROL}
	for userID in both {
		pending := e2eeTestInfo(&state, userID)
		assert(
			pending.blockReason == .Pending &&
			!pending.canEncrypt &&
			!pending.kemKeyLoaded &&
			State_e2eePeerKEMKeyLoaded(&state, E2EE_TEST_SERVER, userID) == nil,
			fmt.tprintf("expected %d to wait for its ML-KEM key, got %v", userID, pending),
		)
	}
	assert(len(e2eeTestFetches) == 0, "expected asking about a key to fetch nothing")
	assert(
		State_e2eeRequestUserKeys(&state, E2EE_TEST_SERVER, both[:]) == 2,
		"expected both bundles requested",
	)
	assert(
		len(e2eeTestFetches) == 1 &&
		len(e2eeTestFetches[0]) == 2 &&
		e2eeTestFetches[0][0] == E2EE_TEST_BOB &&
		e2eeTestFetches[0][1] == E2EE_TEST_CAROL,
		fmt.tprintf("expected one fetch for bob and carol, got %v", e2eeTestFetches),
	)
	assert(
		State_e2eeRequestUserKeys(&state, E2EE_TEST_SERVER, both[:]) == 0 &&
		len(e2eeTestFetches) == 1,
		"expected no second fetch while one is on its way",
	)
	assert(
		State_e2eePeerKEMKeyLoaded(&state, E2EE_TEST_SERVER, 99) == nil,
		"expected no ML-KEM key for an unpinned user",
	)

	// The server answers bob with another ML-KEM key under the same createdAt: refused.
	swapped := e2eeTestBundleWith(
		bob,
		bobBundle.encryptionPublicKey,
		e2eeTestKEMSeed(),
		bobBundle.createdAt,
	)
	e2eeTestReceive(&state, {swapped, carolBundle})
	info := e2eeTestInfo(&state, E2EE_TEST_BOB)
	assert(
		info.state == .InvalidKey &&
		!info.canEncrypt &&
		!info.kemKeyLoaded &&
		State_e2eePeerKEMKeyLoaded(&state, E2EE_TEST_SERVER, E2EE_TEST_BOB) == nil,
		fmt.tprintf("expected another ML-KEM key refused, got %v", info.state),
	)
	assert(
		e2eeTestKEMKeyIs(&state, carolBundle),
		"expected carol's key loaded from her pinned bundle",
	)

	// The pinned bundle loads bob's key.
	e2eeTestReceive(&state, {bobBundle})
	assert(e2eeTestKEMKeyIs(&state, bobBundle), "expected bob's pinned ML-KEM key loaded")
	assert(e2eeTestInfo(&state, E2EE_TEST_BOB).canEncrypt, "expected bob usable again")
}

// Connected publishes this profile's bundle once per session and asks for the digest of every
// pinned user's bundle, not for the bundles (protocol 43, #259).
@(test)
testE2EEPublishesOncePerSessionAndAsksForPinnedDigests :: proc(t: ^testing.T) {
	_ = t
	e2eeTestBridgesBegin()
	defer e2eeTestBridgesEnd()
	bob := e2eeTestPeer(E2EE_TEST_BOB)
	carol := e2eeTestPeer(E2EE_TEST_CAROL)
	state := e2eeTestState(bob, carol)
	defer State_deinit(&state)

	assert(len(e2eeTestPublished) == 1, fmt.tprintf("expected one publish, got %d",
		len(e2eeTestPublished)))
	selfKey, _ := common.identityPublicKeyFromHex(state.config.public_key)
	known := common.KnownDeviceLists{accountKey = selfKey}
	serverKey := State_e2eeServer(&state, E2EE_TEST_SERVER).store.serverPublicKey
	result, device, bundleErr := common.checkDeviceKeyBundle(
		&e2eeTestPublished[0],
		serverKey,
		&known,
	)
	assert(
		bundleErr == .None &&
		result == .Valid &&
		common.IdentityPublicKeyBytes(device.deviceKey) == selfKey,
		fmt.tprintf("expected this device's own bundle for the server, got %v", result),
	)
	assert(State_e2eePublish(&state, E2EE_TEST_SERVER), "expected the publish to count as done")
	assert(len(e2eeTestPublished) == 1, "expected no second publish in the same session")
	assert(
		len(e2eeTestFetches) == 0 && len(e2eeTestDigestRequests) == 0,
		"expected no request without pins",
	)

	bobBundle := e2eeTestBundle(bob)
	e2eeTestReceive(&state, {bobBundle})
	testApplyConnectedAs(&state, E2EE_TEST_SERVER, E2EE_TEST_SELF, false)
	assert(len(e2eeTestPublished) == 2, "expected the next session to publish again")
	assert(
		len(e2eeTestDigestRequests) == 1 &&
		len(e2eeTestDigestRequests[0]) == 1 &&
		e2eeTestDigestRequests[0][0] == E2EE_TEST_BOB &&
		len(e2eeTestFetches) == 0,
		fmt.tprintf(
			"expected the new session to ask for bob's digest only, got %v and %v",
			e2eeTestDigestRequests,
			e2eeTestFetches,
		),
	)

	// Many pins go out in valid batches.
	e2ee := State_e2eeServer(&state, E2EE_TEST_SERVER)
	for userID in 100 ..< 230 {
		KeyStore_setPin(&e2ee.store, KeyPin_init(userID, bob.publicKey))
	}
	e2eeTestFetchesClear()
	testApplyConnectedAs(&state, E2EE_TEST_SERVER, E2EE_TEST_SELF, false)
	assert(
		len(e2eeTestDigestRequests) == 3 &&
		len(e2eeTestDigestRequests[0]) == common.USER_KEYS_FETCH_MAX &&
		len(e2eeTestDigestRequests[1]) == common.USER_KEYS_FETCH_MAX &&
		len(e2eeTestDigestRequests[2]) == 3 &&
		len(e2eeTestFetches) == 0,
		fmt.tprintf("expected batches of 64, 64 and 3, got %d", len(e2eeTestDigestRequests)),
	)
	for batch in e2eeTestDigestRequests {
		assert(common.userKeysFetchIsValid(batch[:]), "expected every batch to be valid")
	}
}

// #259: a digest that is the pin's fetches nothing at sign-in. The peer's key state is the pin's,
// but nothing is sealed to it until its ML-KEM key is loaded: blockReason stays Pending, and
// opening the conversation loads the key.
@(test)
testE2EEMatchingDigestLoadsTheKeyOnlyWhenNeeded :: proc(t: ^testing.T) {
	_ = t
	e2eeTestBridgesBegin()
	defer e2eeTestBridgesEnd()
	bob := e2eeTestPeer(E2EE_TEST_BOB)
	carol := e2eeTestPeer(E2EE_TEST_CAROL)
	state := e2eeTestState(bob, carol)
	defer State_deinit(&state)
	bobBundle := e2eeTestBundle(bob, 1_700_000_000)
	carolBundle := e2eeTestBundle(carol, 1_700_000_000)
	e2eeTestReceive(&state, {bobBundle, carolBundle})
	assert(State_e2eeMarkVerified(&state, E2EE_TEST_SERVER, E2EE_TEST_BOB), "expected verify")
	assert(State_e2eeMarkVerified(&state, E2EE_TEST_SERVER, E2EE_TEST_CAROL), "expected verify")

	// carol signed the same keys again since, for instance after restoring a key backup. The digest
	// says so and costs one fetch, which changes nothing but the time in her pin.
	e2ee := State_e2eeServer(&state, E2EE_TEST_SERVER)
	carolAgain := e2eeTestDeviceBundle(
		carol,
		carol.publicKey,
		e2ee.store.serverPublicKey,
		carolBundle,
		carolBundle.createdAt + 500,
	)
	e2eeTestRestart(&state)
	e2eeTestReceiveDigests(&state, {common.UserKeyBundle_digest(carolAgain)})
	assert(
		e2eeTestFetchedOnly(E2EE_TEST_CAROL),
		"expected one fetch for the same keys signed again",
	)
	e2eeTestReceive(&state, {carolAgain})
	carolInfo := e2eeTestInfo(&state, E2EE_TEST_CAROL)
	assert(
		carolInfo.state == .Verified &&
		carolInfo.canEncrypt &&
		carolInfo.createdAt == carolAgain.createdAt,
		fmt.tprintf("expected carol still verified, got %v", carolInfo),
	)

	e2eeTestRestart(&state)
	pin, _ := KeyStore_pin(&State_e2eeServer(&state, E2EE_TEST_SERVER).store, E2EE_TEST_BOB)
	pinned := testKeyPinText(pin)
	assert(
		e2eeTestInfo(&state, E2EE_TEST_BOB).blockReason == .Pending,
		"expected bob to wait for his key before the digests arrive",
	)
	e2eeTestReceiveDigests(
		&state,
		{common.UserKeyBundle_digest(bobBundle), common.UserKeyBundle_digest(carolAgain)},
	)
	assert(
		len(e2eeTestFetches) == 0,
		fmt.tprintf("expected no bundle fetched for the pins' digests, got %v", e2eeTestFetches),
	)
	info := e2eeTestInfo(&state, E2EE_TEST_BOB)
	assert(
		info.state == .Verified &&
		!info.canEncrypt &&
		info.blockReason == .Pending &&
		!info.kemKeyLoaded &&
		testKeyPinText(pin) == pinned,
		fmt.tprintf("expected bob verified, waiting for his key, got %v", info),
	)

	State_openDirectConversation(&state, E2EE_TEST_SERVER, E2EE_TEST_BOB)
	assert(
		e2eeTestFetchedOnly(E2EE_TEST_BOB),
		fmt.tprintf("expected opening bob's conversation to fetch his key, got %v",
			e2eeTestFetches),
	)
	e2eeTestReceive(&state, {bobBundle})
	info = e2eeTestInfo(&state, E2EE_TEST_BOB)
	assert(
		info.state == .Verified && info.canEncrypt,
		fmt.tprintf("expected bob usable once his key is loaded, got %v", info),
	)
	// The next sign-in in this run keeps the loaded key: nothing to wait for or to fetch.
	e2eeTestFetchesClear()
	testApplyConnectedAs(&state, E2EE_TEST_SERVER, E2EE_TEST_SELF, false)
	e2eeTestReceiveDigests(&state, {common.UserKeyBundle_digest(bobBundle)})
	assert(
		len(e2eeTestFetches) == 0 && e2eeTestInfo(&state, E2EE_TEST_BOB).canEncrypt,
		"expected a reconnect to keep bob usable without a fetch",
	)
}

// #259, invariant: a key that changed while this client was away is still noticed at sign-in,
// whichever part of the bundle changed: its digest is not the pin's, so the bundle is fetched and
// judged as before.
@(test)
testE2EEChangedKeysAreNoticedAtSignInByDigest :: proc(t: ^testing.T) {
	_ = t
	e2eeTestBridgesBegin()
	defer e2eeTestBridgesEnd()
	bob := e2eeTestPeer(E2EE_TEST_BOB)
	mallory := e2eeTestPeer(E2EE_TEST_BOB)
	carol := e2eeTestPeer(E2EE_TEST_CAROL)
	seed := e2eeTestKEMSeed()
	keyPair, _ := common.generateEncryptionKeyPair()
	otherPair, _ := common.generateEncryptionKeyPair()
	pinnedBundle := e2eeTestBundleWith(bob, keyPair.publicKey, seed, 100)
	Case :: struct {
		label:  string,
		bundle: common.UserKeyBundle,
		state:  E2EEKeyState,
	}
	cases := [?]Case {
		{"another identity key", e2eeTestBundleWith(mallory, keyPair.publicKey, seed, 200),
			.KeyChanged},
		{"a new X25519 key", e2eeTestBundleWith(bob, otherPair.publicKey, seed, 200),
			.Verified},
		{"a new ML-KEM key", e2eeTestBundleWith(bob, keyPair.publicKey, e2eeTestKEMSeed(), 200),
			.Verified},
		{"an older X25519 key", e2eeTestBundleWith(bob, otherPair.publicKey, seed, 50),
			.InvalidKey},
	}
	for testCase in cases {
		state := e2eeTestState(bob, carol)
		defer State_deinit(&state)
		e2eeTestReceive(&state, {pinnedBundle})
		assert(State_e2eeMarkVerified(&state, E2EE_TEST_SERVER, E2EE_TEST_BOB), "expected verify")
		e2eeTestRestart(&state)
		e2eeTestReceiveDigests(&state, {common.UserKeyBundle_digest(testCase.bundle)})
		assert(
			e2eeTestFetchedOnly(E2EE_TEST_BOB),
			fmt.tprintf("expected %s to fetch the bundle at sign-in", testCase.label),
		)
		e2eeTestReceive(&state, {testCase.bundle})
		info := e2eeTestInfo(&state, E2EE_TEST_BOB)
		assert(
			info.state == testCase.state,
			fmt.tprintf("expected %s to read %v, got %v", testCase.label, testCase.state, info),
		)
	}

	// A version 1 pin has no ML-KEM digest to compare, so its bundle is always fetched: that is
	// how it gains the key.
	state := e2eeTestState(bob, carol)
	defer State_deinit(&state)
	KeyStore_setPin(
		&State_e2eeServer(&state, E2EE_TEST_SERVER).store,
		e2eeTestV1Pin(pinnedBundle, 90),
	)
	e2eeTestRestart(&state)
	e2eeTestReceiveDigests(&state, {common.UserKeyBundle_digest(pinnedBundle)})
	assert(e2eeTestFetchedOnly(E2EE_TEST_BOB), "expected a version 1 pin's bundle fetched")
	e2eeTestReceive(&state, {pinnedBundle})
	assert(
		e2eeTestInfo(&state, E2EE_TEST_BOB).canEncrypt,
		"expected the version 1 pin upgraded at sign-in",
	)
}

// #259, invariant: a server that lies about a digest can only delay. No digest changes a pin,
// makes an account usable, or clears a key change or a refused key; the next fetch of the bundle
// says what a fetch always said; and the server's digest of an account nobody pinned is nothing.
@(test)
testE2EEDigestsNeverChangeAPinOrSilenceAKeyChange :: proc(t: ^testing.T) {
	_ = t
	e2eeTestBridgesBegin()
	defer e2eeTestBridgesEnd()
	bob := e2eeTestPeer(E2EE_TEST_BOB)
	mallory := e2eeTestPeer(E2EE_TEST_BOB)
	carol := e2eeTestPeer(E2EE_TEST_CAROL)
	state := e2eeTestState(bob, carol)
	defer State_deinit(&state)
	pinnedBundle := e2eeTestBundle(bob, 100)
	swapped := e2eeTestBundle(mallory, 200)
	e2eeTestReceive(&state, {pinnedBundle})
	e2eeTestRestart(&state)
	pin, _ := KeyStore_pin(&State_e2eeServer(&state, E2EE_TEST_SERVER).store, E2EE_TEST_BOB)
	pinned := testKeyPinText(pin)

	// The server holds mallory's bundle for bob and says it is the pinned one: the key change is
	// hidden, and nothing can be sealed to bob until his bundle is fetched, which shows it.
	e2eeTestReceiveDigests(&state, {common.UserKeyBundle_digest(pinnedBundle)})
	info := e2eeTestInfo(&state, E2EE_TEST_BOB)
	assert(
		info.blockReason == .Pending && !info.canEncrypt && testKeyPinText(pin) == pinned,
		fmt.tprintf("expected the lie to make nothing usable, got %v", info),
	)
	State_openDirectConversation(&state, E2EE_TEST_SERVER, E2EE_TEST_BOB)
	assert(e2eeTestFetchedOnly(E2EE_TEST_BOB), "expected the conversation to fetch the bundle")
	e2eeTestReceive(&state, {swapped})
	info = e2eeTestInfo(&state, E2EE_TEST_BOB)
	assert(
		info.state == .KeyChanged && info.hasOfferedKey && !info.canEncrypt && testKeyPinText(pin) == pinned,
		fmt.tprintf("expected the fetch to show the key change, got %v", info),
	)

	// Now it takes the change back with a digest: the warning stays, and the bundle is fetched.
	e2eeTestFetchesClear()
	e2eeTestReceiveDigests(&state, {common.UserKeyBundle_digest(pinnedBundle)})
	info = e2eeTestInfo(&state, E2EE_TEST_BOB)
	assert(
		info.state == .KeyChanged && info.hasOfferedKey && testKeyPinText(pin) == pinned,
		fmt.tprintf("expected a digest not to clear a key change, got %v", info),
	)
	assert(e2eeTestFetchedOnly(E2EE_TEST_BOB), "expected the bundle asked for instead")
	e2eeTestReceive(&state, {pinnedBundle})
	assert(e2eeTestInfo(&state, E2EE_TEST_BOB).canEncrypt, "expected the bundle to clear it")

	// The same for a bundle this client refused.
	tampered := pinnedBundle
	tampered.signature[5] ~= 1
	e2eeTestReceive(&state, {tampered})
	e2eeTestFetchesClear()
	e2eeTestReceiveDigests(&state, {common.UserKeyBundle_digest(pinnedBundle)})
	assert(
		e2eeTestInfo(&state, E2EE_TEST_BOB).state == .InvalidKey &&
		e2eeTestFetchedOnly(E2EE_TEST_BOB),
		"expected a digest not to clear a refused key",
	)
	e2eeTestReceive(&state, {pinnedBundle})
	assert(e2eeTestInfo(&state, E2EE_TEST_BOB).canEncrypt, "expected the bundle to clear it")

	// A digest of anything else, however new, costs a fetch and leaves the pin and its key.
	pinned = testKeyPinText(pin)
	e2eeTestFetchesClear()
	forged := common.UserKeyDigest {
		userId = E2EE_TEST_BOB,
	}
	forged.digest[0] = 7
	unpinned := common.UserKeyBundle_digest(e2eeTestBundle(carol))
	e2eeTestReceiveDigests(&state, {forged, unpinned, {userId = 0}, {userId = -4}})
	assert(
		e2eeTestFetchedOnly(E2EE_TEST_BOB) && testKeyPinText(pin) == pinned,
		fmt.tprintf("expected only bob fetched and his pin kept, got %v", e2eeTestFetches),
	)
	info = e2eeTestInfo(&state, E2EE_TEST_CAROL)
	assert(
		!info.hasPin && info.state == .Unknown && info.blockReason == .Pending,
		fmt.tprintf("expected carol's digest to pin and say nothing, got %v", info),
	)

	// The server says it has no bundle for a pinned account: the warning, as after a fetch.
	e2eeTestReceiveDigests(&state, nil, {E2EE_TEST_BOB})
	info = e2eeTestInfo(&state, E2EE_TEST_BOB)
	assert(
		info.state == .NotProvided && !info.canEncrypt && testKeyPinText(pin) == pinned,
		fmt.tprintf("expected bob's key not provided, got %v", info),
	)

	// Nor in two messages: first there is no bundle for bob, or only an old one, whichever
	// message says so, and then the pinned digest. The warning stays until a bundle clears it.
	NoBundle :: enum {
		Digests,
		DigestsOutdated,
		Fetch,
		FetchOutdated,
		Directory,
	}
	for changed in ([2]bool{false, true}) {
		expected := changed ? E2EEKeyState.KeyChanged : .InvalidKey
		for source in NoBundle {
			e2eeTestReceive(&state, {pinnedBundle})
			e2eeTestReceive(&state, {changed ? swapped : tampered})
			e2eeTestFetchesClear()
			switch source {
			case .Digests:
				e2eeTestReceiveDigests(&state, nil, {E2EE_TEST_BOB})
			case .DigestsOutdated:
				e2eeTestReceiveDigests(&state, nil, nil, {E2EE_TEST_BOB})
			case .Fetch:
				e2eeTestReceive(&state, nil, {E2EE_TEST_BOB})
			case .FetchOutdated:
				e2eeTestReceive(&state, nil, nil, {E2EE_TEST_BOB})
			case .Directory:
				testApplyUserList(
					&state,
					E2EE_TEST_SERVER,
					{id = E2EE_TEST_SELF, nickname = "self"},
					{id = E2EE_TEST_BOB, nickname = "bob", identityPublicKey = bob.publicKey},
				)
			}
			first := e2eeTestInfo(&state, E2EE_TEST_BOB)
			e2eeTestReceiveDigests(&state, {common.UserKeyBundle_digest(pinnedBundle)})
			info = e2eeTestInfo(&state, E2EE_TEST_BOB)
			assert(
				first.state == expected &&
				info.state == expected &&
				first.hasOfferedKey == changed &&
				info.hasOfferedKey == changed,
				fmt.tprintf(
					"expected %v to stay after %v and a digest, got %v, then %v",
					expected,
					source,
					first.state,
					info.state,
				),
			)
			assert(
				e2eeTestFetchedOnly(E2EE_TEST_BOB) && testKeyPinText(pin) == pinned,
				fmt.tprintf("expected %v to fetch bob once, got %v", source, e2eeTestFetches),
			)
		}
	}
	e2eeTestReceive(&state, {pinnedBundle})
	assert(e2eeTestInfo(&state, E2EE_TEST_BOB).canEncrypt, "expected the bundle to clear it")

	// An account never pinned, whose only bundle was refused, does not read "has not set up
	// encryption yet" after it either.
	refused := e2eeTestBundle(carol, 100)
	refused.signature[5] ~= 1
	e2eeTestReceive(&state, {refused})
	e2eeTestReceive(&state, nil, {E2EE_TEST_CAROL})
	testApplyUserList(
		&state,
		E2EE_TEST_SERVER,
		{id = E2EE_TEST_SELF, nickname = "self"},
		{id = E2EE_TEST_CAROL, nickname = "carol", identityPublicKey = carol.publicKey},
	)
	info = e2eeTestInfo(&state, E2EE_TEST_CAROL)
	assert(
		info.state == .InvalidKey && !info.hasPin,
		fmt.tprintf("expected carol's refused key to stay refused, got %v", info),
	)
}

// #260: an account with only a version 1 bundle, whatever told the client: encryption stays
// blocked (PQ1), the sentence says to update, and nothing is a warning. The pin's own state stays
// in the details.
@(test)
testE2EEOutdatedContactsBlockWithoutAWarning :: proc(t: ^testing.T) {
	_ = t
	e2eeTestBridgesBegin()
	defer e2eeTestBridgesEnd()
	bob := e2eeTestPeer(E2EE_TEST_BOB)
	carol := e2eeTestPeer(E2EE_TEST_CAROL)
	bobBundle := e2eeTestBundle(bob, 1_700_000_000)
	Source :: enum {
		Fetch,
		Digests,
		Directory,
	}
	for source in Source {
		for pinnedV1 in ([2]bool{false, true}) {
			state := e2eeTestState(bob, carol)
			defer State_deinit(&state)
			if pinnedV1 {
				pin := e2eeTestV1Pin(bobBundle, 1_600_000_000)
				pin.verified = true
				KeyStore_setPin(&State_e2eeServer(&state, E2EE_TEST_SERVER).store, pin)
			}
			switch source {
			case .Fetch:
				e2eeTestReceive(&state, nil, nil, {E2EE_TEST_BOB})
			case .Digests:
				e2eeTestReceiveDigests(&state, nil, nil, {E2EE_TEST_BOB})
			case .Directory:
				testApplyUserList(
					&state,
					E2EE_TEST_SERVER,
					{id = E2EE_TEST_SELF, nickname = "self"},
					{
						id = E2EE_TEST_BOB,
						nickname = "bob",
						identityPublicKey = bob.publicKey,
						encryptionKey = .Outdated,
					},
				)
			}
			label := fmt.tprintf("bob (%v, pinned %v)", source, pinnedV1)
			info := e2eeTestInfo(&state, E2EE_TEST_BOB)
			assert(
				info.state == .Outdated &&
				info.blockReason == .Outdated &&
				!info.canEncrypt &&
				info.hasPin == pinnedV1 &&
				info.verified == pinnedV1,
				fmt.tprintf("expected %s outdated and blocked, got %v", label, info),
			)
			assert(
				e2eeKeyStateText(info, "bob") ==
				"bob needs to update HayChat before you can send encrypted messages",
				fmt.tprintf("expected the update sentence for %s", label),
			)
			indicator, _ := e2eeKeyIndicator(info.state)
			assert(
				indicator == "" && e2eeKeyIndicatorTooltip(info.state) == "",
				fmt.tprintf("expected no key badge for %s, got %q", label, indicator),
			)
			assert(
				!buildE2EEKeyBanner(&state, E2EE_TEST_SERVER, E2EE_TEST_BOB).visible,
				fmt.tprintf("expected no key banner for %s", label),
			)
			// The details keep what the client itself knows: the pin's state and its number.
			assert(
				State_openVerifyDialog(&state, E2EE_TEST_SERVER, E2EE_TEST_BOB),
				"expected the dialog",
			)
			view := buildVerifyDialogView(&state)
			assert(
				view.stateTone == .Notice &&
				strings.contains(view.stateText, "needs to update HayChat") &&
				strings.contains(view.stateText, "Verified: the pinned key") == pinnedV1 &&
				(len(view.safetyNumber) > 0) == pinnedV1 &&
				!view.markEnabled,
				fmt.tprintf("expected the dialog to keep %s's pin state, got %v", label, view),
			)
			assert(
				!State_e2eeMarkVerified(&state, E2EE_TEST_SERVER, E2EE_TEST_BOB),
				"expected no verify while outdated",
			)

			// The version 2 bundle clears it, and the pin stays verified.
			e2eeTestReceive(&state, {bobBundle})
			info = e2eeTestInfo(&state, E2EE_TEST_BOB)
			assert(
				info.canEncrypt && info.verified == pinnedV1,
				fmt.tprintf("expected %s usable once updated, got %v", label, info),
			)
		}
	}
}

// #260: "outdated" is the server's word, so it softens nothing it cannot be true for. A pin made
// from a version 2 bundle keeps the warning (the account did update), and a key change or a
// refused key stays one.
@(test)
testE2EEOutdatedNeverHidesAWithheldOrChangedKey :: proc(t: ^testing.T) {
	_ = t
	e2eeTestBridgesBegin()
	defer e2eeTestBridgesEnd()
	bob := e2eeTestPeer(E2EE_TEST_BOB)
	mallory := e2eeTestPeer(E2EE_TEST_BOB)
	carol := e2eeTestPeer(E2EE_TEST_CAROL)
	bobBundle := e2eeTestBundle(bob, 100)
	tampered := bobBundle
	tampered.signature[0] ~= 1
	outdatedDirectory :: proc(state: ^State, bob: E2EETestPeer) {
		testApplyUserList(
			state,
			E2EE_TEST_SERVER,
			{id = E2EE_TEST_SELF, nickname = "self"},
			{
				id = E2EE_TEST_BOB,
				nickname = "bob",
				identityPublicKey = bob.publicKey,
				encryptionKey = .Outdated,
			},
		)
	}

	// Pinned from a version 2 bundle.
	state := e2eeTestState(bob, carol)
	defer State_deinit(&state)
	e2eeTestReceive(&state, {bobBundle})
	e2eeTestRestart(&state)
	for source in 0 ..< 3 {
		switch source {
		case 0:
			e2eeTestReceiveDigests(&state, nil, nil, {E2EE_TEST_BOB})
		case 1:
			e2eeTestReceive(&state, nil, nil, {E2EE_TEST_BOB})
		case 2:
			outdatedDirectory(&state, bob)
		}
		info := e2eeTestInfo(&state, E2EE_TEST_BOB)
		indicator, tone := e2eeKeyIndicator(info.state)
		assert(
			info.state == .NotProvided &&
			info.blockReason == .NotProvided &&
			indicator == "key problem" &&
			tone == .Warning &&
			e2eeKeyStateText(info, "bob") == "The server is not providing bob's key",
			fmt.tprintf("expected the withheld key's warning (source %d), got %v", source, info),
		)
	}

	// After a key change, and after a refused bundle, with a version 1 and a version 2 pin.
	for v1 in ([2]bool{false, true}) {
		for changed in ([2]bool{false, true}) {
			other := e2eeTestState(bob, carol)
			defer State_deinit(&other)
			if v1 {
				KeyStore_setPin(
					&State_e2eeServer(&other, E2EE_TEST_SERVER).store,
					e2eeTestV1Pin(bobBundle, 90),
				)
			} else {
				e2eeTestReceive(&other, {bobBundle})
			}
			e2eeTestReceive(&other, {changed ? e2eeTestBundle(mallory, 200) : tampered})
			expected := changed ? E2EEKeyState.KeyChanged : .InvalidKey
			// Nor by way of "no bundle".
			e2eeTestReceive(&other, nil, {E2EE_TEST_BOB})
			e2eeTestReceive(&other, nil, nil, {E2EE_TEST_BOB})
			e2eeTestReceiveDigests(&other, nil, nil, {E2EE_TEST_BOB})
			outdatedDirectory(&other, bob)
			got := e2eeTestInfo(&other, E2EE_TEST_BOB).state
			assert(
				got == expected,
				fmt.tprintf("expected %v to stay (version 1 pin %v), got %v", expected, v1, got),
			)
		}
	}
}

@(test)
testE2EEPinsOnFirstUseAndBlocksAChangedIdentityUntilTrusted :: proc(t: ^testing.T) {
	_ = t
	e2eeTestBridgesBegin()
	defer e2eeTestBridgesEnd()
	bob := e2eeTestPeer(E2EE_TEST_BOB)
	carol := e2eeTestPeer(E2EE_TEST_CAROL)
	state := e2eeTestState(bob, carol)
	defer State_deinit(&state)

	assert(e2eeTestInfo(&state, E2EE_TEST_BOB).state == .Unknown, "expected bob unknown first")
	assert(
		e2eeTestInfo(&state, E2EE_TEST_BOB).blockReason == .Pending,
		"expected an unknown key to wait",
	)
	// Opening the conversation fetches bob's key.
	State_openDirectConversation(&state, E2EE_TEST_SERVER, E2EE_TEST_BOB)
	assert(
		len(e2eeTestFetches) == 1 && e2eeTestFetches[0][0] == E2EE_TEST_BOB,
		"expected opening the conversation to fetch bob's key",
	)
	// A second request while it is on its way sends nothing.
	ids := [1]int{E2EE_TEST_BOB}
	assert(State_e2eeRequestUserKeys(&state, E2EE_TEST_SERVER, ids[:]) == 0,
		"expected no second fetch in flight")

	first := e2eeTestBundle(bob, 100)
	e2eeTestReceive(&state, {first})
	info := e2eeTestInfo(&state, E2EE_TEST_BOB)
	assert(
		info.state == .Unverified &&
		info.canEncrypt &&
		info.hasPin &&
		!info.verified &&
		info.identityPublicKey == bob.publicKey &&
		info.encryptionPublicKey == first.encryptionPublicKey,
		fmt.tprintf("expected bob pinned on first use, unverified, got %v", info),
	)

	// The server swaps bob's identity key: sending is blocked until the user decides.
	mallory := e2eeTestPeer(E2EE_TEST_BOB)
	swapped := e2eeTestBundle(mallory, 200)
	e2eeTestReceive(&state, {swapped})
	info = e2eeTestInfo(&state, E2EE_TEST_BOB)
	assert(
		info.state == .KeyChanged &&
		!info.canEncrypt &&
		info.blockReason == .KeyChanged &&
		info.hasOfferedKey &&
		info.identityPublicKey == bob.publicKey,
		fmt.tprintf("expected a hard key change keeping the old pin, got %v", info),
	)
	banner := buildE2EEKeyBanner(&state, E2EE_TEST_SERVER, E2EE_TEST_BOB)
	assert(
		banner.visible && banner.tone == .Warning && banner.showVerify && banner.showTrust &&
		strings.contains(banner.text, "bob's key changed"),
		fmt.tprintf("expected the key-changed banner, got %v", banner),
	)
	rows := buildSidebarRows(&state)
	sawBob := false
	for row in rows {
		if row.kind == .Member && row.id == E2EE_TEST_BOB {
			sawBob = row.keyState == .KeyChanged
		}
	}
	assert(sawBob, "expected bob's member row to show the key change")
	// A plain verify of the old pin is not possible; Mark as verified trusts the shown key.
	assert(State_e2eeTrustNewKey(&state, E2EE_TEST_SERVER, E2EE_TEST_BOB), "expected trust")
	info = e2eeTestInfo(&state, E2EE_TEST_BOB)
	assert(
		info.state == .Unverified &&
		info.canEncrypt &&
		info.identityPublicKey == mallory.publicKey &&
		info.encryptionPublicKey == swapped.encryptionPublicKey,
		fmt.tprintf("expected the new key pinned, unverified, got %v", info),
	)
}

@(test)
testE2EEAcceptsANewEncryptionKeyAndRefusesBadOnes :: proc(t: ^testing.T) {
	_ = t
	e2eeTestBridgesBegin()
	defer e2eeTestBridgesEnd()
	bob := e2eeTestPeer(E2EE_TEST_BOB)
	carol := e2eeTestPeer(E2EE_TEST_CAROL)
	state := e2eeTestState(bob, carol)
	defer State_deinit(&state)

	first := e2eeTestBundle(bob, 100)
	e2eeTestReceive(&state, {first})
	assert(State_e2eeMarkVerified(&state, E2EE_TEST_SERVER, E2EE_TEST_BOB), "expected verify")
	assert(e2eeTestInfo(&state, E2EE_TEST_BOB).state == .Verified, "expected bob verified")

	// A newer key under the same identity key is accepted. The user compared the identity key, which
	// signed it, so bob stays verified and nothing is said (protocol 50, #86).
	second := e2eeTestBundle(bob, 200)
	safetyBefore, _ := State_e2eeSafetyNumber(&state, E2EE_TEST_SERVER, E2EE_TEST_BOB)
	changed := ClientTransportRuntimeEvent {
		kind     = .UserKeyChanged,
		serverID = E2EE_TEST_SERVER,
		userKey  = second,
	}
	State_applyRuntimeEvent(&state, &changed)
	ClientTransportRuntimeEvent_deinit(&changed)
	info := e2eeTestInfo(&state, E2EE_TEST_BOB)
	safetyAfter, _ := State_e2eeSafetyNumber(&state, E2EE_TEST_SERVER, E2EE_TEST_BOB)
	assert(
		info.state == .Verified &&
		info.canEncrypt &&
		info.encryptionPublicKey == second.encryptionPublicKey &&
		safetyBefore == safetyAfter,
		fmt.tprintf("expected the new key accepted and bob still verified, got %v", info),
	)
	assert(
		e2eeTestKEMKeyIs(&state, second) &&
		e2eeKeyStateText(info, "bob") == "" &&
		!buildE2EEKeyBanner(&state, E2EE_TEST_SERVER, E2EE_TEST_BOB).visible,
		"expected bob's new ML-KEM key in use, and nothing said",
	)

	// The old key again (a rollback) and a bad signature are refused, and the pin stays.
	tampered := e2eeTestBundle(bob, 300)
	tampered.createdAt += 1
	for bad in ([]common.UserKeyBundle{first, tampered}) {
		e2eeTestReceive(&state, {bad})
		info = e2eeTestInfo(&state, E2EE_TEST_BOB)
		assert(
			info.state == .InvalidKey &&
			!info.canEncrypt &&
			info.encryptionPublicKey == second.encryptionPublicKey,
			fmt.tprintf("expected the bundle refused and the pin kept, got %v", info),
		)
		assert(
			!State_e2eeMarkVerified(&state, E2EE_TEST_SERVER, E2EE_TEST_BOB),
			"expected no verify of an invalid key",
		)
	}
	// The pinned bundle again clears it.
	e2eeTestReceive(&state, {second})
	assert(e2eeTestInfo(&state, E2EE_TEST_BOB).state == .Verified, "expected the pin to match")
}

@(test)
testE2EEMissingBundlesAndDirectoryKeyChanges :: proc(t: ^testing.T) {
	_ = t
	e2eeTestBridgesBegin()
	defer e2eeTestBridgesEnd()
	bob := e2eeTestPeer(E2EE_TEST_BOB)
	carol := e2eeTestPeer(E2EE_TEST_CAROL)
	state := e2eeTestState(bob, carol)
	defer State_deinit(&state)

	// Never pinned and no bundle: not set up yet. Pinned and then no bundle: not provided.
	e2eeTestReceive(&state, {e2eeTestBundle(bob)}, {E2EE_TEST_CAROL})
	assert(e2eeTestInfo(&state, E2EE_TEST_CAROL).state == .NotSetUp, "expected carol not set up")
	assert(
		e2eeKeyStateText(e2eeTestInfo(&state, E2EE_TEST_CAROL), "carol") ==
		"carol has not set up encryption yet",
		"expected the not-set-up sentence",
	)
	e2eeTestReceive(&state, nil, {E2EE_TEST_BOB})
	info := e2eeTestInfo(&state, E2EE_TEST_BOB)
	assert(
		info.state == .NotProvided && info.blockReason == .NotProvided && info.hasPin,
		fmt.tprintf("expected bob's key not provided, got %v", info),
	)
	assert(
		e2eeKeyStateText(info, "bob") == "The server is not providing bob's key",
		"expected the not-provided sentence",
	)

	// A directory that names another identity key for bob is a key change, and asks for the
	// bundle; one without a bundle for a pinned user is "not provided".
	mallory := e2eeTestPeer(E2EE_TEST_BOB)
	e2eeTestFetchesClear()
	testApplyUserList(
		&state,
		E2EE_TEST_SERVER,
		{id = E2EE_TEST_SELF, nickname = "self"},
		{
			id = E2EE_TEST_BOB,
			nickname = "bob",
			identityPublicKey = mallory.publicKey,
			encryptionKey = .Current,
		},
		{id = E2EE_TEST_CAROL, nickname = "carol", identityPublicKey = carol.publicKey},
	)
	info = e2eeTestInfo(&state, E2EE_TEST_BOB)
	assert(
		info.state == .KeyChanged && !info.hasOfferedKey,
		fmt.tprintf("expected a key change from the directory, got %v", info),
	)
	assert(
		len(e2eeTestFetches) == 1 && e2eeTestFetches[0][0] == E2EE_TEST_BOB,
		"expected the changed key to be fetched",
	)
	// Trust needs the new bundle first.
	assert(
		!State_e2eeTrustNewKey(&state, E2EE_TEST_SERVER, E2EE_TEST_BOB),
		"expected no trust without the new bundle",
	)
	dialog := State_openVerifyDialog(&state, E2EE_TEST_SERVER, E2EE_TEST_BOB)
	assert(dialog, "expected the dialog to open")
	view := buildVerifyDialogView(&state)
	assert(
		view.visible && !view.markEnabled && len(view.safetyNumber) == 0 &&
		view.stateTone == .Warning,
		fmt.tprintf("expected the dialog to wait for the new key, got %v", view),
	)
}

@(private = "file")
e2eeTestRequested :: proc(requests: [dynamic][dynamic]int) -> (total: int) {
	for ids in requests {
		total += len(ids)
	}
	return
}

// #285: a refused fetch goes out again by itself after a pause, everything wanted in one batch;
// nobody gets around the pause; an answer, also "no bundle", ends it.
@(test)
testRefusedKeyFetchesGoOutAgainAfterAPause :: proc(t: ^testing.T) {
	e2eeTestBridgesBegin()
	defer e2eeTestBridgesEnd()
	defer free_all(context.temp_allocator)
	bob, carol := e2eeTestPeer(E2EE_TEST_BOB), e2eeTestPeer(E2EE_TEST_CAROL)
	state := e2eeTestState(bob, carol)
	defer State_deinit(&state)
	state.e2eeNowOverrideMS = E2EE_RETRY_TEST_START_MS
	both := []int{E2EE_TEST_BOB, E2EE_TEST_CAROL}

	assert(State_e2eeRequestUserKeys(&state, E2EE_TEST_SERVER, both) == 2, "expected a fetch")
	e2eeRetryTestRefuse(&state, E2EE_TEST_SERVER)
	assert(
		State_e2eeRequestUserKeys(&state, E2EE_TEST_SERVER, both) == 0 &&
		len(e2eeTestFetches) == 1,
		"expected no fetch during the pause, whoever asks",
	)
	// Another refusal, of a request that has nothing to do with keys, is not a second failure.
	e2eeRetryTestRefuse(&state, E2EE_TEST_SERVER)
	assert(state.e2ee[0].keyRetry.failures == 1, "expected one failure for one fetch")
	e2eeRetryTestAdvance(&state, E2EE_RETRY_DELAYS_MS[0] - 1)
	assert(len(e2eeTestFetches) == 1, "expected the pause kept")
	e2eeRetryTestAdvance(&state, e2eeRetryTestPauseMS(1) - E2EE_RETRY_DELAYS_MS[0] + 1)
	assert(
		len(e2eeTestFetches) == 2 && len(e2eeTestFetches[1]) == 2,
		fmt.tprintf("expected both asked for again in one request, got %v", e2eeTestFetches),
	)

	// Ten minutes of refusals, with a frame every 100 ms: the pauses grow to a minute.
	e2eeRetryTestRefuse(&state, E2EE_TEST_SERVER)
	e2eeTestFetchesClear()
	lastMS, shortest := state.e2eeNowOverrideMS, max(i64)
	for _ in 0 ..< 6_000 {
		before := len(e2eeTestFetches)
		State_e2eeRequestUserKeys(&state, E2EE_TEST_SERVER, both)
		e2eeRetryTestAdvance(&state, 100)
		if len(e2eeTestFetches) > before {
			shortest = min(shortest, state.e2eeNowOverrideMS - lastMS)
			lastMS = state.e2eeNowOverrideMS
			e2eeRetryTestRefuse(&state, E2EE_TEST_SERVER)
		}
	}
	assert(
		len(e2eeTestFetches) >= 8 && len(e2eeTestFetches) <= 13 && shortest >= 5_000,
		fmt.tprintf("expected 8 to 13 fetches in 10 minutes, got %d, %d ms apart",
			len(e2eeTestFetches), shortest),
	)

	// The server works again and says so with its user list: the next try comes soon.
	fetchedBefore := len(e2eeTestFetches)
	State_e2eeDirectoryReceived(&state, E2EE_TEST_SERVER)
	e2eeRetryTestAdvance(&state, e2eeRetryTestPauseMS(1))
	assert(len(e2eeTestFetches) == fetchedBefore + 1, "expected a try soon after the user list")
	e2eeTestReceive(&state, {e2eeTestBundle(bob)}, {E2EE_TEST_CAROL})
	assert(
		e2eeTestInfo(&state, E2EE_TEST_BOB).canEncrypt &&
		e2eeTestInfo(&state, E2EE_TEST_CAROL).state == .NotSetUp &&
		state.e2ee[0].keyRetry == {},
		"expected bob's key, carol without one, and no pause left",
	)
	e2eeTestFetchesClear()
	for _ in 0 ..< 600 {
		e2eeRetryTestAdvance(&state, 1_000)
	}
	assert(len(e2eeTestFetches) == 0, "expected no more fetches: missing is an answer")
	assert(
		State_e2eeRequestUserKeys(&state, E2EE_TEST_SERVER, {E2EE_TEST_CAROL}) == 1,
		"expected asking for her again to work as before",
	)
}

// #285: more accounts than one request takes go out in batches, again after a refusal.
@(test)
testRefusedKeyFetchesKeepTheirBatches :: proc(t: ^testing.T) {
	e2eeTestBridgesBegin()
	defer e2eeTestBridgesEnd()
	defer free_all(context.temp_allocator)
	state := e2eeTestState(e2eeTestPeer(E2EE_TEST_BOB), e2eeTestPeer(E2EE_TEST_CAROL))
	defer State_deinit(&state)
	state.e2eeNowOverrideMS = E2EE_RETRY_TEST_START_MS
	ids: [2 * common.USER_KEYS_FETCH_MAX + 10]int
	for &id, index in ids {
		id = 100 + index
	}
	State_e2eeRequestUserKeys(&state, E2EE_TEST_SERVER, ids[:])
	for round in 1 ..= 2 {
		assert(
			len(e2eeTestFetches) == 3 * round &&
			len(e2eeTestFetches[0]) == common.USER_KEYS_FETCH_MAX &&
			e2eeTestRequested(e2eeTestFetches) == round * len(ids),
			fmt.tprintf("expected %d batches, got %d", 3 * round, len(e2eeTestFetches)),
		)
		// The server refuses each of the three.
		for _ in 0 ..< 3 {
			e2eeRetryTestRefuse(&state, E2EE_TEST_SERVER)
		}
		assert(state.e2ee[0].keyRetry.failures == round, "expected one failure per try")
		e2eeRetryTestAdvance(&state, e2eeRetryTestPauseMS(round))
	}
}

// #285: the digest request at sign-in is tracked like a fetch, also when nothing answers it.
@(test)
testUnansweredDigestRequestsGoOutAgain :: proc(t: ^testing.T) {
	e2eeTestBridgesBegin()
	defer e2eeTestBridgesEnd()
	defer free_all(context.temp_allocator)
	bob, carol := e2eeTestPeer(E2EE_TEST_BOB), e2eeTestPeer(E2EE_TEST_CAROL)
	state := e2eeTestState(bob, carol)
	defer State_deinit(&state)
	state.e2eeNowOverrideMS = E2EE_RETRY_TEST_START_MS
	bobBundle := e2eeTestBundle(bob)
	e2eeTestReceive(&state, {bobBundle})
	e2eeTestRestart(&state)
	assert(len(e2eeTestDigestRequests) == 1, "expected bob's digest asked for at sign-in")

	// No answer at all.
	e2eeRetryTestAdvance(&state, E2EE_KEY_ANSWER_TIMEOUT_MS - 1)
	assert(state.e2ee[0].keyRetry.failures == 0, "expected the server given its time")
	e2eeRetryTestAdvance(&state, 1)
	assert(state.e2ee[0].keyRetry.failures == 1, "expected the request given up")
	e2eeRetryTestAdvance(&state, e2eeRetryTestPauseMS(1))
	assert(len(e2eeTestDigestRequests) == 2, "expected the digest asked for again")
	// A refusal.
	e2eeRetryTestRefuse(&state, E2EE_TEST_SERVER)
	e2eeRetryTestAdvance(&state, e2eeRetryTestPauseMS(2))
	assert(
		len(e2eeTestDigestRequests) == 3 && len(e2eeTestFetches) == 0,
		"expected a third request, for the digest alone: nobody waits for the bundle",
	)
	e2eeTestReceiveDigests(&state, {common.UserKeyBundle_digest(bobBundle)})
	e2eeRetryTestAdvance(&state, 10 * 60_000)
	assert(
		e2eeTestInfo(&state, E2EE_TEST_BOB).state == .Unverified &&
		len(e2eeTestDigestRequests) == 3 &&
		len(e2eeTestFetches) == 0 &&
		state.e2ee[0].keyRetry == {},
		"expected the answer to end it",
	)
}

// #285: a key kept in memory over a reconnect is not sealed to until this session's digest (or
// bundle) confirms it. The digest alone is enough; without its answer the bundle is fetched.
@(test)
testKeptKeysWaitForTheirDigestAfterAReconnect :: proc(t: ^testing.T) {
	e2eeTestBridgesBegin()
	defer e2eeTestBridgesEnd()
	defer free_all(context.temp_allocator)
	bob, carol := e2eeTestPeer(E2EE_TEST_BOB), e2eeTestPeer(E2EE_TEST_CAROL)
	state := e2eeTestState(bob, carol)
	defer State_deinit(&state)
	state.e2eeNowOverrideMS = E2EE_RETRY_TEST_START_MS
	first := e2eeTestBundle(bob)
	reconnect :: proc(state: ^State) {
		e2eeTestFetchesClear()
		testApplyConnectedAs(state, E2EE_TEST_SERVER, E2EE_TEST_SELF, false)
		info := e2eeTestInfo(state, E2EE_TEST_BOB)
		assert(
			info.kemKeyLoaded && !info.canEncrypt && info.blockReason == .Pending,
			fmt.tprintf("expected the kept key unconfirmed, got %v", info),
		)
		assert(
			State_e2eeRequestUserKeys(state, E2EE_TEST_SERVER, {E2EE_TEST_BOB}) == 0 &&
			len(e2eeTestDigestRequests) == 1 &&
			len(e2eeTestFetches) == 0,
			"expected a send to wait for the digest that is on its way",
		)
	}
	e2eeTestReceive(&state, {first})
	assert(e2eeTestInfo(&state, E2EE_TEST_BOB).canEncrypt, "expected bob's key usable")

	reconnect(&state)
	e2eeTestReceiveDigests(&state, {common.UserKeyBundle_digest(first)})
	e2eeRetryTestAdvance(&state, 60_000)
	assert(
		e2eeTestInfo(&state, E2EE_TEST_BOB).canEncrypt && len(e2eeTestFetches) == 0,
		"expected the matching digest to be enough",
	)

	// bob has a new encryption key meanwhile: the kept one is never used.
	reconnect(&state)
	second := e2eeTestBundle(bob, first.createdAt + 5)
	e2eeTestReceiveDigests(&state, {common.UserKeyBundle_digest(second)})
	assert(
		e2eeTestFetchedOnly(E2EE_TEST_BOB) &&
		e2eeTestInfo(&state, E2EE_TEST_BOB).blockReason == .Pending,
		"expected the new bundle fetched and the old key still not used",
	)
	e2eeTestReceive(&state, {second})
	info := e2eeTestInfo(&state, E2EE_TEST_BOB)
	assert(
		info.canEncrypt && info.encryptionPublicKey == second.encryptionPublicKey,
		"expected bob's new key",
	)

	// The digest request is refused, or never answered: the bundle that is wanted is fetched.
	for answered in ([2]bool{true, false}) {
		reconnect(&state)
		if answered {
			e2eeRetryTestRefuse(&state, E2EE_TEST_SERVER)
		} else {
			e2eeRetryTestAdvance(&state, E2EE_KEY_ANSWER_TIMEOUT_MS)
		}
		assert(len(e2eeTestFetches) == 0, "expected a pause first")
		e2eeRetryTestAdvance(&state, e2eeRetryTestPauseMS(1))
		assert(
			e2eeTestFetchedOnly(E2EE_TEST_BOB) && len(e2eeTestDigestRequests) == 1,
			"expected the bundle fetched instead of its digest",
		)
		e2eeTestReceive(&state, {second})
		assert(
			e2eeTestInfo(&state, E2EE_TEST_BOB).canEncrypt && state.e2ee[0].keyRetry == {},
			"expected the bundle to confirm the key",
		)
	}

	// The server has no bundle for bob now: that is an answer, and the key is not used.
	reconnect(&state)
	e2eeTestReceiveDigests(&state, nil, {E2EE_TEST_BOB})
	e2eeRetryTestAdvance(&state, 60_000)
	assert(
		e2eeTestInfo(&state, E2EE_TEST_BOB).blockReason == .NotProvided &&
		len(e2eeTestFetches) == 0,
		"expected bob's key not provided, and no fetch",
	)
}

// #285: a new identity key offered before a reconnect is sealed to only once the server confirms
// it in this session, also when the user trusts it first.
@(test)
testTrustedKeyFromBeforeAReconnectIsConfirmedFirst :: proc(t: ^testing.T) {
	e2eeTestBridgesBegin()
	defer e2eeTestBridgesEnd()
	defer free_all(context.temp_allocator)
	bob, carol := e2eeTestPeer(E2EE_TEST_BOB), e2eeTestPeer(E2EE_TEST_CAROL)
	state := e2eeTestState(bob, carol)
	defer State_deinit(&state)
	e2eeTestReceive(&state, {e2eeTestBundle(bob)})
	newBob := e2eeTestPeer(E2EE_TEST_BOB)
	offered := e2eeTestBundle(newBob)
	e2eeTestReceive(&state, {offered})
	assert(e2eeTestInfo(&state, E2EE_TEST_BOB).state == .KeyChanged, "expected a key change")
	testApplyConnectedAs(&state, E2EE_TEST_SERVER, E2EE_TEST_SELF, false)
	assert(State_e2eeTrustNewKey(&state, E2EE_TEST_SERVER, E2EE_TEST_BOB), "expected it trusted")
	info := e2eeTestInfo(&state, E2EE_TEST_BOB)
	assert(
		info.hasPin && info.identityPublicKey == newBob.publicKey && info.blockReason == .Pending,
		fmt.tprintf("expected the new pin to wait for the digest, got %v", info),
	)
	e2eeTestReceiveDigests(&state, {common.UserKeyBundle_digest(offered)})
	assert(e2eeTestInfo(&state, E2EE_TEST_BOB).canEncrypt, "expected the new key usable")
}

// #285: once the user list says that a pinned contact's bundle is current again, it is fetched:
// before, "needs to update" or "not providing" stayed until the next session.
@(test)
testUserListFetchesTheBundleOfAContactWhoUpdated :: proc(t: ^testing.T) {
	e2eeTestBridgesBegin()
	defer e2eeTestBridgesEnd()
	defer free_all(context.temp_allocator)
	bob, carol := e2eeTestPeer(E2EE_TEST_BOB), e2eeTestPeer(E2EE_TEST_CAROL)
	state := e2eeTestState(bob, carol)
	defer State_deinit(&state)
	bobBundle, carolBundle := e2eeTestBundle(bob), e2eeTestBundle(carol)
	e2ee, _ := State_e2eeEnsureStore(&state, E2EE_TEST_SERVER)
	// bob is pinned from a version 1 bundle, carol from a current one.
	KeyStore_setPin(&e2ee.store, e2eeTestV1Pin(bobBundle, bobBundle.createdAt - 10))
	e2eeTestReceive(&state, {carolBundle})
	list :: proc(state: ^State, bob, carol: E2EETestPeer, status: common.EncryptionKeyStatus) {
		e2eeTestFetchesClear()
		testApplyUserList(
			state,
			E2EE_TEST_SERVER,
			{
				id = E2EE_TEST_BOB,
				nickname = "bob",
				identityPublicKey = bob.publicKey,
				encryptionKey = status == .None ? .Outdated : status,
			},
			{
				id = E2EE_TEST_CAROL,
				nickname = "carol",
				identityPublicKey = carol.publicKey,
				encryptionKey = status,
			},
		)
	}
	list(&state, bob, carol, .None)
	assert(
		e2eeTestInfo(&state, E2EE_TEST_BOB).state == .Outdated &&
		e2eeTestInfo(&state, E2EE_TEST_CAROL).state == .NotProvided &&
		len(e2eeTestFetches) == 0,
		"expected bob outdated and carol's key not provided, and nothing to fetch",
	)
	list(&state, bob, carol, .Current)
	assert(
		len(e2eeTestFetches) == 1 && len(e2eeTestFetches[0]) == 2,
		fmt.tprintf("expected both fetched in one request, got %v", e2eeTestFetches),
	)
	e2eeTestReceive(&state, {bobBundle, carolBundle})
	assert(
		e2eeTestInfo(&state, E2EE_TEST_BOB).canEncrypt &&
		e2eeTestInfo(&state, E2EE_TEST_CAROL).canEncrypt,
		"expected both usable",
	)
	list(&state, bob, carol, .Current)
	assert(len(e2eeTestFetches) == 0, "expected nothing to fetch for keys that are known")
}

// The same without a pin: the list alone says "needs to update" (#260), "not set up" and, once
// the bundle is current, "not known yet"; the bundle is fetched when somebody needs it.
@(test)
testUserListDecidesForContactsWithoutAPin :: proc(t: ^testing.T) {
	e2eeTestBridgesBegin()
	defer e2eeTestBridgesEnd()
	defer free_all(context.temp_allocator)
	bob, carol := e2eeTestPeer(E2EE_TEST_BOB), e2eeTestPeer(E2EE_TEST_CAROL)
	state := e2eeTestState(bob, carol)
	defer State_deinit(&state)
	state.selected_server_id = E2EE_TEST_SERVER
	entry := common.UserSummary {
		id                = E2EE_TEST_BOB,
		nickname          = "bob",
		identityPublicKey = bob.publicKey,
	}
	steps := [?]struct {
		status:   common.EncryptionKeyStatus,
		expected: E2EEKeyState,
	}{{.Outdated, .Outdated}, {.None, .NotSetUp}, {.Outdated, .Outdated}, {.Current, .Unknown}}
	for step in steps {
		entry.encryptionKey = step.status
		testApplyUserList(&state, E2EE_TEST_SERVER, entry)
		assert(
			e2eeTestInfo(&state, E2EE_TEST_BOB).state == step.expected &&
			len(e2eeTestFetches) == 0,
			fmt.tprintf("expected %v for %v, got %v", step.expected, step.status,
				e2eeTestInfo(&state, E2EE_TEST_BOB).state),
		)
	}
	// With bob's conversation open, somebody needs it.
	entry.encryptionKey = .Outdated
	testApplyUserList(&state, E2EE_TEST_SERVER, entry)
	state.selected_dm_peer_id = E2EE_TEST_BOB
	entry.encryptionKey = .Current
	testApplyUserList(&state, E2EE_TEST_SERVER, entry)
	assert(e2eeTestFetchedOnly(E2EE_TEST_BOB), "expected the open conversation's key fetched")
}

// The safety number is the same on both sides, the dialog shows it in three rows, and Mark as
// verified persists.
@(test)
testVerifyDialogShowsTheSafetyNumberBothSidesSee :: proc(t: ^testing.T) {
	_ = t
	e2eeTestBridgesBegin()
	defer e2eeTestBridgesEnd()
	bob := e2eeTestPeer(E2EE_TEST_BOB)
	carol := e2eeTestPeer(E2EE_TEST_CAROL)
	state := e2eeTestState(bob, carol)
	defer State_deinit(&state)

	assert(
		!State_openVerifyDialog(&state, E2EE_TEST_SERVER, E2EE_TEST_SELF),
		"expected no dialog for yourself",
	)
	assert(State_openVerifyDialog(&state, E2EE_TEST_SERVER, E2EE_TEST_BOB), "expected a dialog")
	empty := buildVerifyDialogView(&state)
	assert(empty.visible && len(empty.safetyNumber) == 0, "expected no number before a key")
	e2eeTestReceive(&state, {e2eeTestBundle(bob)})

	view := buildVerifyDialogView(&state)
	selfKey, _ := common.identityPublicKeyFromHex(state.config.public_key)
	bobSide := common.formatSafetyNumber(common.computeSafetyNumber(bob.publicKey, selfKey))
	assert(
		view.safetyNumber == string(bobSide[:]),
		fmt.tprintf("expected bob's number %q, got %q", string(bobSide[:]), view.safetyNumber),
	)
	joined := strings.join(view.safetyNumberRows[:], " ", context.temp_allocator)
	assert(joined == view.safetyNumber, "expected the three rows to make up the number")
	for row in view.safetyNumberRows {
		assert(len(row) == 23, fmt.tprintf("expected four groups per row, got %q", row))
	}
	assert(
		view.markEnabled &&
		view.markLabel == "Mark as verified" &&
		strings.contains(view.title, "bob"),
		fmt.tprintf("expected Mark as verified for bob, got %v", view),
	)
	assert(State_verifyDialogMarkVerified(&state), "expected Mark as verified")
	verified := buildVerifyDialogView(&state)
	assert(
		!verified.markEnabled && verified.markLabel == "Verified",
		"expected the dialog to show Verified",
	)
	index := State_e2eeServerIndex(state, E2EE_TEST_SERVER)
	pin, _ := KeyStore_pin(&state.e2ee[index].store, E2EE_TEST_BOB)
	assert(pin.verified, "expected the pin to be marked verified")
	State_closeVerifyDialog(&state)
	assert(!buildVerifyDialogView(&state).visible, "expected the dialog closed")
}

// More than USER_KEYS_FETCH_MAX users go out in batches, without this account or repeats.
@(test)
testE2EEFetchesInBatches :: proc(t: ^testing.T) {
	_ = t
	e2eeTestBridgesBegin()
	defer e2eeTestBridgesEnd()
	bob := e2eeTestPeer(E2EE_TEST_BOB)
	carol := e2eeTestPeer(E2EE_TEST_CAROL)
	state := e2eeTestState(bob, carol)
	defer State_deinit(&state)

	ids := make([dynamic]int, 0, 140)
	defer delete(ids)
	append(&ids, E2EE_TEST_SELF, 0, E2EE_TEST_BOB, E2EE_TEST_BOB)
	for userID in 100 ..< 230 {
		append(&ids, userID)
	}
	requested := State_e2eeRequestUserKeys(&state, E2EE_TEST_SERVER, ids[:])
	assert(requested == 131, fmt.tprintf("expected 131 IDs requested, got %d", requested))
	assert(
		len(e2eeTestFetches) == 3 &&
		len(e2eeTestFetches[0]) == common.USER_KEYS_FETCH_MAX &&
		len(e2eeTestFetches[1]) == common.USER_KEYS_FETCH_MAX &&
		len(e2eeTestFetches[2]) == 3,
		fmt.tprintf("expected batches of 64, 64 and 3, got %d batches", len(e2eeTestFetches)),
	)
	for batch in e2eeTestFetches {
		assert(common.userKeysFetchIsValid(batch[:]), "expected every batch to be valid")
		for userID in batch {
			assert(userID != E2EE_TEST_SELF, "expected this account never fetched")
		}
	}
}

// #102: the server announces a new account with ServerUserUpdated before the account has
// published its key. That entry does not make it "not set up yet" (a send fetches the key
// first); the same flag for an account the directory already lists still does.
@(test)
testE2EENewAccountAnnouncedBeforeItsKeyIsStillFetched :: proc(t: ^testing.T) {
	_ = t
	e2eeTestBridgesBegin()
	defer e2eeTestBridgesEnd()
	bob := e2eeTestPeer(E2EE_TEST_BOB)
	carol := e2eeTestPeer(E2EE_TEST_CAROL)
	dave := e2eeTestPeer(4)
	state := e2eeTestState(bob, carol)
	defer State_deinit(&state)

	updated := ClientTransportRuntimeEvent {
		kind     = .UserUpdated,
		serverID = E2EE_TEST_SERVER,
		user     = {
			id = 4,
			nickname = strings.clone("dave"),
			isOnline = true,
			identityPublicKey = dave.publicKey,
		},
	}
	State_applyRuntimeEvent(&state, &updated)
	ClientTransportRuntimeEvent_deinit(&updated)
	assert(State_directoryHasUser(&state, E2EE_TEST_SERVER, 4), "expected dave added")
	info := e2eeTestInfo(&state, 4)
	assert(
		info.state == .Unknown && info.blockReason == .Pending,
		fmt.tprintf("expected dave's key to be fetched first, got %v", info),
	)

	known := ClientTransportRuntimeEvent {
		kind     = .UserUpdated,
		serverID = E2EE_TEST_SERVER,
		user     = {
			id = E2EE_TEST_CAROL,
			nickname = strings.clone("carol"),
			identityPublicKey = carol.publicKey,
		},
	}
	State_applyRuntimeEvent(&state, &known)
	ClientTransportRuntimeEvent_deinit(&known)
	info = e2eeTestInfo(&state, E2EE_TEST_CAROL)
	assert(info.state == .NotSetUp, fmt.tprintf("expected carol not set up, got %v", info))
}
