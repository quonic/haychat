package client

import "../common"
import "core:bytes"
import "core:slice"
import "core:strings"
import "core:testing"

// Which device goes on in the account key's place (common.KnownDeviceLists.successor): the user's
// own computer after the account got its passphrase, and never a device that somebody adds later
// with the account key from before.

// A list by somebody who has the account key: the account key was removed at the second at, and
// stranger was added then. It has what the others say, so that it takes their place.
accountTestForgedList :: proc(
	key: common.IdentityPrivateKeyBytes,
	devices: []common.DeviceEntry,
	stranger: common.DevicePublicKeyBytes,
	at: u64,
) -> []u8 {
	accountKey, _ := common.identityPublicKeyFromPrivateKey(key)
	entries := make([dynamic]common.DeviceEntry, context.temp_allocator)
	append(&entries, ..devices)
	for &device in entries {
		if device.deviceKey == common.DevicePublicKeyBytes(accountKey) {
			device.removedAt = at
		}
	}
	assert(common.addDevice(&entries, stranger, at) == .None, "expected room for a device")
	list := make([]u8, common.deviceListSize(len(entries)), context.temp_allocator)
	_, err := common.signDeviceList(key, at + 1_000_000, entries[:], list)
	assert(err == .None, "expected a signed list")
	return list
}

// A computer of the account hears of the passphrase first and of the stranger's list after that.
// The list says that the account key was removed a day before, in the second in which the
// stranger's device came. That device is a new one for the user, with its own date and no name,
// and stays so after a restart.
@(test)
testADeviceThatIsDatedBackIsNotTheUsersOwn :: proc(t: ^testing.T) {
	test: PassphraseTest
	PassphraseTest_init(t, &test, "hc86_dated_back")
	defer PassphraseTest_deinit(&test)
	key := accountTestKey(test.state.config)
	accountDevice, _ := Config_deviceKey(test.state.config)
	assert(State_nameDevice(&test.state, accountDevice, "Desktop"), "expected a name")
	PassphraseTest_lock(&test)
	own, _ := Config_deviceKey(test.state.config)
	known := State_ownDeviceLists(&test.state)
	account := common.KnownDeviceLists_accountDevice(known)
	stranger := testDevice()
	at := account.removedAt - DEVICE_DAY_SECONDS
	list := accountTestForgedList(key, known.devices[:], stranger.key, at)
	assert(State_keepOwnLists(&test.state, {list}), "expected the list kept")

	for restarted in ([]bool{false, true}) {
		if restarted {
			PassphraseTest_stop(&test)
			PassphraseTest_start(&test, test.dir)
		}
		state := &test.state
		notice := State_ownDeviceNotice(state)
		testing.expect_value(t, notice.kind, OwnDeviceNoticeKind.Added)
		testing.expect(t, notice.device == stranger.key, "expected the notice about that device")
		testing.expect_value(t, notice.title, "A device was added to your account.")
		testing.expect_value(t, State_deviceTitle(state, stranger.key), DEVICE_WITHOUT_NAME)
		testing.expect_value(t, State_deviceTitle(state, own), "Desktop")
		buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
		devices := State_activeDevices(state, &buffer)
		if testing.expect_value(t, len(devices), 2) {
			testing.expect_value(t, devices[0].addedAt, account.addedAt)
			testing.expect(t, devices[1].deviceKey == stranger.key, "expected it below")
			testing.expect_value(t, devices[1].addedAt, at)
		}
	}

	// The same after the user removed the computer that had the account key: nothing went on in its
	// place, and nothing does later.
	config := testConfigWithServers({})
	defer Config_deinit(&config)
	Config_ensureDeviceList(&config, 1_700_000_000)
	assert(Config_becomeDevice(&config, 1_700_000_100) == .None, "expected a second computer")
	accountDevice = common.DevicePublicKeyBytes(accountTestPublicKey(config))
	assert(Config_removeDevice(&config, accountDevice, 1_700_000_200) == .None, "removed")
	testing.expect_value(t, config.account_key_successor, ACCOUNT_KEY_SUCCESSOR_NONE)
	lists, _ := Config_deviceLists(config)
	defer common.KnownDeviceLists_deinit(&lists)
	removedAt := common.KnownDeviceLists_accountDevice(&lists).removedAt
	list = accountTestForgedList(
		accountTestKey(config),
		lists.devices[:],
		stranger.key,
		removedAt,
	)
	_, ok := Config_learnDeviceLists(&config, {list}, 1_700_000_300)
	testing.expect(t, ok, "expected the list learned")
	testing.expect_value(t, config.account_key_successor, ACCOUNT_KEY_SUCCESSOR_NONE)
}

