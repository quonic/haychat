package client

import "../common"
import "core:crypto/mlkem"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"

// One account with several computers and up to two servers between them, for the tests of what the
// computers tell each other (own_messages.odin, #86 MD6). The computers are whole clients. The
// servers are this file: they store messages, hand them out and answer as server/router_own_-
// devices.odin does, or do what a test tells them to. What they checked there is not checked again
// here (server/router_own_devices_test.odin).

OWN_TEST_ALICE :: 7
OWN_TEST_BOB :: 9
OWN_TEST_START_MS :: 1_000_000
// How far the clock moves in one step of OwnTestNet_run: the time that a message and its answer
// take.
@(private = "file")
STEP_MS :: 250

OwnTestServerID :: enum {
	A,
	B,
}
@(rodata)
ownTestServerIDs := [OwnTestServerID]int {
	.A = 41,
	.B = 42,
}

OwnTestComputer :: struct {
	name:     string,
	state:    State,
	device:   TestDevice,
	servers:  bit_set[OwnTestServerID], // that it is a member of
	online:   bit_set[OwnTestServerID],
	// Applied after the tick that they are the answer to.
	events:   [dynamic]ClientTransportRuntimeEvent,
	fetches:  [dynamic]int, // of whose keys
	// What its sessions have sent lately, as the servers count it.
	messages: [OwnTestServerID]OwnTestBucket,
	requests: [OwnTestServerID]OwnTestBucket,
	// The key store of a computer with files.
	dir:      string,
	// Has no thread. It is here for its lock, which every send has to hold.
	worker:   ClientNetworkWorker,
}

OwnTestBucket :: struct {
	spent: f64,
	atMS:  i64,
}

// RequestBucket_take of the server.
@(private = "file")
OwnTestBucket_take :: proc(bucket: ^OwnTestBucket, burst, perSecond: f64, nowMS: i64) -> bool {
	bucket.spent = max(bucket.spent - f64(nowMS - bucket.atMS) / 1_000 * perSecond, 0)
	bucket.atMS = nowMS
	if bucket.spent + 1 > burst {
		return false
	}
	bucket.spent += 1
	return true
}

// What a server has of a contact.
OwnTestContact :: struct {
	server:  OwnTestServerID,
	account: TestDeviceAccount,
	devices: []common.DeviceEntry, // on its list, if it has one
	list:    []u8,
	bundle:  common.UserKeyBundle,
}

// A message in a server's mailbox for one device.
OwnTestMail :: struct {
	server:   OwnTestServerID,
	id:       int,
	from, to: common.DevicePublicKeyBytes,
	urgent:   bool,
	envelope: []u8, // the whole one
	signer:   common.MessageSigner,
}

OwnTestNet :: struct {
	nowMS:      i64,
	stepMS:     i64,
	serverKeys: [OwnTestServerID]common.IdentityPublicKeyBytes,
	account:    TestDeviceAccount,
	privateKey: string,
	publicKey:  string,
	list:       []u8, // the account's newest
	listed:     u64, // when it was made
	computers:  [dynamic]^OwnTestComputer,
	contacts:   [dynamic]OwnTestContact,
	mail:       [dynamic]OwnTestMail,
	nextID:     int,
	// Messages that a server got, whatever it answered.
	sent:       int,
	sentBy:     map[string]int,
	confirmed:  int,
	// Messages that came too fast, and fetches and confirmations, which are dropped then.
	tooFast:    int,
	dropped:    int,
	fetched:    int,
	confirms:   int,
	// So many confirmations are lost whenever they come.
	losesNext:  int,
	// What a server answers instead of Stored, and for whom it says that there is no room.
	refusal:    common.OwnDeviceMessageResult,
	full:       [dynamic]common.DevicePublicKeyBytes,
	// There is room for urgent messages all the same.
	fullOfNews: bool,
	// It takes messages and says nothing.
	isSilent:   bool,
	// It does not answer who asks for the account's keys.
	hidesKeys:  bool,
	// It did so to somebody.
	hidKeys:    bool,
	// The key bundle that it has for this one has a wrong signature (until OwnTestNet_publish).
	spoiled:    common.DevicePublicKeyBytes,
	// It stores messages, and hands none out.
	holdsBack:  bool,
	missed:     bool,
	// Every bundle of a contact is newer than the last (OwnTestComputer_meet).
	met:        u64,
}

