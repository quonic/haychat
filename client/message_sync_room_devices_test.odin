package client

import "../common"
import "core:slice"
import "core:testing"

// The message sync in encrypted rooms whose members have several computers (#85 F2 with #86 MD4,
// protocol 55): what the member log settles for good, and what waits for a device list, a log entry
// or a wrap that may still come. Bob's tower has its profile on the disk and syncs a room that
// nobody opened (room_net_test.odin, message_sync_state_test.odin).

@(private = "file")
SERVER :: ROOM_CHAIN_TEST_SERVER
@(private = "file")
ROOM :: ROOM_CHAIN_TEST_ROOM
@(private = "file")
ALICE :: ROOM_CHAIN_TEST_ALICE
@(private = "file")
KEY :: SYNC_TEST_ROOM
@(private = "file")
HOUR_SECONDS :: 60 * 60

@(private = "file")
Test :: struct {
	using net: RoomNet,
	root:      string,
	server:    ^SyncTestServer,
	nowMS:     i64,
	tower:     ^State,
	lists:     [dynamic][]u8, // Those that the log's entries name
}

@(private = "file")
begin :: proc(
	t: ^testing.T,
	test: ^Test,
	name: string,
	history := common.RoomLogHistoryVisibility.FromJoin,
) {
	roomNetBegin(t, &test.net, history)
	test.root = configTestCreateTempDir(name)
	test.nowMS = 1_000_000
	test.server = syncTestServerBegin(t, SERVER)
	test.tower = &test.computers[.Tower]
	test.lists = make([dynamic][]u8, context.temp_allocator)
	append(&test.lists, test.aliceList, test.bobList)
}

@(private = "file")
end :: proc(test: ^Test) {
	SyncTestServer_deinit(test.server)
	roomNetEnd(&test.net)
	configTestRemovePathIfExists(test.root)
}

// Starts the tower from its profile, without the chains, and signs it in: everybody's keys, the
// room, and its log up to version.
@(private = "file")
signIn :: proc(test: ^Test, version := ROOM_NET_EPOCH) {
	clear(&test.tower.e2ee[0].store.roomChains)
	State_e2eeSaveStore(test.tower, &test.tower.e2ee[0])
	cacheTestStart(test.tower, test.root)
	clear(&test.server.questions)
	test.tower.e2eeNowOverrideMS = test.nowMS
	State_messageSyncConnected(test.tower, SERVER, test.server.historyID)
	roomChainTestListRoom(test.tower, len(test.log), lastChangeID = test.server.newest)
	roomNetKeys(&test.net, test.tower)
	roomNetForget(&test.net)
	hearLog(test, version, ..test.lists[:])
	// Listing it selected it.
	test.tower.selected_channel_id = 0
}

// The log's entries that the tower does not have, up to version, with lists.
@(private = "file")
hearLog :: proc(test: ^Test, version: int, lists: ..[]u8) {
	after := 0
	if verified := State_roomLogVerified(test.tower, SERVER, ROOM); verified != nil {
		after = verified.version
	}
	event := ClientTransportRuntimeEvent {
		kind            = .RoomLogReceived,
		serverID        = SERVER,
		roomID          = ROOM,
		logAfterVersion = after,
		logHeadVersion  = len(test.log),
	}
	for entry in test.log[after:version] {
		append(&event.logEntries, slice.clone(entry))
	}
	for list in lists {
		append(&event.logLists, slice.clone(list))
	}
	roomChainTestApply(test.tower, &event)
}

// The server has a sealed message. Returns its change number.
@(private = "file")
add :: proc(test: ^Test, sent: RoomChainTestSent) -> int {
	test.nextID += 1
	return syncTestAdd(
		test.server,
		KEY,
		{
			kind = .Message,
			messageId = test.nextID,
			senderId = sent.userID,
			clientMessageId = sent.request.clientMessageID,
			timestamp = CACHE_TEST_TIME,
			sealed = sent.request.bytes,
		},
	)
}

