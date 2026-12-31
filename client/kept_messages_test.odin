package client

import "../common"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "ui"

// Reading the messages on a computer that was removed from the account (#86 MD6,
// kept_messages.odin): from the files alone, with no server, and never by deleting any.

// Takes state's computer off its account, on another one, and starts it again without a server.
@(private = "file")
removeAndRestart :: proc(state: ^State, root: string, userID: int) -> TestDevice {
	// What the last messages changed in the key stores.
	State_messageCacheStop(state)
	account := testDeviceAccountOf(state, userID)
	other := TestDeviceAccount_add(&account, 2_000)
	TestDeviceAccount_remove(&account, account.first, 2_100)
	lists := [1][]u8{TestDeviceAccount_list(account, 2_100)}
	learned, ok := Config_learnDeviceLists(&state.config, lists[:], 2_100)
	assert(ok && learned.changed, "expected the list in the config")
	restart(state, root)
	assert(State_ownDeviceStanding(state) == .Removed, "expected this computer removed")
	return other
}

@(private = "file")
restart :: proc(state: ^State, root: string) {
	config := Config_clone(state.config)
	defer Config_deinit(&config)
	serverID := state.config.servers[0].id
	State_deinit(state)
	state^ = State_initFromConfig(config)
	state.selected_server_id = serverID
	state.keyStoreDir = strings.clone(keyBackupTestJoin(root, "keys"))
	state.messageCacheDir = strings.clone(keyBackupTestJoin(root, "cache"))
	state.messageCache.unthreaded = true
	State_messageCacheWorker(state).clockUS = CACHE_TEST_NOW_US
}

@(private = "file")
open :: proc(t: ^testing.T, state: ^State, index := 0, loc := #caller_location) {
	State_openKept(state, index)
	testing.expect_value(t, State_pollKept(state), KeptProgress.Reading, loc)
	cacheTestPump(state)
	testing.expect_value(t, State_pollKept(state), KeptProgress.Ready, loc)
}

// "name: text" for each line, "* text" for one that nobody wrote. Temporary.
@(private = "file")
linesOf :: proc(state: ^State) -> string {
	builder := strings.builder_make(context.temp_allocator)
	for line in buildKeptLines(state) {
		if line.isEvent {
			fmt.sbprintfln(&builder, "* %s", line.content)
			continue
		}
		fmt.sbprintfln(&builder, "%s: %s%s", line.senderLabel, line.content, line.marker)
	}
	return strings.to_string(builder)
}

// An encrypted room, with the names that the server had given, and the last text of an edited
// message.
@(test)
testARemovedComputerReadsItsRooms :: proc(t: ^testing.T) {
	test: CacheTestRoom
	cacheTestRoomInit(t, &test, "hc86_kept_room")
	defer cacheTestRoomDeinit(&test)
	bob := &test.pair.bob
	testing.expect(t, !State_canReadKept(bob), "expected no such page on the account's computer")
	State_showKept(bob)
	testing.expect_value(t, len(bob.kept.conversations), 0)

	removeAndRestart(bob, test.root, ROOM_CHAIN_TEST_BOB)
	State_showKept(bob)
	testing.expect_value(t, bob.devices.page, DevicesPage.Kept)
	if !testing.expect_value(t, len(bob.kept.conversations), 1) {
		return
	}
	testing.expect_value(t, State_keptTitle(bob, bob.kept.conversations[0]), "#secret")
	open(t, bob)
	testing.expect_value(
		t,
		linesOf(bob),
		"* 2026-12-01\nalice: first\nalice: second, edited(edited)\n",
	)

	// Without the names that the key store has since format 14 there are the numbers.
	KeyStore_dropNames(&bob.e2ee[0].store)
	testing.expect_value(
		t,
		State_keptTitle(bob, bob.kept.conversations[0]),
		fmt.tprintf("Room %d", ROOM_CHAIN_TEST_ROOM),
	)
	testing.expectf(
		t,
		strings.contains(linesOf(bob), fmt.tprintf("User %d: first", ROOM_CHAIN_TEST_ALICE)),
		"got %s",
		linesOf(bob),
	)
	// Leaving the page forgets what was read, and the files stay.
	State_devicesShowPage(bob, .List)
	testing.expect_value(t, len(bob.kept.messages), 0)
	State_showKept(bob)
	testing.expect_value(t, len(bob.kept.conversations), 1)
}