// Guarded by e2eeSendBridgeTestMutex.
@(private = "file")
theNet: ^OwnTestNet

OwnTestNet_begin :: proc(t: ^testing.T, net: ^OwnTestNet) {
	dmTestBegin(t)
	testing.cleanup(t, proc(_: rawptr) {
		theNet = nil
		ownMessageSendBridge = ClientServerTransport_sendOwnDeviceMessage
		ownMessagesFetchBridge = ClientServerTransport_fetchOwnDeviceMessages
		ownMessagesConfirmBridge = ClientServerTransport_confirmOwnDeviceMessages
		e2eeStoreListsBridge = ClientServerTransport_storeDeviceLists
	}, nil)
	theNet = (^OwnTestNet)(rawptr(net))
	ownMessageSendBridge = bridgeSend
	ownMessagesFetchBridge = bridgeFetch
	ownMessagesConfirmBridge = bridgeConfirm
	e2eeFetchBridge = bridgeFetchKeys
	e2eeFetchDigestsBridge = bridgeFetchDigests
	e2eeStoreListsBridge = bridgeStoreLists
	net.nowMS, net.stepMS = OWN_TEST_START_MS, STEP_MS
	for server in OwnTestServerID {
		_, net.serverKeys[server], _ = common.generateIdentityKeyPair()
	}
	net.account = testDeviceAccount(OWN_TEST_ALICE)
	net.privateKey = common.identityPrivateKeyToHex(net.account.first.privateKey)
	net.publicKey = common.identityPublicKeyToHex(TestDeviceAccount_key(net.account))
	net.listed = 2_000
}

OwnTestNet_end :: proc(net: ^OwnTestNet) {
	for computer in net.computers {
		OwnTestComputer_stop(computer)
		delete(computer.events)
		delete(computer.fetches)
		configTestRemovePathIfExists(computer.dir)
		free(computer)
	}
	for mail in net.mail {
		delete(mail.envelope)
	}
	delete(net.computers)
	delete(net.contacts)
	delete(net.mail)
	delete(net.sentBy)
	delete(net.full)
	delete(net.privateKey)
	delete(net.publicKey)
	free_all(context.temp_allocator)
}

@(private = "file")
OwnTestComputer_stop :: proc(computer: ^OwnTestComputer) {
	State_deinit(&computer.state)
	for &event in computer.events {
		ClientTransportRuntimeEvent_deinit(&event)
	}
	clear(&computer.events)
}

// The first computer has the account key. Every further one is added to the account's list, and all
// that are online hear of it. withFiles: its key stores and its own-messages.dat are on the disk.
OwnTestNet_add :: proc(
	net: ^OwnTestNet,
	name: string,
	servers := bit_set[OwnTestServerID]{.A},
	withFiles := false,
	online := true,
) -> ^OwnTestComputer {
	computer := new(OwnTestComputer)
	computer.name, computer.servers = name, servers
	if len(net.computers) == 0 {
		computer.device = net.account.first
		net.list = TestDeviceAccount_list(net.account, net.listed)
	} else {
		net.listed += 1
		computer.device = TestDeviceAccount_add(&net.account, net.listed)
		net.list = TestDeviceAccount_list(net.account, net.listed)
	}
	if withFiles {
		computer.dir = configTestCreateTempDir("haychat_own_messages")
	}
	known := make([dynamic]Server, 0, 2, context.temp_allocator)
	for server in servers {
		append(&known, testServer(ownTestServerIDs[server], net.serverKeys[server]))
	}
	state := testStateWithServers(slice.clone_to_dynamic(known[:]))
	common.wipeAndDeleteString(&state.config.private_key)
	delete(state.config.public_key)
	state.config.private_key = strings.clone(net.privateKey)
	state.config.public_key = strings.clone(net.publicKey)
	if len(net.computers) > 0 {
		Config_setDeviceKey(&state.config, computer.device.privateKey, computer.device.key)
	}
	testMoveEncryptionKey(&state)
	for &transport in state.serverTransports {
		transport.clientDeviceKey = computer.device.key
	}
	computer.state = state
	OwnTestComputer_prepare(net, computer)
	append(&net.computers, computer)
	if online {
		for server in servers {
			OwnTestComputer_connect(net, computer, server)
		}
	}
	return computer
}

