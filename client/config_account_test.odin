package client

import "../common"
import "core:encoding/endian"
import "core:strings"
import "core:testing"

// What a passphrase does to the profile (#86 MD6, config_account.odin), without a disk.

@(private = "file")
LOCKED_AT :: 1_800_000_000

// An account with the computer that made it and a phone, not locked. The caller frees it.
@(private = "file")
accountWithPhone :: proc() -> (config: Config, phone: TestDevice) {
	config = testConfigWithServers({})
	assert(ensureEncryptionKey(&config), "expected the profile's keys")
	Config_ensureDeviceList(&config, 1_700_000_000)
	phone = testDevice()
	accountTestAddDevice(&config, phone.key, 1_750_000_000)
	return
}

@(private = "file")
deviceIn :: proc(config: Config, key: common.DevicePublicKeyBytes) -> common.DeviceEntry {
	known, _ := Config_deviceLists(config)
	defer common.KnownDeviceLists_deinit(&known)
	for device in known.devices {
		if device.deviceKey == key {
			return device
		}
	}
	return {}
}

@(private = "file")
withKey :: proc(config: ^Config, key: common.IdentityPrivateKeyBytes) {
	key := key
	Config_openAccountKey(config, &key)
}

// The computer that used the account key goes on with a key of its own: the same computer for the
// user and for everybody else, so it keeps its encryption keys and its name.
@(test)
testAComputerLeavesTheAccountKey :: proc(t: ^testing.T) {
	config, phone := accountWithPhone()
	defer Config_deinit(&config)
	accountDevice, _ := Config_deviceKey(config)
	Config_nameDevice(&config, accountDevice, "Desktop")
	encryptionKey := Config_encryptionKeyID(config)
	testing.expect_value(t, Config_leaveAccountKey(&config, LOCKED_AT), common.DeviceListError.None)
	own, _ := Config_deviceKey(config)
	testing.expect(t, config.device.isSet && own != accountDevice, "expected a key of its own")
	testing.expect_value(t, deviceIn(config, accountDevice).removedAt, LOCKED_AT)
	testing.expect_value(t, deviceIn(config, own).addedAt, LOCKED_AT)
	testing.expect_value(t, deviceIn(config, phone.key).removedAt, 0)
	testing.expect(t, Config_encryptionKeyID(config) == encryptionKey, "expected the same keys")
	testing.expect_value(t, len(config.older_encryption_keys), 0)
	_, _, keyOK := Config_encryptionKey(config)
	testing.expect(t, keyOK, "expected the encryption keys signed by the new key")
	index := Config_ownDeviceIndex(config, own)
	if testing.expect(t, index >= 0, "expected the user to know it") {
		testing.expect_value(t, config.own_devices[index].name, "Desktop")
	}
	known, _ := Config_deviceLists(config)
	defer common.KnownDeviceLists_deinit(&known)
	testing.expect_value(t, len(config.device_lists), 1)
	after, _, found := common.KnownDeviceLists_deviceAfterAccountKey(&known)
	testing.expect(t, found && after.deviceKey == own, "expected it to be told as the same one")

	// Once is enough.
	testing.expect_value(t, Config_leaveAccountKey(&config, LOCKED_AT), common.DeviceListError.None)
	again, _ := Config_deviceKey(config)
	testing.expect(t, again == own, "expected no other key")
}

// Another computer has locked the account, or the user removed the account key: this one is a
// copy, which gets encryption keys of its own.
@(test)
testACopyLeavesTheAccountKey :: proc(t: ^testing.T) {
	config, _ := accountWithPhone()
	defer Config_deinit(&config)
	original := Config_clone(config)
	defer Config_deinit(&original)
	assert(Config_leaveAccountKey(&original, LOCKED_AT) == .None, "expected the other one's key")
	_, ok := Config_learnDeviceLists(&config, Config_deviceListBytes(original)[:], LOCKED_AT)
	assert(ok, "expected its list learned")
	encryptionKey := Config_encryptionKeyID(config)
	testing.expect_value(
		t,
		Config_leaveAccountKey(&config, LOCKED_AT),
		common.DeviceListError.None,
	)
	own, _ := Config_deviceKey(config)
	testing.expect(t, Config_encryptionKeyID(config) != encryptionKey, "expected keys of its own")
	// The copy is never told as the computer that locked the account, though it is the same second.
	known, _ := Config_deviceLists(config)
	defer common.KnownDeviceLists_deinit(&known)
	other, _ := Config_deviceKey(original)
	after, _, found := common.KnownDeviceLists_deviceAfterAccountKey(&known)
	testing.expect(t, found && after.deviceKey == other, "expected the other computer")
	testing.expect_value(t, common.KnownDeviceLists_deviceKnownSince(&known, own),
		deviceIn(config, own).addedAt)
}