// The same for text as an edit of the message that came as change original, made like roomNetSeal
// makes a message.
@(private = "file")
addEdit :: proc(
	test: ^Test,
	original: int,
	chain: RoomNetChain,
	index: u32,
	signedAs: Maybe(common.MessageSigningKey) = nil,
) -> int {
	message := test.server.items[original - 1].item
	sent := roomNetSeal(
		&test.net,
		chain,
		index,
		"edited",
		replaces = message.clientMessageId,
		signedAs = signedAs,
	)
	test.nextID += 1
	return syncTestAdd(
		test.server,
		KEY,
		{
			kind = .Edit,
			messageId = message.messageId,
			senderId = sent.userID,
			clientMessageId = message.clientMessageId,
			edit = {
				id = test.nextID,
				clientMessageId = sent.request.clientMessageID,
				timestamp = CACHE_TEST_TIME,
				sealed = sent.request.bytes,
			},
		},
	)
}

// The tower is signed in for hours, in steps as long as the client counts.
@(private = "file")
staySignedIn :: proc(test: ^Test, seconds: i64) {
	for _ in 0 ..< seconds * 1000 / MESSAGE_SYNC_COUNT_GAP_MAX_MS {
		test.nowMS += MESSAGE_SYNC_COUNT_GAP_MAX_MS
		test.tower.e2eeNowOverrideMS = test.nowMS
		State_messageSyncTick(test.tower)
		if syncTestAnswerOne(test.tower, test.server) {
			cacheTestPump(test.tower)
		}
	}
	syncTestRun(test.tower, test.server)
}

@(private = "file")
expectWaits :: proc(
	t: ^testing.T,
	test: ^Test,
	wait: MessageSyncWait,
	count: int,
	loc := #caller_location,
) {
	conversation := syncTestConversation(test.tower, KEY)
	testing.expect_value(t, len(conversation.open), count, loc = loc)
	for open in conversation.open {
		testing.expect_value(t, open.wait, wait, loc = loc)
	}
}

@(private = "file")
expectCounts :: proc(
	t: ^testing.T,
	test: ^Test,
	messages, edits: int,
	loc := #caller_location,
) {
	counts := syncTestRoomCounts(test.tower)
	testing.expect_value(t, counts.messages, messages, loc = loc)
	testing.expect_value(t, counts.edits, edits, loc = loc)
}

// The key with which alice's laptop or a new device of hers signs, naming lists.
@(private = "file")
signingKey :: proc(test: ^Test, device: TestDevice, lists: ..[]u8) -> common.MessageSigningKey {
	return {device.privateKey, TestDeviceAccount_key(test.alice), testListNames(..lists)}
}

// By devices that the log did not have at the epoch: before it had the laptop, after the laptop was
// removed, and a tablet it never had, which nobody here knows. No list and no key makes them right
// later, so the sync is done with them, asks for no key and tells the server to let them go.
@(test)
testMessageSyncRoomIsDoneWithWhatTheLogRefuses :: proc(t: ^testing.T) {
	test: Test
	begin(t, &test, "hc85_sync_room_not_in_log")
	defer end(&test)
	roomNetRemoveLaptop(&test.net)
	roomNetAppend(&test.net, .SetDevices, test.alice, test.aliceList)
	append(&test.lists, test.aliceList)
	tablet := testDevice()
	byTablet := signingKey(&test, tablet, test.aliceList)
	good := roomNetChain(.Desktop, ROOM_NET_EPOCH + 1)
	first := add(&test, roomNetSeal(&test.net, good, 0, "from the desktop"))
	for epoch in ([]int{ROOM_NET_LAPTOP_EPOCH - 1, ROOM_NET_EPOCH + 1}) {
		chain := roomNetChain(.Laptop, epoch)
		add(&test, roomNetSeal(&test.net, chain, 0, "not then"))
		addEdit(&test, first, chain, 1)
	}
	unknown := roomNetChain(.Desktop, ROOM_NET_EPOCH + 1)
	add(&test, roomNetSeal(&test.net, unknown, 0, "who?", signedAs = byTablet))
	last := addEdit(&test, first, unknown, 1, byTablet)

	signIn(&test, ROOM_NET_EPOCH + 1)
	roomNetHold(&test.net, .Tower, good)
	syncTestRun(test.tower, test.server)
	expectWaits(t, &test, .None, 0)
	syncTestExpectStored(t, test.tower, last, last, key = KEY)
	testing.expect_value(t, len(syncTestConversation(test.tower, KEY).leftBehind), 0)
	expectCounts(t, &test, 1, 0)
	testing.expect_value(t, len(roomChainTestOfKind(.RequestKey)), 0)
}