@(private = "file")
OwnTestComputer_prepare :: proc(net: ^OwnTestNet, computer: ^OwnTestComputer) {
	state := &computer.state
	delete(state.keyStoreDir)
	state.keyStoreDir = strings.clone(computer.dir)
	state.e2eeNowOverrideMS = net.nowMS
	state.selected_server_id = 0
}

// The program ends and starts again. Without files it is another start of the same profile that
// knows nothing.
OwnTestComputer_restart :: proc(net: ^OwnTestNet, computer: ^OwnTestComputer) {
	config := Config_clone(computer.state.config)
	defer Config_deinit(&config)
	online := computer.online
	for server in online {
		OwnTestComputer_disconnect(net, computer, server)
	}
	OwnTestComputer_stop(computer)
	computer.state = State_initFromConfig(config)
	OwnTestComputer_prepare(net, computer)
	for server in online {
		OwnTestComputer_connect(net, computer, server)
	}
}

// It signs in, and everybody on the server hears of its keys and that it is online.
OwnTestComputer_connect :: proc(
	net: ^OwnTestNet,
	computer: ^OwnTestComputer,
	server: OwnTestServerID,
) {
	// The client asks its first questions as soon as it hears that it is signed in.
	computer.messages[server], computer.requests[server] = {}, {}
	computer.online += {server}
	testApplyConnectedAs(&computer.state, ownTestServerIDs[server], OWN_TEST_ALICE, false)
	OwnTestNet_tellKeys(net, server)
	OwnTestNet_tellOnline(net, server)
}