// The account key only goes when everything that needs it is done: this computer has a key of its
// own and the locked one, and what is signed later without the user is signed.
@(test)
testTheAccountKeyIsDropped :: proc(t: ^testing.T) {
	config, phone := accountWithPhone()
	defer Config_deinit(&config)
	Config_setDeviceGone(&config, phone.key)
	testing.expect(t, !Config_dropAccountKey(&config, LOCKED_AT), "expected no computer without a key")
	config.lockedKey = accountTestLock(config, LOCKED_AT)
	testing.expect(t, !Config_dropAccountKey(&config, LOCKED_AT), "expected no computer without a key")
	locked := config.lockedKey
	config.lockedKey = {}
	assert(Config_leaveAccountKey(&config, LOCKED_AT) == .None, "expected a key of its own")
	testing.expect(t, !Config_dropAccountKey(&config, LOCKED_AT), "expected no account without a key")
	testing.expect(t, len(config.private_key) > 0, "expected the account key still here")

	config.lockedKey = locked
	testing.expect(t, Config_dropAccountKey(&config, LOCKED_AT + 5), "expected it dropped")
	testing.expect_value(t, config.private_key, "")
	testing.expect(t, config.account_key_locked && Config_isLocked(config), "expected it said so")
	testing.expect(t, !Config_canSignLists(config), "expected nothing to sign with")
	testing.expect_value(t, Config_removeDevice(&config, phone.key, LOCKED_AT + 9),
		common.DeviceListError.BadSigningKey)

	// The phone's removal was signed before, and is used later, whatever the lists say by then.
	index := Config_ownDeviceIndex(config, phone.key)
	removal := config.own_devices[index].removal
	testing.expect(t, len(removal) > 0, "expected the removal signed")
	testing.expect_value(t, deviceIn(config, phone.key).removedAt, 0)
	tablet := testDevice()
	accountTestAddDevice(&config, tablet.key, LOCKED_AT + 6)
	before := Config_encryptionKeyID(config)
	err := Config_takeRemoval(&config, removal, LOCKED_AT + 60)
	testing.expect_value(t, err, common.DeviceListError.None)
	testing.expect_value(t, deviceIn(config, phone.key).removedAt, LOCKED_AT + 5)
	testing.expect_value(t, deviceIn(config, tablet.key).removedAt, 0)
	testing.expect(t, Config_encryptionKeyID(config) != before, "expected a new encryption key")
	// Damaged in config.json, or another account's: it says so.
	damaged := strings.concatenate({removal[:20], "00", removal[22:]}, context.temp_allocator)
	for text in ([]string{"", "00", "zz", damaged}) {
		err = Config_takeRemoval(&config, text, LOCKED_AT)
		testing.expectf(t, err != .None, "%q: expected no list", text)
	}
}

