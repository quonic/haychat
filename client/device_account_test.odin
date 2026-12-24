package client

import "../common"
import "core:fmt"
import "core:slice"

// Accounts with several devices for the tests of the pins and of what the state makes of them
// (protocol 50, #86). A test holds the account key, so it signs whatever list it wants. What the
// procedures return is temporary.

TestDevice :: struct {
	privateKey: common.IdentityPrivateKeyBytes,
	key:        common.DevicePublicKeyBytes,
}

// devices is what the next list says (testAccountList). The first device has the account key.
TestDeviceAccount :: struct {
	userID:  int,
	first:   TestDevice,
	devices: [dynamic]common.DeviceEntry,
}

testDevice :: proc() -> TestDevice {
	privateKey, publicKey, ok := common.generateIdentityKeyPair()
	assert(ok, "expected a device key")
	return TestDevice{privateKey = privateKey, key = common.DevicePublicKeyBytes(publicKey)}
}

testDeviceAccount :: proc(userID: int) -> TestDeviceAccount {
	account := TestDeviceAccount {
		userID  = userID,
		first   = testDevice(),
		devices = make([dynamic]common.DeviceEntry, 0, 8, context.temp_allocator),
	}
	err := common.addDevice(&account.devices, account.first.key, 1_000)
	assert(err == .None, fmt.tprintf("expected the account key as a device, got %v", err))
	return account
}

// The account of a test's whole client, whose only device has its account key.
testDeviceAccountOf :: proc(state: ^State, userID: int) -> TestDeviceAccount {
	account := testDeviceAccount(userID)
	privateKey, privateOK := common.identityPrivateKeyFromHex(state.config.private_key)
	publicKey, publicOK := common.identityPublicKeyFromHex(state.config.public_key)
	assert(privateOK && publicOK, "expected the profile's account key")
	account.first = {privateKey, common.DevicePublicKeyBytes(publicKey)}
	account.devices[0].deviceKey = account.first.key
	return account
}

// Every request for device lists goes out and nothing answers it.
testListsBridgeTakesAll :: proc(
	transport: ^ClientServerTransport,
	userID: int,
	names: []common.DeviceListName,
) -> bool {
	return true
}

// ServerDeviceLists to state with lists that it asked for.
testApplyDeviceLists :: proc(state: ^State, serverID, userID: int, lists: ..[]u8) {
	event := ClientTransportRuntimeEvent {
		kind              = .DeviceListsReceived,
		serverID          = serverID,
		peerUserID        = userID,
		deviceListsResult = .Fetched,
	}
	for list in lists {
		append(&event.deviceLists, slice.clone(list))
	}
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

TestDeviceAccount_key :: proc(account: TestDeviceAccount) -> common.IdentityPublicKeyBytes {
	return common.IdentityPublicKeyBytes(account.first.key)
}

TestDeviceAccount_add :: proc(account: ^TestDeviceAccount, now: u64) -> TestDevice {
	device := testDevice()
	err := common.addDevice(&account.devices, device.key, now)
	assert(err == .None, fmt.tprintf("expected a device added, got %v", err))
	return device
}

TestDeviceAccount_remove :: proc(account: ^TestDeviceAccount, device: TestDevice, now: u64) {
	err := common.removeDevice(&account.devices, device.key, now)
	assert(err == .None, fmt.tprintf("expected a device removed, got %v", err))
}

// A list of the account's devices as they are now.
TestDeviceAccount_list :: proc(account: TestDeviceAccount, createdAt: u64) -> []u8 {
	list := make([]u8, common.deviceListSize(len(account.devices)), context.temp_allocator)
	_, err := common.signDeviceList(account.first.privateKey, createdAt, account.devices[:], list)
	assert(err == .None, fmt.tprintf("expected a signed list, got %v", err))
	return list
}

testListName :: proc(list: []u8) -> common.DeviceListName {
	return common.deviceListName(common.hashDeviceList(list))
}

// The lists' names as a signature has them.
testListNames :: proc(lists: ..[]u8) -> (names: common.DeviceListNames) {
	for list in lists {
		names.names[names.count] = testListName(list)
		names.count += 1
	}
	slice.sort_by(
		names.names[:names.count],
		proc(a, b: common.DeviceListName) -> bool {
			a, b := a, b
			return string(a[:]) < string(b[:])
		},
	)
	return names
}

// keys' encryption keys, signed by one of the account's devices for a server.
testBundleOfKeys :: proc(
	account: TestDeviceAccount,
	device: TestDevice,
	serverKey: common.IdentityPublicKeyBytes,
	keys: common.UserKeyBundle,
	createdAt: u64,
	lists: ..[]u8,
) -> common.UserKeyBundle {
	bundle, err := common.signDeviceKeyBundle(
		device.privateKey,
		TestDeviceAccount_key(account),
		testListNames(..lists),
		serverKey,
		keys.encryptionPublicKey,
		keys.kemPublicKey,
		createdAt,
	)
	assert(err == .None, fmt.tprintf("expected a signed bundle, got %v", err))
	return common.UserKeyBundle_fromDeviceKeyBundle(
		bundle,
		TestDeviceAccount_key(account),
		account.userID,
	)
}

// The same with new encryption keys.
testBundleOf :: proc(
	account: TestDeviceAccount,
	device: TestDevice,
	serverKey: common.IdentityPublicKeyBytes,
	createdAt: u64,
	lists: ..[]u8,
) -> common.UserKeyBundle {
	keys := e2eeTestBundle(E2EETestPeer{userID = account.userID, privateKey = device.privateKey})
	return testBundleOfKeys(account, device, serverKey, keys, createdAt, ..lists)
}

// What the server says the account's digest is, when it has these devices and bundles.
testAccountDigest :: proc(
	account: TestDeviceAccount,
	devices: []common.DeviceEntry,
	bundles: ..common.UserKeyBundle,
) -> common.UserKeyDigest {
	digests := make([dynamic]common.DeviceBundleDigest, 0, len(bundles), context.temp_allocator)
	for bundle in bundles {
		device := account.first.key
		for entry in devices {
			if bundle.deviceTag == common.deviceTag(entry.deviceKey) {
				device = entry.deviceKey
			}
		}
		append(
			&digests,
			common.DeviceBundleDigest {
				deviceKey = device,
				digest = common.encryptionKeyBundleDigest(
					common.IdentityPublicKeyBytes(device),
					bundle.encryptionPublicKey,
					bundle.kemAlgorithm,
					common.kemPublicKeyDigest(bundle.kemPublicKey),
					bundle.createdAt,
				),
			},
		)
	}
	return common.UserKeyDigest {
		userId = account.userID,
		digest = common.accountKeyDigest(TestDeviceAccount_key(account), devices, digests[:]),
	}
}