// Alice's laptop, which the log has, signs with a device list that bob does not have: her account
// may have removed it with that one. Its messages wait, however often the server says nothing new
// of her, and are left behind after a day, never done with. With the list they are read again.
@(test)
testMessageSyncRoomWaitsForADeviceList :: proc(t: ^testing.T) {
	test: Test
	begin(t, &test, "hc85_sync_room_list")
	defer end(&test)
	account := test.alice
	TestDeviceAccount_add(&account, 1_700)
	newer := TestDeviceAccount_list(account, 1_700)
	byLaptop := signingKey(&test, test.laptop, test.aliceList, newer)
	chain := roomNetChain(.Laptop)
	first := add(&test, roomNetSeal(&test.net, chain, 0, "on the laptop", signedAs = byLaptop))
	last := addEdit(&test, first, chain, 1, byLaptop)

	signIn(&test)
	roomNetHold(&test.net, .Tower, chain)
	syncTestRun(test.tower, test.server)
	expectWaits(t, &test, .Device, 2)
	alice := ServerE2EEState_user(&test.tower.e2ee[0], ALICE)
	testing.expect(t, alice.listsFetching, "expected the server asked for the list")
	// It does not have it, and nothing new to say of her.
	for _ in 0 ..< 2 {
		testApplyDeviceLists(test.tower, SERVER, ALICE)
		roomNetKeys(&test.net, test.tower)
		syncTestRun(test.tower, test.server)
		expectWaits(t, &test, .Device, 2)
		syncTestExpectStored(t, test.tower, 0, 0, key = KEY)
	}
	staySignedIn(&test, 26 * HOUR_SECONDS)
	syncTestExpectStored(t, test.tower, last, 0, key = KEY)
	conversation := syncTestConversation(test.tower, KEY)
	if testing.expect_value(t, len(conversation.leftBehind), 1) {
		testing.expect_value(t, conversation.leftBehind[0].count, 2)
	}
	expectCounts(t, &test, 0, 0)

	testApplyDeviceLists(test.tower, SERVER, ALICE, newer)
	syncTestRun(test.tower, test.server)
	syncTestExpectStored(t, test.tower, last, last, key = KEY)
	expectCounts(t, &test, 1, 1)
}

// There was no pin of alice when the log was read, and the server then tells of her desktop only.
// The log had her laptop, so its messages wait for the server to say more, and are not taken for a
// stranger's.
@(test)
testMessageSyncRoomWaitsForADeviceOfItsLog :: proc(t: ^testing.T) {
	test: Test
	begin(t, &test, "hc85_sync_room_no_pin_device")
	defer end(&test)
	chain := roomNetChain(.Laptop)
	first := add(&test, roomNetSeal(&test.net, chain, 0, "from the laptop"))
	last := addEdit(&test, first, chain, 1)
	signIn(&test)
	roomNetHold(&test.net, .Tower, chain)
	pins := &test.tower.e2ee[0].store.pins
	for &pin in pins {
		KeyPin_deinit(&pin)
	}
	clear(pins)
	syncTestRun(test.tower, test.server)
	expectWaits(t, &test, .Device, 2)
	desktop := roomChainTestBundle(&test.computers[.Desktop], ALICE)
	for _ in 0 ..< 2 {
		roomChainTestAnswer(test.tower, ALICE, {desktop})
		syncTestRun(test.tower, test.server)
		expectWaits(t, &test, .Device, 2)
		syncTestExpectStored(t, test.tower, 0, 0, key = KEY)
	}
	alice := ServerE2EEState_user(&test.tower.e2ee[0], ALICE)
	testing.expect_value(t, len(alice.unknownSigners), 1)

	roomNetKeys(&test.net, test.tower)
	syncTestRun(test.tower, test.server)
	syncTestExpectStored(t, test.tower, last, last, key = KEY)
	expectCounts(t, &test, 1, 1)
}