OwnTestComputer_disconnect :: proc(
	net: ^OwnTestNet,
	computer: ^OwnTestComputer,
	server: OwnTestServerID,
) {
	event := ClientTransportRuntimeEvent {
		kind     = .Disconnected,
		serverID = ownTestServerIDs[server],
	}
	State_applyRuntimeEvent(&computer.state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
	computer.online -= {server}
	OwnTestNet_tellOnline(net, server)
}

// As if the computer had told the others everything so many seconds earlier.
OwnTestNet_age :: proc(net: ^OwnTestNet, computer: ^OwnTestComputer, seconds: i64) {
	for &device in computer.state.ownMessages.devices {
		device.everythingAt -= seconds
	}
}

// ServerUserKeys of the account, with its newest list, to every computer on the server.
OwnTestNet_tellKeys :: proc(net: ^OwnTestNet, server: OwnTestServerID) {
	for computer in net.computers {
		if server in computer.online {
			event := OwnTestNet_keys(net, server)
			State_applyRuntimeEvent(&computer.state, &event)
			ClientTransportRuntimeEvent_deinit(&event)
		}
	}
}

@(private = "file")
OwnTestNet_keys :: proc(
	net: ^OwnTestNet,
	server: OwnTestServerID,
) -> ClientTransportRuntimeEvent {
	event := ClientTransportRuntimeEvent {
		kind     = .UserKeysReceived,
		serverID = ownTestServerIDs[server],
	}
	for computer in net.computers {
		if server in computer.servers && OwnTestNet_isActive(net, computer.device.key) {
			append(&event.userKeys, OwnTestNet_bundle(net, server, computer))
		}
	}
	append(&event.userDeviceLists, common.UserDeviceList{OWN_TEST_ALICE, slice.clone(net.list)})
	return event
}

// The server's bundle of one of the account's computers.
@(private = "file")
OwnTestNet_bundle :: proc(
	net: ^OwnTestNet,
	server: OwnTestServerID,
	computer: ^OwnTestComputer,
) -> common.UserKeyBundle {
	bundle, ok := Config_deviceKeyBundle(
		computer.state.config,
		net.serverKeys[server],
		testListNames(net.list),
	)
	assert(ok, "expected the computer's bundle")
	if computer.device.key == net.spoiled {
		bundle.createdAt += 1
	}
	return common.UserKeyBundle_fromDeviceKeyBundle(
		bundle,
		TestDeviceAccount_key(net.account),
		OWN_TEST_ALICE,
	)
}

// The computer publishes its keys. As the real one does with a bundle that it did not have
// (server/router_encryption_keys.odin), the server tells everybody (ServerUserKeyChanged).
OwnTestNet_publish :: proc(
	net: ^OwnTestNet,
	server: OwnTestServerID,
	computer: ^OwnTestComputer,
) {
	if net.spoiled == computer.device.key {
		net.spoiled = {}
	}
	event := ClientTransportRuntimeEvent {
		kind     = .UserKeyChanged,
		serverID = ownTestServerIDs[server],
		userKey  = OwnTestNet_bundle(net, server, computer),
	}
	for other in net.computers {
		if server in other.online {
			State_applyRuntimeEvent(&other.state, &event)
		}
	}
}

@(private = "file")
OwnTestNet_isActive :: proc(net: ^OwnTestNet, deviceKey: common.DevicePublicKeyBytes) -> bool {
	buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
	accountKey := TestDeviceAccount_key(net.account)
	for device in common.activeDevices(accountKey, net.account.devices[:], &buffer) {
		if device.deviceKey == deviceKey {
			return true
		}
	}
	return false
}

// ServerAccountDevices to every computer on the server.
@(private = "file")
OwnTestNet_tellOnline :: proc(net: ^OwnTestNet, server: OwnTestServerID) {
	for reader in net.computers {
		if server not_in reader.online {
			continue
		}
		event := ClientTransportRuntimeEvent {
			kind     = .AccountDevicesReceived,
			serverID = ownTestServerIDs[server],
		}
		for computer in net.computers {
			if server in computer.servers {
				append(
					&event.accountDevices,
					common.AccountDevice{computer.device.key, 20_000, server in computer.online},
				)
			}
		}
		State_applyRuntimeEvent(&reader.state, &event)
		ClientTransportRuntimeEvent_deinit(&event)
	}
}

// Lets ms pass on every computer, with everything that they send meanwhile.
OwnTestNet_run :: proc(net: ^OwnTestNet, ms: i64) {
	for until := net.nowMS + ms; net.nowMS < until; {
		net.nowMS += net.stepMS
		for computer in net.computers {
			computer.state.e2eeNowOverrideMS = net.nowMS
			// A new key ends the sessions, and that would stop the worker, which has no thread.
			State_ownDevicesTick(&computer.state)
			OwnTestNet_followKey(net, computer)
		}
		for computer in net.computers {
			computer.state.networkWorker = &computer.worker
			State_e2eeTick(&computer.state)
			computer.state.networkWorker = nil
		}
		for computer in net.computers {
			events := computer.events
			computer.events = nil
			for &event in events {
				State_applyRuntimeEvent(&computer.state, &event)
				ClientTransportRuntimeEvent_deinit(&event)
			}
			delete(events)
			for e2ee in computer.state.e2ee {
				// A question without an answer holds up all later ones for keys, for a time that
				// grows and is random in part (e2ee_retry.odin). The real server answers each one.
				assert(
					net.hidKeys || e2ee.keyRetry.failures == 0,
					"expected this file to answer every question for keys",
				)
			}
		}
	}
}

// If the computer has another key to sign with than before, the account has got its passphrase: the
// servers get the list that says so, delete what was by the old key or for it, and let the computer
// in with the new one.
@(private = "file")
OwnTestNet_followKey :: proc(net: ^OwnTestNet, computer: ^OwnTestComputer) {
	own := computer.state.config.device
	if !own.isSet || own.publicKey == computer.device.key {
		return
	}
	lists := Config_deviceListBytes(computer.state.config)
	assert(len(lists) == 1, "expected the one list that the computer made")
	net.list = slice.clone(lists[0], context.temp_allocator)
	clear(&net.account.devices)
	append(&net.account.devices, ..State_ownDeviceLists(&computer.state).devices[:])
	#reverse for mail, index in net.mail {
		if mail.from == computer.device.key || mail.to == computer.device.key {
			delete(mail.envelope)
			ordered_remove(&net.mail, index)
		}
	}
	computer.device = {own.privateKey, own.publicKey}
	for &event in computer.events {
		ClientTransportRuntimeEvent_deinit(&event)
	}
	clear(&computer.events)
	for server in computer.online {
		OwnTestComputer_connect(net, computer, server)
	}
}