// Changes on five computers at once leave more lists than a signature can name. A computer without
// the account key cannot join them, and signs nothing until the user gives the passphrase.
@(test)
testListsThatNeedThePassphrase :: proc(t: ^testing.T) {
	config, _ := accountWithPhone()
	defer Config_deinit(&config)
	key := accountTestKey(config)
	config.lockedKey = accountTestLock(config, LOCKED_AT)
	assert(Config_leaveAccountKey(&config, LOCKED_AT) == .None, "expected a key of its own")
	assert(Config_dropAccountKey(&config, LOCKED_AT), "expected the account key dropped")
	known, _ := Config_deviceLists(config)
	defer common.KnownDeviceLists_deinit(&known)
	for index in 0 ..< common.DEVICE_LISTS_NAMED_MAX {
		testing.expect(t, !Config_listsNeedJoining(config), "expected room for one more")
		branch: [dynamic]common.DeviceEntry
		defer delete(branch)
		append(&branch, ..known.devices[:])
		other := testDevice()
		assert(common.addDevice(&branch, other.key, LOCKED_AT + 10) == .None, "expected room")
		removeErr := common.removeDevice(&branch, other.key, LOCKED_AT + 20)
		assert(removeErr == .None, "expected it removed")
		buffer: [common.DEVICE_LIST_MAX_BYTES]u8
		at := u64(LOCKED_AT + 30 + index)
		size, err := common.signDeviceList(key, at, branch[:], buffer[:])
		assert(err == .None, "expected a signed list")
		_, ok := Config_learnDeviceLists(&config, {buffer[:size]}, at)
		testing.expect(t, ok, "expected the list kept, though it cannot be joined")
		if index == 0 {
			// The one of the start is in the others, so one more is needed.
			other = testDevice()
			clear(&branch)
			append(&branch, ..known.devices[:])
			assert(common.addDevice(&branch, other.key, LOCKED_AT + 11) == .None, "expected room")
			assert(common.removeDevice(&branch, other.key, LOCKED_AT + 21) == .None, "expected it")
			size, _ = common.signDeviceList(key, at, branch[:], buffer[:])
			_, ok = Config_learnDeviceLists(&config, {buffer[:size]}, at)
			testing.expect(t, ok, "expected the list kept")
		}
	}
	testing.expect(t, Config_listsNeedJoining(config), "expected the user asked")
	testing.expect_value(t, len(config.device_lists), common.DEVICE_LISTS_NAMED_MAX + 1)
	before, _ := Config_deviceLists(config)
	defer common.KnownDeviceLists_deinit(&before)
	testing.expect(t, Config_joinDeviceLists(&config, LOCKED_AT + 99) != .None, "expected no key")
	withKey(&config, key)
	testing.expect_value(t, Config_joinDeviceLists(&config, LOCKED_AT + 99),
		common.DeviceListError.None)
	Config_closeAccountKey(&config)
	testing.expect_value(t, len(config.device_lists), 1)
	testing.expect(t, !Config_listsNeedJoining(config), "expected it over")
	after, _ := Config_deviceLists(config)
	defer common.KnownDeviceLists_deinit(&after)
	testing.expect_value(t, len(after.devices), len(before.devices))
	for device, index in after.devices {
		testing.expect(t, device == before.devices[index], "expected all of them in the one list")
	}
}

// Only a later copy, signed by this account's key, takes the place of the one that is here.
@(test)
testWhichLockedKeyIsNew :: proc(t: ^testing.T) {
	config, phone := accountWithPhone()
	defer Config_deinit(&config)
	other, _ := accountWithPhone()
	defer Config_deinit(&other)
	first := accountTestLock(config, LOCKED_AT)
	testing.expect(t, Config_isNewLockedKey(config, first), "expected the first one")
	testing.expect(t, !Config_hasPassphrase(config), "expected none yet")
	config.lockedKey = first
	testing.expect(t, Config_hasPassphrase(config), "expected one now")
	later := accountTestLock(config, LOCKED_AT + 1, "a later passphrase")
	testing.expect(t, Config_isNewLockedKey(config, later), "expected a later one")
	testing.expect(t, !Config_isNewLockedKey(config, first), "expected not the same again")
	same := accountTestLock(config, LOCKED_AT, "another passphrase")
	// Of the same second one of them counts, whichever was here first.
	config.lockedKey = same
	isFirst := Config_isNewLockedKey(config, first)
	config.lockedKey = first
	isSame := Config_isNewLockedKey(config, same)
	testing.expect(t, isFirst != isSame, "expected just one of the same second to count")
	earlier := accountTestLock(config, LOCKED_AT - 1)
	testing.expect(t, !Config_isNewLockedKey(config, earlier), "expected no earlier one")
	others := accountTestLock(other, LOCKED_AT + 9)
	testing.expect(t, !Config_isNewLockedKey(config, others), "expected no other account's")
	for index in 0 ..< len(later) {
		changed := later
		changed[index] ~= 1
		testing.expectf(t, !Config_isNewLockedKey(config, changed), "byte %d", index)
	}
	testing.expect(t, !Config_isNewLockedKey(config, {}), "expected not nothing")

	// A clock that is behind does not keep the user from another passphrase.
	testing.expect_value(t, Config_nextLockedAt(config, LOCKED_AT + 50), LOCKED_AT + 50)
	testing.expect_value(t, Config_nextLockedAt(config, 1_000), LOCKED_AT + 1)
	// After the last second there is none: another one has that date too, and its bytes decide.
	config.lockedKey = accountTestLock(config, max(u64) - 2)
	testing.expect_value(t, Config_nextLockedAt(config, 1_000), max(u64) - 1)
	config.lockedKey = accountTestLock(config, max(u64) - 1)
	testing.expect_value(t, Config_nextLockedAt(config, 1_000), max(u64) - 1)
	config.lockedKey = first

	// What another computer has of it.
	protection := Config_deviceKeyProtection(config, phone.key)
	testing.expect_value(t, protection, DeviceKeyProtection.Unprotected)
	Config_lockedKeyDevice(&config, phone.key).confirmed_at = LOCKED_AT
	protection = Config_deviceKeyProtection(config, phone.key)
	testing.expect_value(t, protection, DeviceKeyProtection.Protected)
	config.lockedKey = later
	protection = Config_deviceKeyProtection(config, phone.key)
	testing.expect_value(t, protection, DeviceKeyProtection.OlderPassphrase)
	testing.expect_value(t, len(config.locked_key_devices), 1)
}