// Direct messages of both sides, the newest page first. What was deleted is not there, what does
// not open is said, and a file without its key is a file that cannot be read.
@(test)
testARemovedComputerReadsItsDirectMessages :: proc(t: ^testing.T) {
	test: CacheTestDirect
	cacheTestDirectInit(t, &test, "hc86_kept_direct")
	defer cacheTestDirectDeinit(&test)
	bob := &test.bob
	for number in 0 ..< KEPT_PAGE_SIZE + 3 {
		cacheTestDirectSend(&test, fmt.tprintf("message %d", number), fromBob = number % 2 == 1)
	}
	cacheTestDirectPage(&test, test.rows[:])
	deletion := cacheTestDirectDeleteSignature(&test, test.rows[2])
	cacheTestDirectDelete(&test, test.rows[2], deletion)
	cacheTestPump(bob)

	removeAndRestart(bob, test.root, DM_E2EE_TEST_BOB)
	State_showKept(bob)
	if !testing.expect_value(t, len(bob.kept.conversations), 1) {
		return
	}
	testing.expect_value(t, State_keptTitle(bob, bob.kept.conversations[0]), "alice")
	open(t, bob)
	shown := linesOf(bob)
	testing.expect(t, strings.has_prefix(shown, "* 2026-12-01\nYou: message 3\nalice: message 4\n"))
	testing.expect(t, strings.has_suffix(shown, fmt.tprintf("message %d\n", KEPT_PAGE_SIZE + 2)))
	testing.expect_value(t, len(bob.kept.messages), KEPT_PAGE_SIZE)
	testing.expect(t, KeptMessages_hasOlder(bob.kept), "expected older messages")
	State_openOlderKept(bob)
	shown = linesOf(bob)
	START :: "* 2026-12-01\nalice: message 0\nYou: message 1\nYou: message 3\n"
	testing.expectf(t, strings.has_prefix(shown, START), "got %s", shown[:min(len(shown), 200)])
	testing.expect(t, !KeptMessages_hasOlder(bob.kept), "expected no more")
	testing.expect_value(t, len(bob.kept.messages), KEPT_PAGE_SIZE + 2)

	// The storage key is gone.
	State_messageCacheStop(bob)
	os.remove(keyBackupTestJoin(test.root, "storage.key"))
	restart(bob, test.root)
	State_showKept(bob)
	State_openKept(bob, 0)
	cacheTestPump(bob)
	State_pollKept(bob)
	testing.expect_value(t, len(bob.kept.messages), 0)
}

// In the window: from the notice to a conversation and back. When the computer is on the account
// again the page is gone.
@(test)
testTheWindowShowsTheMessagesOfARemovedComputer :: proc(t: ^testing.T) {
	test: CacheTestRoom
	cacheTestRoomInit(t, &test, "hc86_kept_window")
	defer cacheTestRoomDeinit(&test)
	bob := &test.pair.bob
	removeAndRestart(bob, test.root, ROOM_CHAIN_TEST_BOB)
	view: DevicesViewTest
	DevicesViewTest_init(&view)
	defer DevicesViewTest_destroy(&view)
	view.other = bob

	DevicesViewTest_click(t, &view, ui.idOf("device-notice", int(OwnDeviceAnswer.ReadKept)))
	testing.expect(t, DevicesViewTest_shows(&view, "#secret"), "expected the room")
	DevicesViewTest_click(t, &view, ui.idOf("kept-open", 0))
	testing.expect(t, DevicesViewTest_shows(&view, "Reading the messages"), "expected it said")
	cacheTestPump(bob)
	DevicesViewTest_settle(&view)
	testing.expect(t, DevicesViewTest_shows(&view, "second, edited"), "expected the messages")
	_, hasOlder := ui.Automation_findWidget(view.ctx.automation, ui.idOf("kept-older"))
	testing.expect(t, !hasOlder, "expected nothing older")
	DevicesViewTest_click(t, &view, ui.idOf("kept-list"))
	testing.expect(t, !DevicesViewTest_shows(&view, "second, edited"), "expected the list")
	DevicesViewTest_click(t, &view, ui.idOf("kept-back"))
	testing.expect_value(t, bob.devices.page, DevicesPage.List)

	State_showKept(bob)
	for list in bob.config.device_lists {
		delete(list)
	}
	clear(&bob.config.device_lists)
	testing.expect(t, !State_canReadKept(bob), "expected the computer on the account")
	DevicesViewTest_settle(&view)
	testing.expect_value(t, bob.devices.page, DevicesPage.List)
}