// ── What the servers do ──────────────────────────────────────────

@(private = "file")
senderOf :: proc(transport: ^ClientServerTransport) -> (^OwnTestComputer, OwnTestServerID, bool) {
	for computer in theNet.computers {
		for &other in computer.state.serverTransports {
			if &other == transport {
				// The network's thread seals and sends on the same connection.
				assert(
					computer.state.networkWorker == nil ||
					!sync.mutex_try_lock(&computer.worker.mutex),
					"expected the send to hold the network worker's lock",
				)
				for id, server in ownTestServerIDs {
					if id == transport.serverID {
						return computer, server, server in computer.online
					}
				}
			}
		}
	}
	return nil, .A, false
}

@(private = "file")
bridgeFetchKeys :: proc(transport: ^ClientServerTransport, userIDs: []int) -> bool {
	computer, server, online := senderOf(transport)
	if !online {
		return false
	}
	append(&computer.fetches, ..userIDs)
	answer := ClientTransportRuntimeEvent {
		kind     = .UserKeysReceived,
		serverID = transport.serverID,
	}
	for userID in userIDs {
		if userID == OWN_TEST_ALICE {
			if !theNet.hidesKeys {
				append(&computer.events, OwnTestNet_keys(theNet, server))
			}
			theNet.hidKeys ||= theNet.hidesKeys
		} else if contact := OwnTestNet_contact(theNet, server, userID); contact == nil {
			append(&answer.missingUserIDs, userID)
		} else {
			append(&answer.userKeys, contact.bundle)
			if contact.list != nil {
				list := common.UserDeviceList{userID, slice.clone(contact.list)}
				append(&answer.userDeviceLists, list)
			}
		}
	}
	bridgeAnswer(computer, answer)
	return true
}

// Every client asks for these at sign-in.
@(private = "file")
bridgeFetchDigests :: proc(transport: ^ClientServerTransport, userIDs: []int) -> bool {
	net := theNet
	computer, server, online := senderOf(transport)
	if !online {
		return false
	}
	answer := ClientTransportRuntimeEvent {
		kind     = .UserKeyDigestsReceived,
		serverID = transport.serverID,
	}
	for userID in userIDs {
		if userID == OWN_TEST_ALICE {
			if net.hidesKeys {
				net.hidKeys = true
				continue
			}
			bundles := make([dynamic]common.UserKeyBundle, 0, 4, context.temp_allocator)
			for other in net.computers {
				if server in other.servers && OwnTestNet_isActive(net, other.device.key) {
					append(&bundles, OwnTestNet_bundle(net, server, other))
				}
			}
			append(
				&answer.userKeyDigests,
				testAccountDigest(net.account, net.account.devices[:], ..bundles[:]),
			)
		} else if contact := OwnTestNet_contact(net, server, userID); contact == nil {
			append(&answer.missingUserIDs, userID)
		} else {
			append(
				&answer.userKeyDigests,
				testAccountDigest(contact.account, contact.devices, contact.bundle),
			)
		}
	}
	bridgeAnswer(computer, answer)
	return true
}

// ClientStoreDeviceLists: the server says that it has the lists now, and forgets them.
@(private = "file")
bridgeStoreLists :: proc(
	transport: ^ClientServerTransport,
	lists: [][]u8,
	bundle: Maybe(common.DeviceKeyBundle),
) -> bool {
	computer, server, online := senderOf(transport)
	if !online {
		return false
	}
	entries: [common.DEVICES_EVER_MAX]common.DeviceEntry
	list, err := common.decodeDeviceList(lists[0], entries[:])
	assert(err == .None, "expected a device list")
	userID := OWN_TEST_ALICE
	for contact in theNet.contacts {
		if contact.server == server && TestDeviceAccount_key(contact.account) == list.accountKey {
			userID = contact.account.userID
		}
	}
	answer := ClientTransportRuntimeEvent {
		kind              = .DeviceListsReceived,
		serverID          = transport.serverID,
		peerUserID        = userID,
		deviceListsResult = .Stored,
	}
	append(&computer.events, answer)
	return true
}