@(private = "file")
accountTestPublicKey :: proc(config: Config) -> common.IdentityPublicKeyBytes {
	publicKey, ok := common.identityPublicKeyFromHex(config.public_key)
	assert(ok, "expected an account key")
	return publicKey
}

// A restored backup takes over what the file's computer knew. Its newest list may be the
// stranger's; then no computer goes on in the account key's place, rather than the wrong one.
@(test)
testARestoreDoesNotTakeAStrangerForTheUsersOwn :: proc(t: ^testing.T) {
	for isForged in ([]bool{false, true}) {
		config := testConfigWithServers({})
		defer Config_deinit(&config)
		assert(ensureEncryptionKey(&config), "expected encryption keys")
		Config_ensureDeviceList(&config, 1_700_000_000)
		config.lockedKey = accountTestLock(config, 1_800_000_000)
		assert(Config_leaveAccountKey(&config, 1_800_000_000) == .None, "a key of its own")
		desktop, _ := Config_deviceKey(config)
		if isForged {
			lists, _ := Config_deviceLists(config)
			defer common.KnownDeviceLists_deinit(&lists)
			list := accountTestForgedList(
				accountTestKey(config),
				lists.devices[:],
				testDevice().key,
				1_790_000_000,
			)
			_, ok := Config_learnDeviceLists(&config, {list}, 1_800_000_100)
			assert(ok, "expected the list learned")
		}
		contents: KeyBackupContents
		defer KeyBackupContents_deinit(&contents)
		err, _ := keyBackupTestCollect(&contents, config, nil, "")
		assert(err == .None, "expected a backup")

		empty := testConfigWithServers({})
		defer Config_deinit(&empty)
		restored, restoreErr := keyBackupMakeConfig(&contents, empty)
		assert(restoreErr == .None, "expected the restore")
		defer Config_deinit(&restored)
		known, _ := Config_deviceLists(restored)
		defer common.KnownDeviceLists_deinit(&known)
		after, _, found := common.KnownDeviceLists_deviceAfterAccountKey(&known)
		if isForged {
			testing.expect(t, !found, "expected no computer in the account key's place")
			continue
		}
		testing.expect(t, found && after.deviceKey == desktop, "expected the user's computer")
	}
}

// What the profile keeps of it: nothing before the account key is removed, and what older clients
// did not write is what their lists say.
@(test)
testTheAccountKeysSuccessorIsKept :: proc(t: ^testing.T) {
	config := testConfigWithServers({})
	defer Config_deinit(&config)
	Config_ensureDeviceList(&config, 1_700_000_000)
	testing.expect_value(t, config.account_key_successor, "")
	config.lockedKey = accountTestLock(config, 1_800_000_000)
	assert(Config_leaveAccountKey(&config, 1_800_000_000) == .None, "expected a key of its own")
	own, _ := Config_deviceKey(config)
	ownHex := common.encodeBytesToHex(own[:])
	defer delete(ownHex)
	testing.expect_value(t, config.account_key_successor, ownHex)

	stranger := testDevice()
	known, _ := Config_deviceLists(config)
	defer common.KnownDeviceLists_deinit(&known)
	list := accountTestForgedList(
		accountTestKey(config),
		known.devices[:],
		stranger.key,
		1_790_000_000,
	)
	_, ok := Config_learnDeviceLists(&config, {list}, 1_800_000_100)
	assert(ok, "expected the list learned")
	testing.expect_value(t, len(config.device_lists), 1)
	testing.expect_value(t, config.account_key_successor, ownHex)

	for text in ([]string{"", ownHex, ACCOUNT_KEY_SUCCESSOR_NONE, "not one"}) {
		lists, _ := Config_deviceLists(config)
		defer common.KnownDeviceLists_deinit(&lists)
		isOne := readAccountKeySuccessor(&lists, text)
		testing.expectf(t, isOne == (text != "not one"), "%q: got %v", text, isOne)
		switch text {
		case ownHex:
			testing.expect(t, lists.successor == own, "expected the user's computer")
		case ACCOUNT_KEY_SUCCESSOR_NONE:
			testing.expect(t, lists.successor == {}, "expected none")
		case:
			testing.expect(t, lists.successor == stranger.key, "expected what the entries say")
		}
	}
	first := common.KnownDeviceLists_init(accountTestPublicKey(config))
	defer common.KnownDeviceLists_deinit(&first)
	testing.expect(t, readAccountKeySuccessor(&first, ownHex), "expected it read")
	testing.expect(t, first.successor == {}, "expected none while the account key is in use")
}

