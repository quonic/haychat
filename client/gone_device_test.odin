package client

import "../common"
import "core:os"
import "core:slice"
import "core:testing"

// "No, it is gone" (#86, docs/plan/2026-12-24-multi-device.md 10.4) in an account with a passphrase
// (MD6): the first computer wrote a key backup while it used the account key as its own, and got
// another key since, with the passphrase. The user restores that old file on a laptop and says that
// the first computer is gone. The mark names the account key, and what has to go is the other key.

@(private = "file")
Restored :: struct {
	desktop: common.DevicePublicKeyBytes, // Its key since the passphrase
	account: common.DevicePublicKeyBytes, // Its key before that, which the file names
	locked:  LockedAccountKey,
	lists:   [dynamic][]u8, // temporary
}

// HayChat runs on the laptop, which has the account key in the clear and knows of no passphrase.
@(private = "file")
restoreLaptop :: proc(test: ^PassphraseTest, desktopName := "") -> (restored: Restored) {
	if len(desktopName) > 0 {
		own, _ := Config_deviceKey(test.state.config)
		assert(State_nameDevice(&test.state, own, desktopName), "expected a name")
	}
	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	stores := keyBackupTestJoin(test.dir, KEY_STORE_DIR_NAME)
	err, _ := keyBackupTestCollect(&contents, test.state.config, nil, stores)
	assert(err == .None, "expected a backup")
	restored.account = contents.device
	PassphraseTest_lock(test)
	restored.desktop, _ = Config_deviceKey(test.state.config)
	restored.locked = test.state.config.lockedKey
	restored.lists = make([dynamic][]u8, context.temp_allocator)
	for list in Config_deviceListBytes(test.state.config) {
		append(&restored.lists, slice.clone(list, context.temp_allocator))
	}
	PassphraseTest_stop(test)

	dir := keyBackupTestJoin(test.root, "laptop")
	assert(os.make_directory(dir) == nil, "expected a directory")
	empty := testConfigWithServers({})
	defer Config_deinit(&empty)
	next: Config
	next, err = keyBackupInstall(&contents, empty, dir, true, "", {writerIsGone = true})
	assert(err == .None, "expected the restore")
	Config_deinit(&next)
	PassphraseTest_start(test, dir)
	return
}

@(private = "file")
isActive :: proc(state: ^State, deviceKey: common.DevicePublicKeyBytes) -> bool {
	known := State_ownDeviceLists(state)
	_, active := common.deviceStatus(known.accountKey, known.devices[:], deviceKey)
	return active
}

@(private = "file")
isMarked :: proc(state: ^State) -> bool {
	for device in state.config.own_devices {
		if device.gone {
			return true
		}
	}
	return false
}

// Everything that was sent to the first computer is here, or the patience is over.
@(private = "file")
tickUntilDue :: proc(test: ^PassphraseTest) {
	for _ in 0 ..< 3 {
		test.state.e2eeNowOverrideMS += OWN_DEVICE_GONE_PATIENCE_MS
		State_ownDevicesTick(&test.state)
	}
}

@(private = "file")
expectRemoved :: proc(
	t: ^testing.T,
	state: ^State,
	restored: Restored,
	what: string,
	loc := #caller_location,
) {
	testing.expectf(t, !isActive(state, restored.desktop), "%s: it stayed", what, loc = loc)
	testing.expectf(t, !isMarked(state), "%s: expected nothing left to do", what, loc = loc)
	kind := State_ownDeviceNotice(state).kind
	testing.expectf(t, kind != .Gone, "%s: expected no question", what, loc = loc)
}