// Nothing in it: the server does not answer.
@(private = "file")
bridgeAnswer :: proc(computer: ^OwnTestComputer, answer: ClientTransportRuntimeEvent) {
	if len(answer.userKeys) + len(answer.userKeyDigests) + len(answer.missingUserIDs) > 0 {
		append(&computer.events, answer)
	}
}

@(private = "file")
OwnTestNet_contact :: proc(
	net: ^OwnTestNet,
	server: OwnTestServerID,
	userID: int,
) -> ^OwnTestContact {
	for &contact in net.contacts {
		if contact.server == server && contact.account.userID == userID {
			return &contact
		}
	}
	return nil
}

@(private = "file")
bridgeSend :: proc(
	transport: ^ClientServerTransport,
	payload: common.ClientOwnDeviceMessagePayload,
) -> bool {
	net := theNet
	sender, server, online := senderOf(transport)
	if !online {
		return false
	}
	net.sent += 1
	net.sentBy[sender.name] += 1
	envelope, err := common.checkEnvelopeV3Structure(payload.envelope)
	assert(
		err == .None &&
		len(payload.envelope) <= common.OWN_DEVICE_ENVELOPE_MAX_BYTES &&
		envelope.wrapCount > 0,
		fmt.tprintf("expected a whole message, got %v", err),
	)
	if net.isSilent {
		return true
	}
	answer := common.ServerOwnDeviceMessageResultPayload {
		number = payload.number,
		result = net.refusal,
	}
	if !OwnTestBucket_take(
		&sender.messages[server],
		common.OWN_DEVICE_MESSAGES_BURST,
		common.OWN_DEVICE_MESSAGES_PER_SECOND,
		net.nowMS,
	) {
		net.tooFast += 1
		answer.result = .TooFast
	}
	recipients := make([dynamic]^OwnTestComputer, 0, 4, context.temp_allocator)
	for index in 0 ..< envelope.wrapCount {
		keyID := common.envelopeV3WrapKeyID(common.envelopeV3Wrap(envelope.wraps, index))
		found := false
		for computer in net.computers {
			if computer != sender &&
			   Config_encryptionKeyID(computer.state.config) == keyID &&
			   server in computer.servers &&
			   OwnTestNet_isActive(net, computer.device.key) {
				append(&recipients, computer)
				found = true
				if slice.contains(net.full[:], computer.device.key) &&
				   !(net.fullOfNews && payload.urgent) &&
				   answer.result != .TooFast {
					append(&answer.full, computer.device.key)
					answer.result = .MailboxFull
				}
			}
		}
		if !found && answer.result == .Stored {
			answer.result = .OutdatedKeys
		}
	}
	append(
		&sender.events,
		ClientTransportRuntimeEvent {
			kind = .OwnMessageAnswered,
			serverID = transport.serverID,
			ownMessageAnswer = answer,
		},
	)
	if answer.result != .Stored {
		return true
	}
	net.nextID += 1
	for computer in recipients {
		mail := OwnTestMail {
			server   = server,
			id       = net.nextID,
			from     = sender.device.key,
			to       = computer.device.key,
			urgent   = payload.urgent,
			envelope = slice.clone(payload.envelope),
			signer   = payload.signer,
		}
		append(&net.mail, mail)
		if server in computer.online && !net.holdsBack {
			OwnTestNet_handOut(net, computer, server, {mail})
		}
	}
	return true
}

// ServerOwnDeviceMessages to a computer, whatever a server would have checked.
OwnTestNet_handOut :: proc(
	net: ^OwnTestNet,
	computer: ^OwnTestComputer,
	server: OwnTestServerID,
	mail: []OwnTestMail,
	isPage := false,
	hasMore := false,
) {
	event := ClientTransportRuntimeEvent {
		kind = .OwnMessagesReceived,
		serverID = ownTestServerIDs[server],
		ownMessages = {isPage = isPage, hasMore = hasMore, missed = isPage && net.missed},
	}
	for letter in mail {
		message := common.OwnDeviceMessage {
			id       = letter.id,
			envelope = slice.clone(letter.envelope),
			signer   = letter.signer,
		}
		testFillWrap(
			&computer.state,
			ownTestServerIDs[server],
			letter.signer,
			&message.envelope,
			&message.ownWrap,
		)
		append(&event.ownMessages.messages, message)
	}
	append(&computer.events, event)
}