// Alice's tablet, which is new. The log's last entry adds it and names a device list that bob does
// not have, and the tablet wrote a message and an edit of it (the changes first and last) after it.
@(private = "file")
Tablet :: struct {
	device:      TestDevice,
	list:        []u8,
	signs:       common.MessageSigningKey,
	chain:       RoomNetChain, // Kept with the desktop's, since the tablet has no client here
	first, last: int,
}

@(private = "file")
TABLET_EPOCH :: ROOM_NET_EPOCH + 1

@(private = "file")
addTablet :: proc(test: ^Test) -> (tablet: Tablet) {
	account := test.alice
	tablet.device = TestDeviceAccount_add(&account, 1_700)
	tablet.list = TestDeviceAccount_list(account, 1_700)
	desktop := &test.computers[.Desktop]
	entry := roomChainTestServerEntry(desktop, .SetDevices, account, tablet.list)
	append(&test.log, entry)
	roomChainTestAppend(entry, tablet.list, desktop)
	tablet.signs = signingKey(test, tablet.device, tablet.list)
	tablet.chain = roomNetChain(.Desktop, TABLET_EPOCH)
	sent := roomNetSeal(&test.net, tablet.chain, 0, "from the tablet", signedAs = tablet.signs)
	tablet.first = add(test, sent)
	tablet.last = addEdit(test, tablet.first, tablet.chain, 1, tablet.signs)
	return tablet
}

// The tower gets the envelope of the tablet's chain.
@(private = "file")
postTabletChain :: proc(test: ^Test, tablet: Tablet) {
	envelope := roomNetEnvelope(
		&test.net,
		tablet.chain,
		{.Tower},
		{signedAs = tablet.signs, chainDevice = tablet.device.key},
	)
	roomNetPost(&test.net, envelope, .Tower)
}

// Nobody opened the room, and none of its envelopes, messages or answers waits for the log.
@(private = "file")
expectOnlyTheSyncWaits :: proc(t: ^testing.T, test: ^Test, loc := #caller_location) {
	testing.expect_value(t, test.tower.selected_channel_id, 0, loc = loc)
	if chains := State_findRoomChains(test.tower, SERVER, ROOM); chains != nil {
		waiting := len(chains.queued) + len(chains.pendingEnvelopes) + len(chains.pendingAnswers)
		testing.expect_value(t, waiting, 0, loc = loc)
	}
	testing.expect_value(t, len(test.tower.roomLogPendingActions), 0, loc = loc)
}

// The log was asked for in vain, for want of a list. After the pause it is asked for again if
// somebody waits for it.
@(private = "file")
expectLogAskedForAgain :: proc(t: ^testing.T, test: ^Test, loc := #caller_location) {
	testing.expect(
		t,
		State_findRoomLog(test.tower, SERVER, ROOM).fetchRetry.dueMS > 0,
		"expected a pause before the log is asked for",
		loc = loc,
	)
	fetches := roomChainTestLogFetches
	test.nowMS += 10 * 60 * 1000
	test.tower.e2eeNowOverrideMS = test.nowMS
	State_roomLogsTick(test.tower)
	testing.expect_value(t, roomChainTestLogFetches, fetches + 1, loc = loc)
}

