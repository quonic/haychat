package client

import "../common"
import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"
import "ui"

// Taking a computer off the account in the window (#86 MD6, removal_window.odin,
// view_removal.odin), as it is drawn and clicked: a lost one first, and what follows by itself.

@(private = "file")
SERVER :: 1201
@(private = "file")
SELF :: 1
@(private = "file")
DAY :: DEVICE_DAY_SECONDS

// Alice's computer, signed in, and her laptop. With isLocked her account has a passphrase. With
// hasKeyStore there is a key store for the server, which can then answer (confirmLists).
@(private = "file")
initTest :: proc(
	test: ^DevicesViewTest,
	isLocked: bool,
	hasKeyStore := false,
) -> (
	laptop: TestDevice,
) {
	DevicesViewTest_init(test)
	state := &test.state
	state.passphrase.parameters = KEY_BACKUP_TEST_PARAMETERS
	laptop = TestDeviceAccount_add(&test.account, 2_000)
	DevicesViewTest_learn(test, 2_100)
	Config_knowDevice(&state.config, laptop.key)
	assert(State_nameDevice(state, laptop.key, "Laptop"), "expected a name")
	if isLocked {
		locked := accountTestLock(state.config, u64(e2eeNowUnix()))
		assert(State_takeLockedKey(state, locked) == .Taken, "expected the locked key taken")
		Config_lockedKeyDevice(&state.config, laptop.key).confirmed_at = LockedAccountKey_lockedAt(
			locked,
		)
	}
	if hasKeyStore {
		_, serverKey, _ := common.generateIdentityKeyPair()
		keyHex := common.identityPublicKeyToHex(serverKey)
		defer delete(keyHex)
		fingerprint := common.fingerprintToHex(common.fingerprintIdentityPublicKey(serverKey))
		defer delete(fingerprint)
		Server_setPins(&state.config.servers[0], keyHex, fingerprint)
	}
	testApplyConnectedAs(state, SERVER, SELF, false)
	State_ownDevicesTick(state)
	assert(Config_isLocked(state.config) == isLocked, "expected the account as asked for")
	if isLocked {
		testApplyConnectedAs(state, SERVER, SELF, false) // with the key that it got
	}
	State_openDevices(state)
	return laptop
}

@(private = "file")
hasWidget :: proc(test: ^DevicesViewTest, id: string, number := 0) -> bool {
	DevicesViewTest_settle(test)
	_, found := ui.Automation_findWidget(test.ctx.automation, ui.idOf(id))
	_, isNumbered := ui.Automation_findWidget(test.ctx.automation, ui.idOf(id, number))
	return found || isNumbered
}

@(private = "file")
expectShown :: proc(
	t: ^testing.T,
	test: ^DevicesViewTest,
	text: string,
	loc := #caller_location,
) {
	DevicesViewTest_settle(test)
	testing.expectf(t, DevicesViewTest_shows(test, text), "expected %q", text, loc = loc)
}

// Until the job that the last click started is done.
@(private = "file")
finish :: proc(t: ^testing.T, test: ^DevicesViewTest, loc := #caller_location) {
	start := time.tick_now()
	testing.expect(t, test.state.passphrase.job != nil, "expected a job", loc = loc)
	for test.state.passphrase.job != nil {
		State_pollAccountPassphrase(&test.state)
		assert(time.tick_since(start) < 60 * time.Second, "expected the job to finish", loc)
		time.sleep(time.Millisecond)
	}
	DevicesViewTest_settle(test)
}

// The account's lists went out to the server, as if there were one.
@(private = "file")
sendLists :: proc(state: ^State) {
	e2ee := State_e2eeServer(state, SERVER)
	user := ServerE2EEState_user(e2ee, SELF)
	user.wanted, user.status = false, .Matches
	e2ee.ownListsDiffer = false
	e2ee.listUploadUserID = SELF
}