// The laptop hears that the first computer has another key while it still has the account key, and
// signs the removal of that one before the account key goes.
@(test)
testAGoneComputerIsRemovedThoughTheAccountIsLocked :: proc(t: ^testing.T) {
	test: PassphraseTest
	PassphraseTest_init(t, &test, "hc86_gone_lists_first")
	defer PassphraseTest_deinit(&test)
	restored := restoreLaptop(&test)
	state := &test.state
	assert(State_keepOwnLists(state, restored.lists[:]), "expected the lists kept")
	assert(State_receivedLockedKey(state, restored.desktop, restored.locked), "expected it kept")
	offeredKeyTestAnswer(state, true)
	PassphraseTest_connect(&test)
	assert(Config_isLocked(state.config), "expected the laptop locked")
	tickUntilDue(&test)
	expectRemoved(t, state, restored, "a locked key from another computer")
}

// The same when the user sets a passphrase on the laptop, as its notice says.
@(test)
testAGoneComputerIsRemovedAfterAnOwnPassphrase :: proc(t: ^testing.T) {
	test: PassphraseTest
	PassphraseTest_init(t, &test, "hc86_gone_own_page")
	defer PassphraseTest_deinit(&test)
	restored := restoreLaptop(&test)
	state := &test.state
	testApplyConnectedAs(state, test.serverID, 1, false)
	assert(State_keepOwnLists(state, restored.lists[:]), "expected the lists kept")
	State_askNewPassphrase(state)
	clear(&state.passphrase.fresh)
	append(&state.passphrase.fresh, "another passphrase for it")
	append(&state.passphrase.repeat, "another passphrase for it")
	PassphraseTest_confirm(t, state)
	assert(Config_hasPassphrase(state.config), "expected the passphrase set")
	tickUntilDue(&test)
	assert(Config_isLocked(state.config), "expected the laptop locked")
	expectRemoved(t, state, restored, "a passphrase that was set here")
}

// The account key is gone from the laptop before it hears of the other key, so nothing is signed
// that removes that one. The mark stays, over a restart too, and the user is asked for the
// passphrase. With it the removal is signed, and made when it is due.
@(test)
testAGoneComputerWaitsForThePassphrase :: proc(t: ^testing.T) {
	test: PassphraseTest
	PassphraseTest_init(t, &test, "hc86_gone_lock_first")
	defer PassphraseTest_deinit(&test)
	restored := restoreLaptop(&test, "Desktop")
	state := &test.state
	assert(State_receivedLockedKey(state, restored.desktop, restored.locked), "expected it kept")
	offeredKeyTestAnswer(state, true)
	testApplyConnectedAs(state, test.serverID, 1, false)
	State_accountLockTick(state)
	assert(Config_isLocked(state.config), "expected the laptop locked")
	assert(State_keepOwnLists(state, restored.lists[:]), "expected the lists kept")
	for restarted in ([]bool{false, true}) {
		if restarted {
			PassphraseTest_stop(&test)
			PassphraseTest_start(&test, test.dir)
			testApplyConnectedAs(state, test.serverID, 1, false)
		}
		tickUntilDue(&test)
		testing.expect(t, isActive(state, restored.desktop), "expected no removal without the key")
		testing.expect(t, isMarked(state), "expected the mark kept")
		notice := State_ownDeviceNotice(state)
		testing.expect_value(t, notice.kind, OwnDeviceNoticeKind.Gone)
		testing.expect_value(t, notice.title, "Desktop is still on your account.")
	}

	State_answerDeviceNotice(state, State_ownDeviceNotice(state), .EnterPassphrase)
	testing.expect_value(t, state.passphrase.use, AccountKeyUse.RemoveGone)
	append(&state.passphrase.current, KEY_BACKUP_TEST_PASSPHRASE)
	PassphraseTest_confirm(t, state)
	testing.expect_value(t, state.devices.problem, "")
	testing.expect_value(t, state.devices.done, DEVICES_GONE_TEXT)
	testing.expect(t, state.config.openedKey == {}, "expected the account key wiped")
	// Nor is the user told of the key that it got since: it is about to go.
	testing.expect_value(t, State_ownDeviceNotice(state).kind, OwnDeviceNoticeKind.None)
	tickUntilDue(&test)
	expectRemoved(t, state, restored, "after the passphrase")
	testing.expect(t, Config_isLocked(state.config), "expected the account still locked")
}