// A log entry came without the device list that it names: the log stands still before it, and so
// does the sync, although the chain's envelope is here: a device sealed it that is not known yet.
// The log is asked for again without anybody opening the room, and with the list everything opens.
@(test)
testMessageSyncRoomWaitsForALogWithoutItsList :: proc(t: ^testing.T) {
	test: Test
	begin(t, &test, "hc85_sync_room_log_list")
	defer end(&test)
	tablet := addTablet(&test)

	signIn(&test)
	postTabletChain(&test, tablet)
	hearLog(&test, TABLET_EPOCH)
	log := State_findRoomLog(test.tower, SERVER, ROOM)
	testing.expect_value(t, log.status, RoomLogStatus.Verified)
	testing.expect_value(t, log.state.version, ROOM_NET_EPOCH)
	syncTestRun(test.tower, test.server)
	expectWaits(t, &test, .Log, 2)
	syncTestExpectStored(t, test.tower, 0, 0, key = KEY)

	expectLogAskedForAgain(t, &test)
	hearLog(&test, TABLET_EPOCH, tablet.list)
	syncTestRun(test.tower, test.server)
	syncTestExpectStored(t, test.tower, tablet.last, tablet.last, key = KEY)
	expectCounts(t, &test, 1, 1)
}

// Why the sync needs the log of a room that nobody opened (State_messageSyncWaitsForLog).
@(private = "file")
LogNeed :: enum {
	News, // No verified log, and something is new in the room
	LostFile, // No verified log, and the room's file in the cache has to be read again
	LaterEntry, // The verified log stands still before the entry that the items wait for
}

// The log is asked for again when nobody but the sync needs it, and with the list the room syncs.
@(private = "file")
expectSyncAsksForLog :: proc(t: ^testing.T, name: string, need: LogNeed) {
	test: Test
	begin(t, &test, name)
	defer end(&test)
	tablet := addTablet(&test)

	hasLog := need == .LaterEntry
	signIn(&test, hasLog ? ROOM_NET_EPOCH : TABLET_EPOCH)
	conversation := syncTestConversation(test.tower, KEY)
	if hasLog {
		hearLog(&test, TABLET_EPOCH)
	} else if need == .LostFile {
		conversation.flushed = conversation.latest
		conversation.mustLoad = true
	}
	syncTestRun(test.tower, test.server)
	testing.expect_value(t, State_roomLogVerified(test.tower, SERVER, ROOM) != nil, hasLog)
	expectWaits(t, &test, .Log, hasLog ? 2 : 0)
	syncTestExpectStored(t, test.tower, 0, 0, key = KEY)
	expectOnlyTheSyncWaits(t, &test)

	expectLogAskedForAgain(t, &test)
	hearLog(&test, TABLET_EPOCH, tablet.list)
	postTabletChain(&test, tablet)
	syncTestRun(test.tower, test.server)
	testing.expect(t, !conversation.mustLoad, "expected the room's file read")
	syncTestExpectStored(t, test.tower, tablet.last, tablet.last, key = KEY)
	expectCounts(t, &test, 1, 1)
}

@(test)
testMessageSyncAsksForTheLogOfNews :: proc(t: ^testing.T) {
	expectSyncAsksForLog(t, "hc85_sync_room_log_news", .News)
}

@(test)
testMessageSyncAsksForTheLogOfALostFile :: proc(t: ^testing.T) {
	expectSyncAsksForLog(t, "hc85_sync_room_log_file", .LostFile)
}

@(test)
testMessageSyncAsksForTheLogOfALaterEntry :: proc(t: ^testing.T) {
	expectSyncAsksForLog(t, "hc85_sync_room_log_later", .LaterEntry)
}