// The same in a contact's pin: over a restart, when the pins of two servers or of a backup and a
// profile tell each other, and in a damaged file.
@(test)
testAPinKeepsTheAccountKeysSuccessor :: proc(t: ^testing.T) {
	bob := testDeviceAccount(7)
	desktop := TestDeviceAccount_add(&bob, 5_000)
	TestDeviceAccount_remove(&bob, bob.first, 5_000)
	passphrase := TestDeviceAccount_list(bob, 5_000)
	stranger := testDevice()
	forged := accountTestForgedList(
		bob.first.privateKey,
		bob.devices[:],
		stranger.key,
		3_000,
	)
	serverKey := common.IdentityPublicKeyBytes{0 = 0x11}
	store := KeyStore {
		loaded          = true,
		writable        = true,
		serverPublicKey = serverKey,
	}
	defer KeyStore_deinit(&store)
	KeyStore_setPin(&store, KeyPin_init(7, TestDeviceAccount_key(bob), 1_731_600_000))
	pin, _ := KeyStore_pin(&store, 7)
	// On its own, before the other list came.
	KeyPin_takeKeys(pin, serverKey, nil, {passphrase}, false)
	KeyPin_takeKeys(pin, serverKey, nil, {forged}, false)
	testing.expect(t, pin.known.successor == desktop.key, "expected Bob's computer")

	data, encoded := keyStoreEncode(store)
	defer delete(data)
	assert(encoded, "expected the store to encode")
	again := keyStoreParse(data, serverKey)
	defer KeyStore_deinit(&again)
	testing.expectf(t, again.writable, "expected a writable store, got %q", again.loadError)
	if testing.expect_value(t, len(again.pins), 1) {
		testing.expect(t, again.pins[0].known.successor == desktop.key, "expected it kept")
	}
	field := strings.concatenate(
		{`"account_key_successor": "`, string(bytes.trim_space(hexOf(desktop.key)))},
		context.temp_allocator,
	)
	bad, wasThere := strings.replace(
		string(data),
		field,
		`"account_key_successor": "zz`,
		1,
		context.temp_allocator,
	)
	testing.expect(t, wasThere, "expected it in the file")
	damaged := keyStoreParse(transmute([]u8)bad, serverKey)
	defer KeyStore_deinit(&damaged)
	testing.expect(t, !damaged.writable, "expected a file with a bad one refused")

	// The pin of another server hears of the removal only now, and then of all at once.
	for isRestore in ([]bool{false, true}) {
		other := KeyPin_init(9, TestDeviceAccount_key(bob))
		defer KeyPin_deinit(&other)
		if isRestore {
			KeyPin_catchUp(&other, pin^)
		} else {
			KeyPin_learnFrom(&other, pin^)
		}
		testing.expect(t, other.known.successor == desktop.key, "expected it from the other pin")
	}
}

@(private = "file")
hexOf :: proc(key: common.DevicePublicKeyBytes) -> []u8 {
	key := key
	text := common.encodeBytesToHex(key[:])
	defer delete(text)
	return slice.clone(transmute([]u8)text, context.temp_allocator)
}