@(private = "file")
takesRequest :: proc(computer: ^OwnTestComputer, server: OwnTestServerID) -> bool {
	takes := OwnTestBucket_take(
		&computer.requests[server],
		common.OWN_DEVICE_REQUESTS_BURST,
		common.OWN_DEVICE_REQUESTS_PER_SECOND,
		theNet.nowMS,
	)
	theNet.dropped += int(!takes)
	return takes
}

@(private = "file")
bridgeFetch :: proc(transport: ^ClientServerTransport, afterID: int) -> bool {
	net := theNet
	computer, server, online := senderOf(transport)
	if !online {
		return false
	}
	net.fetched += 1
	if !takesRequest(computer, server) {
		return true
	}
	page := make([dynamic]OwnTestMail, 0, 8, context.temp_allocator)
	hasMore := false
	if !net.holdsBack {
		for mail in net.mail {
			if mail.server != server || mail.to != computer.device.key || mail.id <= afterID {
				continue
			}
			if len(page) == common.OWN_DEVICE_MESSAGES_PAGE_MAX {
				hasMore = true
				break
			}
			append(&page, mail)
		}
	}
	OwnTestNet_handOut(net, computer, server, page[:], true, hasMore)
	return true
}

@(private = "file")
bridgeConfirm :: proc(transport: ^ClientServerTransport, ids: []int, missed: bool) -> bool {
	net := theNet
	computer, server, online := senderOf(transport)
	if !online {
		return false
	}
	assert(len(ids) <= common.OWN_DEVICE_CONFIRMED_MAX && (len(ids) > 0 || missed), "a request")
	net.confirms += 1
	if !takesRequest(computer, server) {
		return true
	}
	if net.losesNext > 0 {
		net.losesNext -= 1
		return true
	}
	#reverse for mail, index in net.mail {
		if mail.server == server &&
		   mail.to == computer.device.key &&
		   slice.contains(ids, mail.id) {
			delete(mail.envelope)
			ordered_remove(&net.mail, index)
			net.confirmed += 1
		}
	}
	net.missed &&= !missed
	return true
}

// ── What a test looks at ─────────────────────────────────────────

// The user says on each of the computers that it was them who set the passphrase.
OwnTestNet_agree :: proc(computers: ..^OwnTestComputer, loc := #caller_location) {
	for computer in computers {
		offeredKeyTestAnswer(&computer.state, true, loc)
	}
}

// Answers the question about the passphrase that waits, as the notice does.
offeredKeyTestAnswer :: proc(state: ^State, isMine: bool, loc := #caller_location) {
	offered, answer := Config_offeredKey(state.config)
	assert(answer == .Open, "expected the question", loc)
	change: DeviceChange
	if isMine {
		buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
		device, _ := State_offeredKeyDevice(state, offered, State_activeDevices(state, &buffer))
		change = State_offeredKeyWasMine(state, offered, device)
	} else {
		change = State_answerOfferedKey(state, offered, false)
	}
	assert(change == .Done, "expected the answer kept", loc)
}

// The messages that wait for the computer.
OwnTestNet_waiting :: proc(net: ^OwnTestNet, computer: ^OwnTestComputer) -> (count: int) {
	for mail in net.mail {
		count += int(mail.to == computer.device.key)
	}
	return count
}

// The account of a contact, with one device.
ownTestContact :: proc(userID: int) -> TestDeviceAccount {
	return testDeviceAccount(userID)
}