// The chain's envelope has a wrap for bob's phone only, as one from before the log had the tower:
// the messages wait for a key, and after a day they are left behind. A copy whose key opens
// nothing, or that names another device than wrote them (D42), is tried and changes nothing; the
// right one after it opens them, although it begins at the same position.
@(test)
testMessageSyncRoomComesBackForItsOwnWrap :: proc(t: ^testing.T) {
	test: Test
	begin(t, &test, "hc85_sync_room_wrap")
	defer end(&test)
	chain := roomNetChain(.Laptop)
	add(&test, roomNetSeal(&test.net, chain, 0, "from the laptop"))
	last := add(&test, roomNetSeal(&test.net, chain, 1, "another"))
	signIn(&test)
	forPhone := roomNetEnvelope(&test.net, chain, {.Phone})
	roomNetPost(&test.net, forPhone, .Tower)
	syncTestRun(test.tower, test.server)
	expectWaits(t, &test, .Key, 2)
	staySignedIn(&test, 26 * HOUR_SECONDS)
	syncTestExpectStored(t, test.tower, last, 0, key = KEY)
	expectCounts(t, &test, 0, 0)

	for wrong in ([]RoomNetEnvelope {
			{wrongKey = true},
			{chainDevice = roomNetDevice(&test.net, .Desktop)},
		}) {
		// By the desktop, which may seal its account's chains again.
		made := wrong
		made.signer = .Desktop
		rejects := len(roomChainTestOfKind(.RejectEnvelope))
		roomNetPost(&test.net, roomNetEnvelope(&test.net, chain, {.Tower}, made), .Tower)
		testing.expect_value(t, len(test.tower.e2ee[0].store.roomChains), 1)
		syncTestRun(test.tower, test.server)
		testing.expect_value(t, len(test.tower.e2ee[0].store.roomChains), 0)
		testing.expect_value(t, len(roomChainTestOfKind(.RejectEnvelope)), rejects + 1)
		syncTestExpectStored(t, test.tower, last, 0, key = KEY)
		expectCounts(t, &test, 0, 0)
	}
	roomNetPost(&test.net, roomNetEnvelope(&test.net, chain, {.Tower}), .Tower)
	syncTestRun(test.tower, test.server)
	syncTestExpectStored(t, test.tower, last, last, key = KEY)
	expectCounts(t, &test, 2, 0)
}

// Bob's phone came at epoch 5, and the room has messages from before it, whose keys it lacks:
// alice's with an edit and, last of all, one by bob's tower. The server has no envelopes for the
// phone. Returns the chains that the phone asks for then, alice's message on its screen, and the
// last change that the phone can be done with.
@(private = "file")
Before :: struct {
	byTower:   RoomNetChain,
	asked:     []RoomChainTestSent,
	text:      string,
	last:      int,
	inHarness: string, // decryptError of the message in the harness's JSON
}

@(private = "file")
syncBeforeThisDevice :: proc(t: ^testing.T, test: ^Test) -> Before {
	test.tower = &test.computers[.Phone]
	before := roomNetChain(.Desktop, ROOM_NET_EPOCH - 1)
	after := roomNetChain(.Desktop)
	byTower := roomNetChain(.Tower, ROOM_NET_EPOCH - 1)
	old := roomNetSeal(&test.net, before, 0, "before the phone")
	addEdit(test, add(test, old), before, 1)
	last := add(test, roomNetSeal(&test.net, after, 0, "with the phone"))
	add(test, roomNetSeal(&test.net, byTower, 0, "bob himself"))

	signIn(test)
	roomNetHold(&test.net, .Phone, after)
	syncTestRun(test.tower, test.server)
	expectWaits(t, test, .Key, 3)
	syncTestExpectStored(t, test.tower, 0, 0, key = KEY)
	testing.expect_value(t, len(roomChainTestOfKind(.FetchKeys)), 1)
	answer := ClientTransportRuntimeEvent {
		kind     = .RoomKeysReceived,
		serverID = SERVER,
		roomID   = ROOM,
	}
	roomChainTestApply(test.tower, &answer)
	syncTestRun(test.tower, test.server)
	asked := roomChainTestOfKind(.RequestKey)
	messageID := roomNetDeliver(&test.net, old, .Phone)
	entry := roomNetEntry(&test.net, .Phone, messageID)^
	text, isPlaceholder, _ := roomMessageDisplay(test.tower, SERVER, entry)
	testing.expect(t, isPlaceholder, "expected no text of the message")
	fields := headlessRoomMessageFields(test.tower, SERVER, entry.message)
	return {byTower, asked, text, last, fields.decryptError}
}