// What the lists say about a computer that was removed: whether it surely has the open key. Where
// they do not say it, nobody claims it.
@(test)
testTheListsTellWhoHasTheOpenKey :: proc(t: ^testing.T) {
	PASSPHRASE :: LOCKED_AT
	DAY :: 24 * 60 * 60
	Case :: struct {
		title:     string,
		removedAt: u64, // of the lost computer, 0 while it is not removed
		leftAt:    u64, // when another one got a key in the account key's place, 0 for never
		lockedAt:  u64, // in the locked key that is here
		isOpen:    bool,
	}
	cases := []Case {
		{"before", PASSPHRASE - DAY, PASSPHRASE + 2, PASSPHRASE, true},
		{"in the same second", PASSPHRASE, PASSPHRASE, PASSPHRASE, true},
		{"after it", PASSPHRASE + 1, PASSPHRASE + 2, PASSPHRASE, false},
		{"not at all", 0, PASSPHRASE + 2, PASSPHRASE, false},
		{"the passphrase was changed", PASSPHRASE - DAY, PASSPHRASE, PASSPHRASE + DAY, false},
		{"between two passphrases", PASSPHRASE + 9, PASSPHRASE, PASSPHRASE + DAY, false},
		{"the first computer was away", PASSPHRASE - DAY, PASSPHRASE + DAY, PASSPHRASE, false},
		{"it has not heard of it yet", PASSPHRASE - DAY, 0, PASSPHRASE, false},
	}
	account := common.IdentityPublicKeyBytes {
		0 = 1,
	}
	accountDevice := common.DevicePublicKeyBytes(account)
	lost, successor := accountDevice, accountDevice
	lost[0], successor[0] = 2, 3
	config: Config
	knownOf :: proc(
		account: common.IdentityPublicKeyBytes,
		entries: []common.DeviceEntry,
		successor: common.DevicePublicKeyBytes,
	) -> common.KnownDeviceLists {
		known := common.KnownDeviceLists_init(account, context.temp_allocator)
		append(&known.devices, ..entries)
		known.successor = successor
		return known
	}
	for test in cases {
		endian.unchecked_put_u64le(config.lockedKey[16:], test.lockedAt)
		assert(LockedAccountKey_lockedAt(config.lockedKey) == test.lockedAt, "expected the time")
		entries := []common.DeviceEntry {
			{deviceKey = accountDevice, addedAt = 1_000, removedAt = test.leftAt},
			{deviceKey = lost, addedAt = 2_000, removedAt = test.removedAt},
			{deviceKey = successor, addedAt = test.leftAt},
		}
		if test.leftAt == 0 {
			entries = entries[:2]
		}
		known := knownOf(account, entries, test.leftAt == 0 ? {} : successor)
		isOpen := Config_removedWithOpenKey(config, &known, lost, true)
		testing.expectf(t, isOpen == test.isOpen, "%s: got %v", test.title, isOpen)
		// The account key's place was taken: that is the same computer, and it was not removed.
		isOpen = Config_removedWithOpenKey(config, &known, accountDevice, true)
		testing.expectf(t, !isOpen, "%s: expected nothing said of the first one", test.title)
	}

	// The first computer itself was removed, while it went by the account key. After the passphrase
	// a server may know that it has got another key since.
	endian.unchecked_put_u64le(config.lockedKey[16:], PASSPHRASE)
	for removedAt in ([]u64{PASSPHRASE - DAY, PASSPHRASE + DAY}) {
		for hearsAll in ([]bool{false, true}) {
			entries := []common.DeviceEntry {
				{deviceKey = accountDevice, addedAt = 1_000, removedAt = removedAt},
				{deviceKey = lost, addedAt = 2_000},
			}
			known := knownOf(account, entries, {})
			isOpen := Config_removedWithOpenKey(config, &known, accountDevice, hearsAll)
			expected := hearsAll || removedAt < PASSPHRASE
			testing.expectf(t, isOpen == expected, "%v, %v: got %v", removedAt, hearsAll, isOpen)
		}
	}
}