// Another gone computer does not wait behind one that needs the passphrase.
@(test)
testAGoneComputerThatWaitsHoldsUpNoOther :: proc(t: ^testing.T) {
	test: PassphraseTest
	PassphraseTest_init(t, &test, "hc86_gone_two")
	defer PassphraseTest_deinit(&test)
	restored := restoreLaptop(&test)
	state := &test.state
	phone := testDevice()
	accountTestAddDevice(&state.config, phone.key, deviceNow())
	Config_setDeviceGone(&state.config, phone.key)
	assert(State_receivedLockedKey(state, restored.desktop, restored.locked), "expected it kept")
	offeredKeyTestAnswer(state, true)
	testApplyConnectedAs(state, test.serverID, 1, false)
	State_accountLockTick(state)
	assert(State_keepOwnLists(state, restored.lists[:]), "expected the lists kept")
	tickUntilDue(&test)
	testing.expect(t, !isActive(state, phone.key), "expected the phone removed")
	testing.expect(t, isActive(state, restored.desktop) && isMarked(state), "expected it to wait")
	testing.expect_value(t, State_ownDeviceNotice(state).kind, OwnDeviceNoticeKind.Gone)

	// The user removes it by hand meanwhile: nothing is left to ask.
	State_openDevices(state)
	State_devicesAskRemove(state, restored.desktop, .Unused)
	append(&state.passphrase.current, KEY_BACKUP_TEST_PASSPHRASE)
	PassphraseTest_confirm(t, state)
	expectRemoved(t, state, restored, "removed by hand")
}

// Two devices came in the second in which the account key went, so nobody can say which of them is
// the first computer. The mark cannot be followed, and the user is told of both.
@(test)
testAGoneComputerThatNobodyCanName :: proc(t: ^testing.T) {
	test: PassphraseTest
	PassphraseTest_init(t, &test, "hc86_gone_two_at_once")
	defer PassphraseTest_deinit(&test)
	key := accountTestKey(test.state.config)
	restored := restoreLaptop(&test)
	state := &test.state
	entries: [common.DEVICES_EVER_MAX]common.DeviceEntry
	list, _ := common.decodeDeviceList(restored.lists[0], entries[:])
	removedAt: u64
	for device in list.entries {
		removedAt = max(removedAt, device.removedAt)
	}
	stranger := testDevice()
	both := accountTestForgedList(key, list.entries, stranger.key, removedAt)
	assert(State_keepOwnLists(state, {both}), "expected the list kept")
	assert(State_receivedLockedKey(state, restored.desktop, restored.locked), "expected it kept")
	offeredKeyTestAnswer(state, true)
	PassphraseTest_connect(&test)
	tickUntilDue(&test)
	testing.expect(t, !isMarked(state), "expected the mark done with")
	for deviceKey in ([]common.DevicePublicKeyBytes{restored.desktop, stranger.key}) {
		testing.expect(t, isActive(state, deviceKey), "expected both left to the user")
	}
	for _ in 0 ..< 2 {
		notice := State_ownDeviceNotice(state)
		testing.expect_value(t, notice.kind, OwnDeviceNoticeKind.Added)
		State_answerDeviceNotice(state, notice, .ItWasMe)
	}
	testing.expect(t, State_ownDeviceNotice(state).kind != .Added, "expected each told once")
}

// A server that has lists which are not here yet may be about to say which key the first computer
// has now. The removal waits for its answer, but not for ever.
@(test)
testAGoneComputerWaitsForTheServersLists :: proc(t: ^testing.T) {
	test: PassphraseTest
	PassphraseTest_init(t, &test, "hc86_gone_waits_for_lists")
	defer PassphraseTest_deinit(&test)
	restored := restoreLaptop(&test)
	state := &test.state
	testApplyConnectedAs(state, test.serverID, 1, false)
	State_e2eeServer(state, test.serverID).ownListsDiffer = true
	PassphraseTest_tick(&test)
	testing.expect(t, isActive(state, restored.account) && isMarked(state), "expected it to wait")
	assert(State_keepOwnLists(state, restored.lists[:]), "expected the lists kept")
	State_e2eeServer(state, test.serverID).ownListsDiffer = false
	PassphraseTest_tick(&test)
	expectRemoved(t, state, restored, "with the server's lists")
}