// The server says that it has them.
@(private = "file")
confirmLists :: proc(state: ^State) {
	event := ClientTransportRuntimeEvent {
		kind              = .DeviceListsReceived,
		serverID          = SERVER,
		peerUserID        = SELF,
		deviceListsResult = .Stored,
	}
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

@(private = "file")
setDay :: proc(state: ^State, day: string) {
	clear(&state.devices.removal.day)
	append(&state.devices.removal.day, day)
}

// Somebody's laptop was stolen, and they are in a hurry: three clicks and the passphrase lock it
// out, one more tells the contacts, and the rest follows by itself.
@(test)
testAStolenComputerIsLockedOutInThreeClicks :: proc(t: ^testing.T) {
	testHoldLock(t, &directMessageSendBridgeTestMutex, proc() {
		directMessageSendBridgeTestReset()
		directMessageSendBridge = ClientServerTransport_sendDirectMessage
	})
	directMessageSendBridge = directMessageSendBridgeTestStub
	directMessageSendBridgeTestReturnValue = true
	test: DevicesViewTest
	laptop := initTest(&test, true)
	defer DevicesViewTest_destroy(&test)
	state := &test.state
	now := e2eeNowUnix()
	testApplyUserList(
		state,
		SERVER,
		{id = SELF, nickname = "alice"},
		{id = 2, nickname = "bob"},
		{id = 3, nickname = "carol"},
		{id = 4, nickname = "mallory", isBanned = true},
		{id = 5, nickname = "erin"},
	)
	testApplyConversations(
		state,
		SERVER,
		{id = 2, nickname = "bob"},
		{id = 3, nickname = "carol"},
		{id = 4, nickname = "mallory"},
		{id = 5, nickname = "erin"},
	)
	for &conversation, index in State_serverDirectCache(state, SERVER).conversations {
		at := now - i64(index) * DAY
		if conversation.peerUserId == 5 {
			at = now - (CONTACTS_TOLD_DAYS + 1) * DAY
		}
		delete(conversation.lastTimestamp)
		conversation.lastTimestamp = formatServerTimestampUS(at * 1_000_000)
	}

	DevicesViewTest_click(t, &test, ui.idOf("devices-remove", 1))
	expectShown(t, &test, "Remove Laptop?")
	expectShown(t, &test, "added on 1970-01-01")
	testing.expect(t, !hasWidget(&test, "passphrase-current"), "expected one question first")
	testing.expect(t, !hasWidget(&test, "remove-no-day"), "expected one question first")
	DevicesViewTest_click(t, &test, ui.idOf("remove-lost"))
	expectShown(t, &test, "Since when might somebody else have had it?")
	testing.expect(t, !state.devices.removal.isDay, "expected that nobody has to know the day")
	append(&state.passphrase.current, KEY_BACKUP_TEST_PASSPHRASE)
	DevicesViewTest_click(t, &test, ui.idOf("devices-remove-confirm"))
	finish(t, &test)
	testing.expect(t, State_ownDeviceIsRemoved(state, laptop.key), "expected it removed")
	lost, isLost := State_lostDevice(state, laptop.key)
	testing.expect(t, isLost && lost.since == 0, "expected it called lost, without a day")
	testing.expect(t, state.config.openedKey == {}, "expected the account key wiped")
	testing.expect_value(t, state.devices.page, DevicesPage.LockedOut)
	// Not before the server has said that it knows.
	expectShown(t, &test, "Laptop is removed from your account.")
	expectShown(t, &test, "HayChat is waiting for an answer from")
	sendLists(state)
	expectShown(t, &test, "Laptop is removed from your account.")
	testing.expect(t, !DevicesViewTest_shows(&test, "can no longer sign in"), "expected no such word")
	confirmLists(state)
	expectShown(t, &test, "Laptop is locked out.")
	expectShown(t, &test, DEVICE_LOCKED_OUT_TEXT)
	testing.expect(t, !DevicesViewTest_shows(&test, "waiting for an answer"), "expected it said")
	expectShown(t, &test, "can try passphrases for as long as they like")

	// Bob and Carol, but not somebody who was banned or not written to for long.
	contacts := State_contactsToTell(state)
	names := common.namesInText({"bob", "carol"})
	testing.expect_value(t, State_contactsInText(state, contacts[:]), names)
	expectShown(t, &test, "Send it to 2 contacts")
	clear(&state.devices.message)
	DevicesViewTest_click(t, &test, ui.idOf("contacts-send"))
	expectShown(t, &test, "Write something first.")
	append(&state.devices.message, "My laptop is gone.")
	DevicesViewTest_click(t, &test, ui.idOf("contacts-send"))
	cache := State_serverDirectCache(state, SERVER)
	for userID in ([?]int{2, 3}) {
		// Their keys were not asked for yet, so it waits for those.
		queued := ServerDirectCache_conversationCache(cache, userID).queued
		testing.expect_value(t, len(queued), 1)
		if len(queued) == 1 {
			testing.expect_value(t, queued[0].content, "My laptop is gone.")
		}
	}
	testing.expect_value(t, state.devices.page, DevicesPage.List)
	expectShown(t, &test, DEVICES_TOLD_ALL_TEXT)
	testing.expect_value(t, State_ownDeviceNotice(state).kind, OwnDeviceNoticeKind.None)
}

// Somebody with many contacts on one server also tells those on the other one.
@(test)
testTheContactsOfEachServerAreTold :: proc(t: ^testing.T) {
	servers := make([dynamic]Server, 0, 2, context.temp_allocator)
	append(&servers, testDirectServer(SERVER), testDirectServer(SERVER + 1))
	state := testStateWithServers(servers)
	defer free_all(context.temp_allocator)
	defer State_deinit(&state)
	now := formatServerTimestampUS(e2eeNowUnix() * 1_000_000)
	defer delete(now)
	for count, index in ([?]int{CONTACTS_TOLD_MAX + 2, 1}) {
		serverID := SERVER + index
		testApplyConnectedAs(&state, serverID, SELF, false)
		users := make([]common.UserSummary, count, context.temp_allocator)
		for &user, number in users {
			user = {id = SELF + 1 + number, nickname = fmt.tprintf("user %d", number)}
		}
		testApplyUserList(&state, serverID, ..users)
		testApplyConversations(&state, serverID, ..users)
		for &conversation in State_serverDirectCache(&state, serverID).conversations {
			delete(conversation.lastTimestamp)
			conversation.lastTimestamp = strings.clone(now)
		}
	}
	told: [2]int
	for contact in State_contactsToTell(&state) {
		told[contact.serverID - SERVER] += 1
	}
	testing.expect_value(t, told, [2]int{CONTACTS_TOLD_MAX, 1})
}

// Whoever is in a hurry reads before the click what it does at once, and what can still be changed.
// The last computer that is left is told so, unless there is a key backup.
@(test)
testThePageSaysWhatHappensBeforeTheClick :: proc(t: ^testing.T) {
	test: DevicesViewTest
	laptop := initTest(&test, false)
	defer DevicesViewTest_destroy(&test)
	state := &test.state
	State_devicesAskRemove(state, laptop.key)
	DevicesViewTest_settle(&test)
	for text in ([]string{DEVICE_REMOVAL_TEXT, DEVICE_REMOVAL_LOST_TEXT}) {
		testing.expect(t, !DevicesViewTest_shows(&test, text), "expected the question first")
	}
	DevicesViewTest_click(t, &test, ui.idOf("remove-lost"))
	expectShown(t, &test, DEVICE_REMOVAL_LOST_TEXT)
	expectShown(t, &test, DEVICE_LOST_NO_DAY_NOTE)
	DevicesViewTest_click(t, &test, ui.idOf("remove-day"))
	expectShown(t, &test, DEVICE_LOST_DAY_NOTE)
	// In a hurry that can wait until the click is done.
	only := DevicesViewTest_shows(&test, DEVICE_ONLY_ONE_TEXT)
	testing.expect(t, !only, "expected no word of a backup yet")

	DevicesViewTest_click(t, &test, ui.idOf("remove-unused"))
	expectShown(t, &test, DEVICE_REMOVAL_TEXT)
	expectShown(t, &test, DEVICE_REMOVAL_SELL_TEXT)
	expectShown(t, &test, DEVICE_ONLY_ONE_TEXT)
	backup := ConfigKeyBackup {
		path = strings.clone("/somewhere/alice.hckeys"),
	}
	append(&state.config.key_backups, backup)
	DevicesViewTest_settle(&test)
	only = DevicesViewTest_shows(&test, DEVICE_ONLY_ONE_TEXT)
	testing.expect(t, !only, "expected no word of a backup when there is one")
	delete(pop(&state.config.key_backups).path)

	DevicesViewTest_click(t, &test, ui.idOf("remove-lost"))
	DevicesViewTest_click(t, &test, ui.idOf("devices-remove-confirm"))
	testing.expect_value(t, state.devices.page, DevicesPage.LockedOut)
	expectShown(t, &test, DEVICE_ONLY_ONE_NOW_TEXT)
}

// With a third computer the account does not hang on this one.
@(test)
testAThirdComputerKeepsTheAccountToo :: proc(t: ^testing.T) {
	test: DevicesViewTest
	laptop := initTest(&test, false)
	defer DevicesViewTest_destroy(&test)
	state := &test.state
	_ = TestDeviceAccount_add(&test.account, 2_200)
	DevicesViewTest_learn(&test, 2_300)
	State_devicesAskRemove(state, laptop.key, .Unused)
	expectShown(t, &test, DEVICE_REMOVAL_TEXT)
	only := DevicesViewTest_shows(&test, DEVICE_ONLY_ONE_TEXT)
	testing.expect(t, !only, "expected no word of a backup")
}

// The day has to be one that was there already, and it is this place's.
@(test)
testTheUserNamesTheDay :: proc(t: ^testing.T) {
	test: DevicesViewTest
	laptop := initTest(&test, false)
	defer DevicesViewTest_destroy(&test)
	state := &test.state
	state.config.passphrase_ask_after = max(i64)
	State_devicesAskRemove(state, laptop.key)
	DevicesViewTest_click(t, &test, ui.idOf("remove-lost"))
	DevicesViewTest_click(t, &test, ui.idOf("remove-day"))
	today := localDayText(e2eeNowUnix())
	testing.expect_value(t, string(state.devices.removal.day[:]), today)
	Case :: struct {
		day, problem: string,
	}
	for entry in ([]Case {
			{"", DEVICE_DAY_BAD_TEXT},
			{"yesterday", DEVICE_DAY_BAD_TEXT},
			{"2026-02-30", DEVICE_DAY_BAD_TEXT},
			{localDayText(e2eeNowUnix() + 2 * DAY), DEVICE_DAY_FUTURE_TEXT},
		}) {
		setDay(state, entry.day)
		DevicesViewTest_click(t, &test, ui.idOf("devices-remove-confirm"))
		expectShown(t, &test, entry.problem)
		testing.expect(t, !State_ownDeviceIsRemoved(state, laptop.key), "expected nothing done")
	}
	setDay(state, " 2026-12-24 ")
	DevicesViewTest_click(t, &test, ui.idOf("devices-remove-confirm"))
	lost, _ := State_lostDevice(state, laptop.key)
	start, _ := localDayStart("2026-12-24")
	testing.expect_value(t, i64(lost.since), start)
}

// An account without a passphrase: the computer is locked out first, without a word more to type.
// Whoever has it has the account's key, and the page says so. Then the account gets a passphrase,
// and that cannot be put off.
@(test)
testAfterALossThePassphraseIsNotPutOff :: proc(t: ^testing.T) {
	test: DevicesViewTest
	laptop := initTest(&test, false, hasKeyStore = true)
	defer DevicesViewTest_destroy(&test)
	state := &test.state
	State_devicesAskRemove(state, laptop.key)
	DevicesViewTest_click(t, &test, ui.idOf("remove-lost"))
	testing.expect(t, !hasWidget(&test, "passphrase-current"), "expected no passphrase asked for")
	DevicesViewTest_click(t, &test, ui.idOf("devices-remove-confirm"))
	testing.expect_value(t, state.devices.page, DevicesPage.LockedOut)
	sendLists(state)
	confirmLists(state)
	// It is gone, and whoever has it can add it again: nobody is locked out.
	expectShown(t, &test, "Laptop is removed from your account.")
	testing.expect(t, !DevicesViewTest_shows(&test, "can no longer sign in"), "expected no such word")
	testing.expect(t, !DevicesViewTest_shows(&test, "waiting for an answer"), "expected it said")
	expectShown(t, &test, "this account is no longer safe")
	testing.expect(t, !hasWidget(&test, "contacts-send"), "expected nobody to write to")
	// After a restore it would ask for others. The server has named all that there are.
	testing.expect(t, !DevicesViewTest_shows(&test, "Is another computer gone too?"))
	state.devices.asksOthers = true
	expectShown(t, &test, DEVICES_OTHERS_NONE_TEXT)
	testing.expect(t, !DevicesViewTest_shows(&test, DEVICES_OTHERS_AWAITED_TEXT))
	DevicesViewTest_click(t, &test, ui.idOf("contacts-later"))
	testing.expect(t, !state.devices.asksOthers, "expected it asked once")
	testing.expect_value(t, state.devices.page, DevicesPage.Protect)
	expectShown(t, &test, "Type the five words")

	// Nobody is forced, but the notice stays.
	DevicesViewTest_click(t, &test, ui.idOf("passphrase-cancel"))
	notice := State_ownDeviceNotice(state)
	testing.expect_value(t, notice.kind, OwnDeviceNoticeKind.Protect)
	State_closeSettings(state)
	protect := ui.idOf("device-notice", int(OwnDeviceAnswer.Protect))
	DevicesViewTest_settle(&test)
	_, canPutOff := ui.Automation_findWidget(
		test.ctx.automation,
		ui.idOf("device-notice", int(OwnDeviceAnswer.NotNow)),
	)
	testing.expect(t, !canPutOff, "expected no way to put it off")
	DevicesViewTest_click(t, &test, protect)
	form := &state.passphrase
	append(&form.repeat, ..form.fresh[:])
	DevicesViewTest_click(t, &test, ui.idOf("passphrase-confirm"))
	finish(t, &test)
	testing.expect(t, Config_hasPassphrase(state.config), "expected a passphrase")
	testing.expect_value(t, State_ownDeviceNotice(state).kind, OwnDeviceNoticeKind.None)
}

// One that was not used any more turns out to be stolen. The page asks only since when, and the
// day can be changed after that: the server helps only from a day on.
@(test)
testARemovedComputerIsCalledLostLater :: proc(t: ^testing.T) {
	test: DevicesViewTest
	laptop := initTest(&test, true)
	defer DevicesViewTest_destroy(&test)
	state := &test.state
	testing.expect(t, !hasWidget(&test, "devices-past"), "expected nothing in the list yet")
	// The account key's own entry was removed for the passphrase. That is this computer.
	testing.expect_value(t, len(buildRemovedDeviceRows(state)), 0)
	State_devicesAskRemove(state, laptop.key, .Unused)
	append(&state.passphrase.current, KEY_BACKUP_TEST_PASSPHRASE)
	DevicesViewTest_click(t, &test, ui.idOf("devices-remove-confirm"))
	finish(t, &test)
	testing.expect_value(t, state.devices.done, DEVICES_REMOVED_TEXT)
	_, isLost := State_lostDevice(state, laptop.key)
	testing.expect(t, !isLost, "expected it not called lost")

	DevicesViewTest_click(t, &test, ui.idOf("devices-past"))
	expectShown(t, &test, "Laptop")
	testing.expect(t, !hasWidget(&test, "removed-tell"), "expected no word for contacts of it")
	DevicesViewTest_click(t, &test, ui.idOf("removed-lost", 0))
	expectShown(t, &test, "Was Laptop lost or stolen?")
	expectShown(t, &test, DEVICE_LOST_LATER_TEXT)
	testing.expect(t, !hasWidget(&test, "remove-unused"), "expected nothing asked twice")
	append(&state.passphrase.current, KEY_BACKUP_TEST_PASSPHRASE)
	DevicesViewTest_click(t, &test, ui.idOf("devices-remove-confirm"))
	finish(t, &test)
	lost: common.LostDevice
	lost, isLost = State_lostDevice(state, laptop.key)
	testing.expect(t, isLost && lost.since == 0, "expected it called lost")
	testing.expect_value(t, state.devices.page, DevicesPage.LockedOut)

	// Another day.
	State_devicesShowPage(state, .Removed)
	expectShown(t, &test, "· lost or stolen")
	DevicesViewTest_click(t, &test, ui.idOf("removed-lost", 0))
	expectShown(t, &test, "Since when was Laptop lost?")
	expectShown(t, &test, DEVICE_LOST_AGAIN_TEXT)
	DevicesViewTest_click(t, &test, ui.idOf("remove-day"))
	setDay(state, "2026-12-24")
	append(&state.passphrase.current, KEY_BACKUP_TEST_PASSPHRASE)
	DevicesViewTest_click(t, &test, ui.idOf("devices-remove-confirm"))
	finish(t, &test)
	// It is locked out since long: nothing new to tell anybody.
	testing.expect(t, state.devices.page != .LockedOut, "expected the first page not twice")
	testing.expect_value(t, state.devices.done, DEVICE_LOST_AGAIN_DONE_TEXT)
	State_devicesShowPage(state, .Removed)
	expectShown(t, &test, "lost or stolen since 2026-12-24")
	State_devicesAskRemove(state, laptop.key, .Lost)
	testing.expect(t, state.devices.removal.isDay, "expected the day of before")
	testing.expect_value(t, string(state.devices.removal.day[:]), "2026-12-24")
}

// No server was connected when the computer was removed, as after a restore, or HayChat was closed
// on that page. The contacts can still be told: the page comes back from the list.
@(test)
testTheContactsCanBeToldLater :: proc(t: ^testing.T) {
	test: DevicesViewTest
	laptop := initTest(&test, false)
	defer DevicesViewTest_destroy(&test)
	state := &test.state
	connection := State_serverConnectionIndex(state^, SERVER)
	state.serverConnections[connection].status = .Failed
	State_devicesAskRemove(state, laptop.key, .Lost)
	DevicesViewTest_click(t, &test, ui.idOf("devices-remove-confirm"))
	testing.expect_value(t, state.devices.page, DevicesPage.LockedOut)
	testing.expect(t, !hasWidget(&test, "contacts-send"), "expected nobody to write to")
	expectShown(t, &test, DEVICE_LOST_TELL_LATER_TEXT)
	State_devicesShowPage(state, .List)

	testApplyConnectedAs(state, SERVER, SELF, false)
	testApplyUserList(state, SERVER, {id = SELF, nickname = "alice"}, {id = 2, nickname = "bob"})
	testApplyConversations(state, SERVER, {id = 2, nickname = "bob"})
	conversation := &State_serverDirectCache(state, SERVER).conversations[0]
	delete(conversation.lastTimestamp)
	conversation.lastTimestamp = formatServerTimestampUS(e2eeNowUnix() * 1_000_000)
	DevicesViewTest_click(t, &test, ui.idOf("devices-past"))
	DevicesViewTest_click(t, &test, ui.idOf("removed-tell", 0))
	testing.expect_value(t, state.devices.page, DevicesPage.LockedOut)
	testing.expect_value(t, state.devices.device, laptop.key)
	expectShown(t, &test, "Tell your contacts now?")
	expectShown(t, &test, "Send it")
	testing.expect(t, !DevicesViewTest_shows(&test, DEVICE_LOST_TELL_LATER_TEXT))
	testing.expect_value(t, string(state.devices.message[:]), DEVICES_CONTACTS_MESSAGE)
}

// The first word is from a computer whose clock is ahead, as Windows beside Linux on one computer
// often has it. What the user says now counts all the same.
@(test)
testAnotherDayCountsAfterAWordFromAClockThatIsAhead :: proc(t: ^testing.T) {
	test: DevicesViewTest
	laptop := initTest(&test, false)
	defer DevicesViewTest_destroy(&test)
	state := &test.state
	next := Config_clone(state.config)
	ahead := ownNowMS() + 2 * 60 * 60 * 1_000
	err := Config_removeLostDevice(&next, laptop.key, 0, ahead)
	assert(err == .None && State_changeDevices(state, &next), "expected it called lost")
	Config_deinit(&next)
	for day in ([?]string{"2026-12-24", "2026-12-20"}) {
		State_devicesAskRemove(state, laptop.key, .Lost)
		state.devices.removal.isDay = true
		setDay(state, day)
		DevicesViewTest_click(t, &test, ui.idOf("devices-remove-confirm"))
		testing.expect_value(t, state.devices.done, DEVICE_LOST_AGAIN_DONE_TEXT)
		lost, _ := State_lostDevice(state, laptop.key)
		start, _ := localDayStart(day)
		testing.expect_value(t, i64(lost.since), start)
		testing.expect_value(t, len(state.config.lost_devices), 1)
	}

	// Somebody who had the account key dated a word at the end of all time. Nothing is later, and
	// the page does not say that it is done.
	accountKey, _ := Config_accountPrivateKey(state.config)
	last, _ := common.signLostDevice(accountKey, laptop.key, 5, max(u64))
	assert(State_learnLostDevice(state, last), "expected the word taken")
	isGreater := 0
	for day in ([?]string{"2026-12-24", "2026-12-20", "2026-12-16", "2026-12-12"}) {
		State_devicesAskRemove(state, laptop.key, .Lost)
		state.devices.removal.isDay = true
		setDay(state, day)
		State_devicesRemove(state)
		lost, _ := State_lostDevice(state, laptop.key)
		start, _ := localDayStart(day)
		isTaken := i64(lost.since) == start
		isGreater += int(isTaken)
		testing.expect_value(t, len(state.devices.done) > 0, isTaken)
		testing.expect_value(t, len(state.passphrase.problem) > 0, !isTaken)
	}
	testing.expect(t, isGreater < 4, "expected one that does not count")
}

// The user has closed the settings while the passphrase was tried. A wrong one is no small matter
// when a computer was stolen, so the page comes back with that, and with what is next.
@(test)
testAClosedPageComesBackForALostComputer :: proc(t: ^testing.T) {
	test: DevicesViewTest
	laptop := initTest(&test, true)
	defer DevicesViewTest_destroy(&test)
	state := &test.state
	for passphrase in ([?]string{"not my passphrase", KEY_BACKUP_TEST_PASSPHRASE}) {
		State_openDevices(state)
		State_devicesAskRemove(state, laptop.key, .Lost)
		append(&state.passphrase.current, passphrase)
		State_devicesRemove(state)
		State_closeSettings(state)
		finish(t, &test)
		testing.expect(t, State_devicesTabShown(state), "expected the page back")
		isRight := passphrase == KEY_BACKUP_TEST_PASSPHRASE
		testing.expect_value(t, State_ownDeviceIsRemoved(state, laptop.key), isRight)
		if isRight {
			testing.expect_value(t, state.devices.page, DevicesPage.LockedOut)
		} else {
			testing.expect_value(t, state.devices.page, DevicesPage.Remove)
			expectShown(t, &test, ACCOUNT_PASSPHRASE_WRONG_TEXT)
		}
	}
}

// The account had no passphrase when the laptop was stolen, and gets one right after. That locks
// nothing on the laptop, and the page still says so when it is opened again. After a change of the
// passphrase the same lists could be those of a laptop that had heard of the first one.
@(test)
testAPassphraseLocksNothingOnAComputerThatIsGone :: proc(t: ^testing.T) {
	test: DevicesViewTest
	laptop := initTest(&test, false, hasKeyStore = true)
	defer DevicesViewTest_destroy(&test)
	state := &test.state
	State_devicesAskRemove(state, laptop.key)
	DevicesViewTest_click(t, &test, ui.idOf("remove-lost"))
	DevicesViewTest_click(t, &test, ui.idOf("devices-remove-confirm"))
	testing.expect_value(t, state.devices.page, DevicesPage.LockedOut)
	expectShown(t, &test, DEVICE_REMOVAL_WARNING)
	DevicesViewTest_click(t, &test, ui.idOf("contacts-later"))
	testing.expect_value(t, state.devices.page, DevicesPage.Protect)
	form := &state.passphrase
	append(&form.repeat, ..form.fresh[:])
	DevicesViewTest_click(t, &test, ui.idOf("passphrase-confirm"))
	finish(t, &test)
	testing.expect(t, Config_hasPassphrase(state.config), "expected a passphrase")
	State_showLockedOut(state, laptop.key)
	expectShown(t, &test, DEVICE_REMOVAL_WARNING)

	lockedAt := LockedAccountKey_lockedAt(state.config.lockedKey)
	changed := accountTestLock(state.config, lockedAt + 1_000)
	testing.expect_value(t, State_takeLockedKey(state, changed), LockedKeyTaken.Taken)
	State_showLockedOut(state, laptop.key)
	expectShown(t, &test, DEVICE_REMOVAL_UNSURE_WARNING)
}

// A server that this computer is not signed in to has not heard of it, and the page names it.
@(test)
testThePageNamesTheServersThatDoNotKnowYet :: proc(t: ^testing.T) {
	test: DevicesViewTest
	laptop := initTest(&test, false)
	defer DevicesViewTest_destroy(&test)
	state := &test.state
	State_devicesAskRemove(state, laptop.key, .Lost)
	DevicesViewTest_click(t, &test, ui.idOf("devices-remove-confirm"))
	testing.expect_value(t, State_serversNotToldText(state), "")
	testing.expect(t, !DevicesViewTest_shows(&test, "is not signed in to"), "expected no word of it")
	name := common.nameInText(state.config.servers[0].name)
	expectShown(t, &test, fmt.tprintf("HayChat is waiting for an answer from %s.", name))
	index := State_serverConnectionIndex(state^, SERVER)
	state.serverConnections[index].status = .Failed
	expectShown(t, &test, fmt.tprintf("HayChat is not signed in to %s right now.", name))
	testing.expect_value(t, State_serversToConfirmText(state), "")
	testing.expect(t, !State_deviceIsLockedOut(state, laptop.key), "expected it not said")
}