// In a From join room nobody gives the phone the keys of what others wrote before it came. The
// sync is done with that and asks nobody, instead of holding everything after it back. What bob's
// tower wrote can still come from there.
@(test)
testMessageSyncRoomIsDoneWithWhatIsBeforeThisDevice :: proc(t: ^testing.T) {
	test: Test
	begin(t, &test, "hc86_sync_room_before")
	defer end(&test)
	before := syncBeforeThisDevice(t, &test)
	expectWaits(t, &test, .Key, 1)
	syncTestExpectStored(t, test.tower, before.last, before.last, key = KEY)
	testing.expect(
		t,
		len(before.asked) == 1 && before.asked[0].request.chainID == before.byTower.id,
		"expected only the tower's chain asked for",
	)
	testing.expect_value(t, before.text, ROOM_BEFORE_DEVICE_TEXT)
	testing.expect_value(t, before.inHarness, "before_device")

	// The tower was off then. When it comes it is asked again, once.
	phoneKey, _ := Config_deviceKey(test.tower.config)
	towerKey, _ := Config_deviceKey(test.computers[.Tower].config)
	serverSays :: proc(state: ^State, devices: ..common.AccountDevice) -> (requests: int) {
		event := ClientTransportRuntimeEvent {
			kind           = .AccountDevicesReceived,
			serverID       = SERVER,
			accountDevices = slice.clone_to_dynamic(devices),
		}
		roomChainTestApply(state, &event)
		return len(roomChainTestOfKind(.RequestKey))
	}
	phone := common.AccountDevice{phoneKey, 20_000, true}
	tower := common.AccountDevice{towerKey, 19_000, false}
	testing.expect_value(t, serverSays(test.tower, phone, tower), 1)
	testing.expect_value(t, State_deviceSeen(test.tower, towerKey), tower)
	tower.isOnline = true
	testing.expect_value(t, serverSays(test.tower, phone, tower), 2)
	testing.expect_value(t, serverSays(test.tower, phone, tower), 2)
	testing.expect(t, State_deviceSeen(test.tower, towerKey).isOnline, "expected it online")
	State_forgetOnlineDevices(test.tower, SERVER)
	testing.expect(t, !State_deviceSeen(test.tower, towerKey).isOnline, "expected it forgotten")

	// As long as the log does not have this device at all, nothing is said for good: the server
	// may not have written it there yet.
	neverComes :: proc(state: ^State) -> bool {
		return State_roomKeyNeverComes(state, SERVER, ROOM, ALICE, ROOM_NET_EPOCH - 1)
	}
	device := &test.tower.config.device
	testing.expect(t, neverComes(test.tower), "expected no key from before the phone")
	inLog := device.publicKey
	device.publicKey = testDevice().key
	testing.expect(t, !neverComes(test.tower), "expected a device that is not in the log to wait")
	device.publicKey = inLog

	roomNetHold(&test.net, .Phone, before.byTower)
	State_messageSyncRecheck(test.tower, SERVER, .Room, ROOM)
	syncTestRun(test.tower, test.server)
	syncTestExpectStored(t, test.tower, before.last + 1, before.last + 1, key = KEY)
}

// In a Full history room any member may give the phone every key.
@(test)
testMessageSyncFullHistoryRoomWaitsForKeysFromBefore :: proc(t: ^testing.T) {
	test: Test
	begin(t, &test, "hc86_sync_room_before_full", .Full)
	defer end(&test)
	before := syncBeforeThisDevice(t, &test)
	expectWaits(t, &test, .Key, 3)
	syncTestExpectStored(t, test.tower, 0, 0, key = KEY)
	testing.expect_value(t, len(before.asked), 2)
	testing.expect(t, before.text != ROOM_BEFORE_DEVICE_TEXT, "expected it to wait")
	testing.expect_value(t, before.inHarness, "no_key")
}