// What the restore asks and does when the profile or the file knows already that the first computer
// has another key.
@(test)
testARestoreKnowsTheWritersNewKey :: proc(t: ^testing.T) {
	servers := make([dynamic]Server, 0, 1, context.temp_allocator)
	append(&servers, testDirectServer(1))
	config := testConfigWithServers(servers)
	defer Config_deinit(&config)
	// Without a server that it was on the profile would be a new one.
	serverKey := common.IdentityPublicKeyBytes(testDevice().key)
	keyHex := common.identityPublicKeyToHex(serverKey)
	defer delete(keyHex)
	fingerprint := common.fingerprintToHex(common.fingerprintIdentityPublicKey(serverKey))
	defer delete(fingerprint)
	Server_setPins(&config.servers[0], keyHex, fingerprint)
	assert(ensureEncryptionKey(&config), "expected encryption keys")
	Config_ensureDeviceList(&config, 1_700_000_000)
	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	err, _ := keyBackupTestCollect(&contents, config, nil, "")
	assert(err == .None, "expected a backup")

	// The laptop has the account too, was removed, and knows all of that.
	laptop := Config_clone(config)
	defer Config_deinit(&laptop)
	assert(Config_leaveAccountKey(&config, 1_800_000_000) == .None, "a key of its own")
	desktop, _ := Config_deviceKey(config)
	lists := Config_deviceListBytes(config)
	_, ok := Config_learnDeviceLists(&laptop, lists[:], 1_800_000_001)
	assert(ok, "expected the lists learned")
	Config_knowDevice(&laptop, desktop)
	assert(Config_becomeDevice(&laptop, 1_800_000_002) == .None, "expected a device")
	own, _ := Config_deviceKey(laptop)
	assert(Config_removeDevice(&laptop, own, 1_800_000_003) == .None, "expected it removed")

	state := State_initFromConfig(laptop)
	defer State_deinit(&state)
	confirmation := State_keyBackupConfirmation(&state, &contents)
	defer KeyBackupConfirmation_deinit(&confirmation)
	testing.expect(t, confirmation.sameAccount && !confirmation.isActive, "expected a restore")
	testing.expect(t, confirmation.asksWriter, "expected the question about the first computer")
	buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
	replaceable := KeyBackupConfirmation_replaceable(&confirmation, &buffer)
	testing.expect_value(t, len(replaceable), 0)

	for isFull in ([]bool{false, true}) {
		current := Config_clone(laptop)
		defer Config_deinit(&current)
		if isFull {
			for index in 0 ..< common.DEVICES_ACTIVE_MAX - 1 {
				accountTestAddDevice(&current, testDevice().key, 1_800_000_010 + u64(index))
			}
		}
		next, nextErr := keyBackupMakeConfig(
			&confirmation.contents,
			current,
			devices = {writerIsGone = true},
		)
		defer Config_deinit(&next)
		testing.expect_value(t, nextErr, KeyBackupError.None)
		index := Config_ownDeviceIndex(next, desktop)
		if !testing.expect(t, index >= 0, "expected the computer known") {
			continue
		}
		known, _ := Config_deviceLists(next)
		defer common.KnownDeviceLists_deinit(&known)
		_, active := common.deviceStatus(known.accountKey, known.devices[:], desktop)
		// With five computers it makes room at once.
		testing.expect_value(t, active, !isFull)
		testing.expect_value(t, next.own_devices[index].gone, !isFull)
	}
}