// The names go into the key store with the messages, and out with them.
@(test)
testKeyStoreKeepsNamesWithTheMessages :: proc(t: ^testing.T) {
	test: CacheTestRoom
	cacheTestRoomInit(t, &test, "hc86_kept_names")
	defer cacheTestRoomDeinit(&test)
	bob := &test.pair.bob
	store := &bob.e2ee[0].store
	testing.expect_value(t, KeyStore_name(store^, .Direct, ROOM_CHAIN_TEST_ALICE), "alice")
	testing.expect_value(t, KeyStore_name(store^, .Room, ROOM_CHAIN_TEST_ROOM), "secret")
	testing.expect_value(t, KeyStore_name(store^, .Direct, ROOM_CHAIN_TEST_BOB), "")
	State_waitForKeyStores(bob)
	data := keyBackupTestReadFile(store.path)
	parsed := keyStoreParse(data, store.serverPublicKey)
	defer KeyStore_deinit(&parsed)
	testing.expect(t, parsed.writable, parsed.loadError)
	testing.expect_value(t, KeyStore_name(parsed, .Room, ROOM_CHAIN_TEST_ROOM), "secret")
	for change in ([][2]string {
			{`"name": "secret"`, `"name": ""`},
			{`"user_id": 51,
			"name"`, `"user_id": 0,
			"name"`},
		}) {
		changed, isThere := strings.replace(
			string(data),
			change[0],
			change[1],
			1,
			context.temp_allocator,
		)
		testing.expectf(t, isThere, "expected %s in the file", change[0])
		refused := keyStoreParse(transmute([]u8)changed, store.serverPublicKey)
		testing.expectf(t, !refused.writable, "expected %s refused", change[1])
		KeyStore_deinit(&refused)
	}

	State_messageCacheDeleteServer(bob, bob.config.servers[0].pinned_server_fingerprint)
	testing.expect_value(t, len(store.names), 0)
}

// Whose messages are gone has no name here any more. While a room is left the people keep theirs,
// as nobody knows who wrote in it.
@(test)
testNamesGoWithTheLastMessages :: proc(t: ^testing.T) {
	store: KeyStore
	defer KeyStore_deinit(&store)
	Name :: struct {
		kind: MessageCacheConversationKind,
		id:   int,
		name: string,
	}
	// Carol wrote in the garden only.
	names := [?]Name{{.Direct, 7, "Bob"}, {.Room, 5, "Garden"}, {.Direct, 9, "Carol"}, {.Room, 6, "Kitchen"}}
	for entry in names {
		KeyStore_setName(&store, entry.kind, entry.id, entry.name)
		if entry.id != 9 {
			file := KeyStoreCacheFile {
				kind   = entry.kind,
				id     = entry.id,
				fileID = MessageCacheFileID{0 = 1},
			}
			KeyStore_setCacheFile(&store, file)
		}
	}
	steps := [?]struct {
		kind: MessageCacheConversationKind,
		id:   int,
		left: []string,
	} {
		{.Room, 6, {"Bob", "Garden", "Carol"}},
		{.Direct, 7, {"Bob", "Garden", "Carol"}},
		{.Room, 5, {}},
	}
	for step in steps {
		KeyStore_setCacheFile(&store, KeyStoreCacheFile{kind = step.kind, id = step.id})
		testing.expect_value(t, len(store.names), len(step.left))
		for name, index in step.left {
			testing.expect_value(t, store.names[index].name, name)
		}
	}
}

// Whoever never opens a conversation again has the names from the server's lists: its file may be
// older than the names in the key store, and people and rooms get other names.
@(test)
testTheServersListsNameKeptRooms :: proc(t: ^testing.T) {
	test: CacheTestRoom
	cacheTestRoomInit(t, &test, "hc86_kept_listed")
	defer cacheTestRoomDeinit(&test)
	bob := &test.pair.bob
	store := &bob.e2ee[0].store
	KeyStore_dropNames(store)
	State_e2eeSaveStore(bob, &bob.e2ee[0])
	roomChainTestListRoom(bob, 2)
	State_waitForKeyStores(bob)
	parsed := keyStoreParse(keyBackupTestReadFile(store.path), store.serverPublicKey)
	defer KeyStore_deinit(&parsed)
	testing.expect_value(t, len(parsed.names), 1)
	testing.expect_value(t, KeyStore_name(parsed, .Room, ROOM_CHAIN_TEST_ROOM), "secret")
}

@(test)
testTheServersListsNameKeptConversations :: proc(t: ^testing.T) {
	test: CacheTestDirect
	cacheTestDirectInit(t, &test, "hc86_kept_listed_direct")
	defer cacheTestDirectDeinit(&test)
	cacheTestDirectSend(&test, "one")
	cacheTestDirectPage(&test, test.rows[:])
	cacheTestPump(&test.bob)
	store := &test.bob.e2ee[0].store
	testing.expect_value(t, KeyStore_name(store^, .Direct, DM_E2EE_TEST_ALICE), "alice")
	event := ClientTransportRuntimeEvent {
		kind     = .DirectConversationsReceived,
		serverID = DM_E2EE_TEST_SERVER,
	}
	// Of carol there is nothing here to name.
	append(
		&event.conversations,
		common.DirectConversationSummary {
			peerUserId = DM_E2EE_TEST_ALICE,
			peerNickname = strings.clone("alison"),
		},
		common.DirectConversationSummary{peerUserId = 77, peerNickname = strings.clone("carol")},
	)
	State_applyRuntimeEvent(&test.bob, &event)
	ClientTransportRuntimeEvent_deinit(&event)
	testing.expect_value(t, KeyStore_name(store^, .Direct, DM_E2EE_TEST_ALICE), "alison")
	testing.expect_value(t, KeyStore_name(store^, .Direct, 77), "")
}