// The computer hears of a contact's keys from the server, and pins them. Whoever asks the server
// for them gets them too.
OwnTestComputer_meet :: proc(
	net: ^OwnTestNet,
	computer: ^OwnTestComputer,
	server: OwnTestServerID,
	contact: TestDeviceAccount,
	lists: ..[]u8,
) {
	event := ClientTransportRuntimeEvent {
		kind     = .UserKeysReceived,
		serverID = ownTestServerIDs[server],
	}
	entry := OwnTestNet_contact(net, server, contact.userID)
	if entry == nil {
		append(&net.contacts, OwnTestContact{server = server})
		entry = &net.contacts[len(net.contacts) - 1]
	}
	entry.account = contact
	entry.bundle = testBundleOf(
		contact,
		contact.first,
		net.serverKeys[server],
		1_500 + net.met,
		..lists,
	)
	if len(lists) > 0 {
		entry.devices = slice.clone(contact.devices[:], context.temp_allocator)
		entry.list = lists[len(lists) - 1]
	}
	append(&event.userKeys, entry.bundle)
	net.met += 1
	for list in lists {
		append(&event.userDeviceLists, common.UserDeviceList{contact.userID, slice.clone(list)})
	}
	State_applyRuntimeEvent(&computer.state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

OwnTestComputer_pin :: proc(
	net: ^OwnTestNet,
	computer: ^OwnTestComputer,
	server: OwnTestServerID,
	userID: int,
) -> ^KeyPin {
	e2ee := State_e2eeOfServerKey(&computer.state, net.serverKeys[server])
	if e2ee == nil {
		return nil
	}
	pin, _ := KeyStore_pin(&e2ee.store, userID)
	return pin
}

// A message as the computer from would send it to the others, but with these items and as said at
// saidAt (Unix milliseconds). It is in no mailbox. The envelope is temporary.
OwnTestNet_say :: proc(
	net: ^OwnTestNet,
	from: ^OwnTestComputer,
	server: OwnTestServerID,
	items: []common.OwnItem,
	saidAt: u64 = 1_900_000_000_000,
	loc := #caller_location,
) -> OwnTestMail {
	state := &from.state
	serverID := ownTestServerIDs[server]
	plaintext: [common.OWN_DEVICE_PLAINTEXT_MAX_BYTES]u8
	writer := common.ownItemsWriter(plaintext[:], saidAt)
	for item in items {
		assert(common.OwnItemsWriter_add(&writer, item), "expected the items to fit", loc)
	}
	recipients := make([dynamic]common.EnvelopeRecipient, 0, 4, context.temp_allocator)
	for computer in net.computers {
		if computer != from && OwnTestNet_isActive(net, computer.device.key) {
			keyPair, bundle, ok := Config_encryptionKey(computer.state.config)
			common.EncryptionKeyPair_wipe(&keyPair)
			assert(ok, "expected the computer's encryption key", loc)
			kemKey := new(mlkem.Encapsulation_Key, context.temp_allocator)
			kemOK := common.kemPublicKeyParse(bundle.kemAlgorithm, bundle.kemPublicKey, kemKey)
			assert(kemOK, "expected its ML-KEM key", loc)
			append(
				&recipients,
				common.EnvelopeRecipient{OWN_TEST_ALICE, bundle.encryptionPublicKey, kemKey},
			)
		}
	}
	signingKey, problem := State_messageSigningKey(state, serverID)
	defer MessageSigningKey_wipe(&signingKey)
	assert(len(problem) == 0, problem, loc)
	envelope := make(
		[]u8,
		common.sealedEnvelopeV3Size(writer.length, len(recipients)),
		context.temp_allocator,
	)
	n, err := common.sealOwnDeviceMessage(
		{net.serverKeys[server], TestDeviceAccount_key(net.account), from.device.key},
		common.OwnItemsWriter_plaintext(writer),
		recipients[:],
		signingKey,
		envelope,
	)
	assert(err == .None, fmt.tprintf("expected the message sealed, got %v", err), loc)
	net.nextID += 1
	return {
		server = server,
		id = net.nextID,
		from = from.device.key,
		envelope = envelope[:n],
		signer = common.MessageSigningKey_signer(signingKey),
	}
}

// The item for a contact, as KeyPin_ownContact and the server's lists make it. Temporary.
ownTestContactItem :: proc(contact: common.OwnContact, lists: ..[]u8) -> common.OwnItem {
	buffer := make([]u8, OWN_TOLD_MAX_BYTES, context.temp_allocator)
	content, listed := common.encodeOwnContact(contact, lists, buffer)
	assert(content != nil && listed == len(lists), "expected the contact to fit")
	return {.Contact, content}
}
