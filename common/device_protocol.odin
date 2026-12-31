package common

import "core:slice"

// Several devices per account on the wire (#86, protocol 50,
// docs/plan/2026-12-24-multi-device.md, section 6).
//
// ClientAuthRequest carries the device's key and names the account (ClientIdentityPayload,
// ClientSignInClaims), sealed since protocol 56. On an account with one device that has never been
// locked, the two are the same key. The server looks up the account by the account key and then the
// device. Everything it says about devices is sealed, and it says the same about an account that
// does not exist as about a device that is not on the list:
//
//   ServerDeviceListRequired  the device is not known for this account key: send its lists
//   ServerDeviceRefused       the device cannot sign in, and why; the session ends
//
// Until the package that lets an account have a second device (MD5), a server refuses every list
// and every device key that is not the account key (DEVICE_LISTS_ENABLED).

// The gate, for the server and the client. An account cannot have a second device before every
// part of HayChat knows devices (MD5), or that device would miss messages. Until then the client
// makes no list, and the router refuses every list and every device key that is not the account
// key. check.sh fails if a normal build takes them, and the tests of what comes after the gate run
// in a build with it open.
DEVICE_LISTS_ENABLED :: #config(HAYCHAT_TEST_DEVICE_LISTS, false)

// What a signature in ClientAuthRequest covers besides the handshake's own values. accountKey is
// the account the device signs in to. registering (protocol 25, D12): the client asks to sign up
// with an invite code even when the server is Open; a key that already owns an account signs in as
// usual. renameAccount: the user changed the display name on this device since its last sign-in
// here, so the account takes the nickname beside the claims. Without it an account keeps the name
// it has, and two devices with different display names no longer rename it back and forth.
ClientSignInClaims :: struct {
	accountKey:    IdentityPublicKeyBytes,
	registering:   bool,
	renameAccount: bool,
}

// What ServerAuthSuccess says about the device that signed in. listNames are the account's newest
// lists on the server: the client uploads those of its own that are not among them and fetches the
// ones it lacks. Owned once decoded.
//
// The sign-in number finds copies of a profile (section 10.1), which have the same keys. The
// server counts a device's sign-ins, and number is this one's. The client stores it and then
// confirms it (ClientConfirmSignIn). confirmed is the last number that this device key confirmed:
// if it is higher than the one the client has stored, somebody else has used the key in between. A
// client that finds itself to be a copy stores and confirms nothing, so the other one is not taken
// for a copy as well. The server can claim any number, so a client must not do much on the strength
// of it.
SignInDevice :: struct {
	listNames: [dynamic]DeviceListName,
	number:    u64,
	confirmed: u64,
}

// The highest sign-in number, far from any real one. The database keeps them as BIGINT.
SIGN_IN_NUMBER_MAX :: u64(1) << 62

// The number to store and confirm after a sign-in, and whether the profile is a copy (then there
// is none). stored is the last number this client stored for the server, 0 for none: a profile
// from before the numbers, or a new one. A server whose database was restored gives lower numbers
// again; the client then goes on from its own.
signInNumberToConfirm :: proc(device: SignInDevice, stored: u64) -> (number: u64, isCopy: bool) {
	if stored > 0 && device.confirmed > stored {
		return 0, true
	}
	return min(max(device.number, stored + 1), SIGN_IN_NUMBER_MAX), false
}

// ClientConfirmSignIn: the client has stored this sign-in number. The server takes any number
// above the last confirmed one and up to SIGN_IN_NUMBER_MAX, goes on counting from the highest,
// and answers nothing.
ClientConfirmSignInPayload :: struct {
	number: u64,
}

// ServerDeviceListRequired: see the top of this file. The session may send only
// ClientStoreDeviceLists, at most DEVICE_LIST_SIGN_IN_PACKETS_MAX times, and is closed after
// DEVICE_LIST_SIGN_IN_SECONDS. While the lists are not enough, the answer to each is this message
// again, and after the last one ServerDeviceRefused NotListed.
ServerDeviceListRequiredPayload :: struct {}

DEVICE_LIST_SIGN_IN_PACKETS_MAX :: 3
DEVICE_LIST_SIGN_IN_SECONDS :: 60
// The largest of those packets: DEVICE_LISTS_PER_PACKET_MAX of the largest lists, the empty bundle
// and the packet around them.
DEVICE_LIST_SIGN_IN_PACKET_MAX_BYTES :: 16 * 1024

// Why a device cannot sign in. New values go at the end.
DeviceRefusal :: enum u8 {
	// The lists that the client sent do not make it a device of an account that exists here, or
	// there is no such account that could be created. One answer for every case.
	NotListed = 0,
	// A list that the account key signed removes the device. lists has it, so the client can check.
	Removed = 1,
	// The account has DEVICES_ACTIVE_MAX active devices that come before this one. lists has the
	// account's newest lists: only the holder of the account key can get this far.
	TooManyDevices = 2,
	// The server does not take lists or other devices yet.
	NotSupported = 3,
}

// The sentence for each refusal, so that the server's log and every client say the same.
deviceRefusalMessage :: proc(refusal: DeviceRefusal) -> string {
	switch refusal {
	case .NotListed:
		return "This device is not on the account's device list"
	case .Removed:
		return "This device was removed from the account"
	case .TooManyDevices:
		return "This account already has five devices. Remove one first."
	case .NotSupported:
		return DEVICE_LISTS_NOT_SUPPORTED_MESSAGE
	}
	return "This device cannot sign in"
}

DEVICE_LISTS_NOT_SUPPORTED_MESSAGE :: "This server does not support more than one device yet"
DEVICE_LISTS_INVALID_MESSAGE :: "Invalid device lists"
DEVICE_LISTS_RATE_MESSAGE :: "Too many device lists. Try again in a minute."
SIGN_IN_NUMBER_INVALID_MESSAGE :: "Invalid sign-in number"

// ServerDeviceRefused ends a sign-in, or the session of a device that was just removed. lists is
// owned once decoded.
ServerDeviceRefusedPayload :: struct {
	refusal: DeviceRefusal,
	lists:   [dynamic][]u8,
}

// How many lists one packet carries, and how often a session may send some.
DEVICE_LISTS_PER_PACKET_MAX :: 4
DEVICE_LIST_PACKETS_PER_MINUTE :: 10
// How many ClientFetchDeviceLists a session may send at once, and how many come back each second.
DEVICE_LIST_FETCHES_BURST :: 60
DEVICE_LIST_FETCHES_PER_SECOND :: 1
// The most newest lists of one account that an answer carries. Independent changes make two at
// once, or one for each active device at worst; more only if somebody makes them on purpose.
DEVICE_LISTS_SERVED_MAX :: 16

// ClientStoreDeviceLists: 1..DEVICE_LISTS_PER_PACKET_MAX lists of one account, signed by its
// account key, so anybody may bring them. bundle, with hasBundle, is the key bundle of a device
// that is active in these lists, which also have to contain every list that the bundle names
// (bundleVersion 3), and only for the session's own account. The server stores the lists first and
// then the bundle, in one step: an account that gets a new device key, for instance when it is
// locked, would otherwise have no key for a moment that anybody may encrypt for. Answered with
// ServerDeviceLists, or in a sign-in, where a bundle has no place, with the sign-in's result. If
// only the bundle is refused, ServerProtocolError says so as well, as for
// ClientPublishEncryptionKey. lists is owned once decoded.
ClientStoreDeviceListsPayload :: struct {
	lists:     [dynamic][]u8,
	bundle:    UserKeyBundle,
	hasBundle: bool,
}

// ClientFetchDeviceLists: lists of an account that the client heard the names of and does not
// have, 1..DEVICE_LISTS_SERVED_MAX of them. Answered with ServerDeviceLists. names is owned once
// decoded.
ClientFetchDeviceListsPayload :: struct {
	userId: int,
	names:  [dynamic]DeviceListName,
}

// What became of ClientStoreDeviceLists. New values go at the end.
DeviceListsResult :: enum u8 {
	// The answer to a fetch.
	Fetched = 0,
	// At least one list was stored.
	Stored = 1,
	// Nothing in the lists is new here. For a client whose change another device made as well,
	// this means that it is done.
	NothingNew = 2,
	// The account has DEVICE_LISTS_KNOWN_MAX lists, or would have more than DEVICES_EVER_MAX
	// devices. A list that removes an active device is never refused for this.
	Full = 3,
	// No such account, or one that this account may not see.
	Unknown = 4,
}

// ServerDeviceLists: after a fetch the lists asked for that the server has, after a store the
// account's newest lists that were not in the request, at most DEVICE_LISTS_SERVED_MAX. userId is
// 0 for Unknown. lists is owned once decoded.
ServerDeviceListsPayload :: struct {
	userId: int,
	result: DeviceListsResult,
	lists:  [dynamic][]u8,
}

// ServerUserDevicesChanged: the server stored a list of an account, to every session that may see
// it, its own included. It says nothing more: the client fetches the account's keys, which come
// with its lists.
ServerUserDevicesChangedPayload :: struct {
	userId: int,
}

// One of the account's devices as the server sees it. lastSeenDay is the day it last signed in or
// left, in days since 1 January 1970 (UTC), 0 if the server never saw it.
AccountDevice :: struct {
	deviceKey:   DevicePublicKeyBytes,
	lastSeenDay: int,
	isOnline:    bool,
}

// ServerAccountDevices (protocol 57): the account's devices that were not removed, to those that
// are signed in, whenever one of them comes or goes. An account with one device gets none. Nobody
// else hears of it (docs/plan/2026-12-24-multi-device.md, section 9.2). It says nothing about which
// devices an account has: only its signed lists do. devices is owned once decoded.
ServerAccountDevicesPayload :: struct {
	devices: [dynamic]AccountDevice,
}

ServerAccountDevicesPayload_deinit :: proc(payload: ^ServerAccountDevicesPayload) {
	delete(payload.devices)
	payload.devices = nil
}

// One device list of an account in ServerUserKeys. list is owned once decoded.
UserDeviceList :: struct {
	userId: int,
	list:   []u8,
}

deviceListsClone :: proc(lists: [][]u8) -> [dynamic][]u8 {
	copies := make([dynamic][]u8, 0, len(lists))
	for list in lists {
		append(&copies, slice.clone(list))
	}
	return copies
}

deviceListsDelete :: proc(lists: ^[dynamic][]u8) {
	for list in lists {
		delete(list)
	}
	delete(lists^)
	lists^ = nil
}

userDeviceListsDelete :: proc(lists: ^[dynamic]UserDeviceList) {
	for list in lists {
		delete(list.list)
	}
	delete(lists^)
	lists^ = nil
}

ClientStoreDeviceListsPayload_deinit :: proc(payload: ^ClientStoreDeviceListsPayload) {
	deviceListsDelete(&payload.lists)
}

ClientFetchDeviceListsPayload_deinit :: proc(payload: ^ClientFetchDeviceListsPayload) {
	delete(payload.names)
	payload.names = nil
}

ServerDeviceRefusedPayload_deinit :: proc(payload: ^ServerDeviceRefusedPayload) {
	deviceListsDelete(&payload.lists)
}

ServerDeviceListsPayload_deinit :: proc(payload: ^ServerDeviceListsPayload) {
	deviceListsDelete(&payload.lists)
}

// The account whose lists these are, or false if there are none or too many, if one of them is not
// a valid list, or if they are not all of one account. Every signature is checked.
deviceListsAccount :: proc(lists: [][]u8) -> (accountKey: IdentityPublicKeyBytes, ok: bool) {
	if len(lists) == 0 || len(lists) > DEVICE_LISTS_PER_PACKET_MAX {
		return {}, false
	}
	buffer: [DEVICES_EVER_MAX]DeviceEntry
	for data, index in lists {
		list, err := decodeDeviceList(data, buffer[:])
		if err != .None || (index > 0 && list.accountKey != accountKey) {
			return {}, false
		}
		accountKey = list.accountKey
		if _, err = verifyDeviceList(data, accountKey, buffer[:]); err != .None {
			return {}, false
		}
	}
	return accountKey, true
}

// The bundle versions on the wire. Version 2 is signed by the account key alone
// (EncryptionKeyBundle), version 3 by a device (DeviceKeyBundle).
KEY_BUNDLE_VERSION_ACCOUNT :: u8(2)
KEY_BUNDLE_VERSION_DEVICE :: u8(3)

UserKeyBundle_toDeviceKeyBundle :: proc(bundle: UserKeyBundle) -> DeviceKeyBundle {
	return DeviceKeyBundle {
		encryptionPublicKey = bundle.encryptionPublicKey,
		kemAlgorithm = bundle.kemAlgorithm,
		kemPublicKey = bundle.kemPublicKey,
		createdAt = bundle.createdAt,
		signed = DeviceSignature {
			tag = bundle.deviceTag,
			lists = bundle.deviceLists,
			signature = bundle.signature,
		},
	}
}

UserKeyBundle_fromDeviceKeyBundle :: proc(
	bundle: DeviceKeyBundle,
	accountKey: IdentityPublicKeyBytes,
	userID: int,
) -> UserKeyBundle {
	return UserKeyBundle {
		userId = userID,
		identityPublicKey = accountKey,
		encryptionPublicKey = bundle.encryptionPublicKey,
		kemAlgorithm = bundle.kemAlgorithm,
		kemPublicKey = bundle.kemPublicKey,
		createdAt = bundle.createdAt,
		signature = bundle.signed.signature,
		bundleVersion = KEY_BUNDLE_VERSION_DEVICE,
		deviceTag = bundle.signed.tag,
		deviceLists = bundle.signed.lists,
	}
}

// Checks a bundle of either version against what the reader knows of the account, whose key known
// holds. The device of a version 2 bundle is the account key itself, as long as no known list
// removes it.
checkUserKeyBundle :: proc(
	bundle: ^UserKeyBundle,
	serverIdentityPublicKey: IdentityPublicKeyBytes,
	known: ^KnownDeviceLists,
) -> (
	result: DeviceSignatureResult,
	device: DeviceEntry,
	err: EncryptionKeyBundleError,
) {
	if bundle.identityPublicKey != known.accountKey {
		return .BadSignature, {}, .BadSignature
	}
	switch bundle.bundleVersion {
	case KEY_BUNDLE_VERSION_ACCOUNT:
		checkEncryptionKeyBundle(UserKeyBundle_toEncryptionKeyBundle(bundle^)) or_return
		device = accountKeyDevice(known.accountKey)
		_, active := deviceStatus(known.accountKey, known.devices[:], device.deviceKey)
		return active ? .Valid : .RemovedDevice, device, .None
	case KEY_BUNDLE_VERSION_DEVICE:
		deviceBundle := UserKeyBundle_toDeviceKeyBundle(bundle^)
		return checkDeviceKeyBundle(&deviceBundle, serverIdentityPublicKey, known)
	}
	return .BadFormat, {}, .BadSignature
}

// ---------------------------------------------------------------------------------------------
// Database IPC (server/database_devices.odin).

// What the database says of the device in a sign-in.
DatabaseDeviceStatus :: enum u8 {
	// It signs in, or without an account signs up.
	Accepted,
	// Not a device of the account, or no such account and not the account key either.
	NotListed,
	Removed,
	TooMany,
}

// Whether a device may be signed in to an account with these merged devices (none: only its account
// key, without a list).
signInDeviceStatus :: proc(
	accountKey: IdentityPublicKeyBytes,
	merged: []DeviceEntry,
	deviceKey: DevicePublicKeyBytes,
) -> DatabaseDeviceStatus {
	buffer: [DEVICES_ACTIVE_MAX]DeviceEntry
	for device in activeDevices(accountKey, merged, &buffer) {
		if device.deviceKey == deviceKey {
			return .Accepted
		}
	}
	for device in merged {
		if device.deviceKey == deviceKey {
			return device.removedAt != 0 ? .Removed : .TooMany
		}
	}
	return .NotListed
}

DatabaseSignInDevice :: struct {
	status:  DatabaseDeviceStatus,
	signIn:  SignInDevice, // Accepted with an account; listNames owned
	lists:   [dynamic][]u8, // Removed and TooMany: the account's newest lists, owned
	changed: DatabaseDevicesChange, // what the lists that the session brought changed
	// Accepted with an account: ServerAuthSuccess.historyId (protocol 53), read here because this
	// is the one statement that every sign-in runs, a sign-up too.
	historyId: HistoryID,
	// Protocol 57: Accepted with an account that has several devices, owned.
	seen:      [dynamic]AccountDevice,
}

// An account's devices after a list was stored: all of them, and the newest lists. The router ends
// the sessions of those that are no longer active, and tells everybody who can see the account.
// Nothing is set unless stored. devices and lists are owned. droppedBundles says that a bundle went
// with it, so its device has to publish a new one. Protocol 55: roomUpdates (owned) is what was
// written to the member logs of the account's encrypted rooms.
DatabaseDevicesChange :: struct {
	stored:         bool,
	userId:         int,
	accountKey:     IdentityPublicKeyBytes,
	devices:        [dynamic]DeviceEntry,
	lists:          [dynamic][]u8,
	droppedBundles: bool,
	roomUpdates:    [dynamic]RoomLogUpdate,
}

DatabaseDevicesAction :: enum u8 {
	Store,
	Fetch,
	ConfirmSignIn,
	Left, // Protocol 57
}

// Store uses accountKey and lists (owned; the router checked every signature), and with hasBundle
// bundle, which is deviceKey's and belongs to the requester's own account. Fetch uses userId and
// names (owned). ConfirmSignIn uses deviceKey, the session's, and number. Left uses deviceKey,
// whose last session ended.
DatabaseDevicesRequest :: struct {
	action:          DatabaseDevicesAction,
	requesterUserId: int,
	accountKey:      IdentityPublicKeyBytes,
	lists:           [dynamic][]u8,
	bundle:          UserKeyBundle,
	hasBundle:       bool,
	deviceKey:       DevicePublicKeyBytes,
	userId:          int,
	names:           [dynamic]DeviceListName,
	number:          u64,
	serverIdentityPublicKey: IdentityPublicKeyBytes, // Protocol 55, for Store
}

// userId, result and lists (owned) are ServerDeviceLists' fields. published is what became of the
// bundle. seen (owned) is Left's: the devices of the account that were not removed, if there are
// several.
DatabaseDevicesResult :: struct {
	action:    DatabaseDevicesAction,
	userId:    int,
	result:    DeviceListsResult,
	lists:     [dynamic][]u8,
	changed:   DatabaseDevicesChange,
	published: DatabasePublishEncryptionKeyResult,
	seen:      [dynamic]AccountDevice,
}

// What a start of the server does, and a new database connection after one was lost (protocol 55,
// docs/plan/2026-12-24-multi-device.md 8.1): writes what the member logs of the encrypted rooms
// lack about devices. changedWithinSeconds (0 at a start, when there are no sessions) asks for the
// devices of every account whose list was stored in that time as well, because the answer to the
// request that stored it may be lost.
DatabaseRepairDevicesRequest :: struct {
	changedWithinSeconds:    int,
	serverIdentityPublicKey: IdentityPublicKeyBytes,
}

// Everything is owned. incomplete: the database failed on the way, and the request has to be made
// again; what is here was done.
DatabaseRepairDevicesResult :: struct {
	changes:     [dynamic]DatabaseDevicesChange,
	roomUpdates: [dynamic]RoomLogUpdate,
	incomplete:  bool,
}

DatabaseRepairDevicesResult_deinit :: proc(result: ^DatabaseRepairDevicesResult) {
	for &change in result.changes {
		DatabaseDevicesChange_deinit(&change)
	}
	delete(result.changes)
	roomLogUpdatesDelete(&result.roomUpdates)
	result^ = {}
}

DatabaseSignInDevice_deinit :: proc(device: ^DatabaseSignInDevice) {
	delete(device.signIn.listNames)
	deviceListsDelete(&device.lists)
	DatabaseDevicesChange_deinit(&device.changed)
	delete(device.seen)
	device^ = {}
}

DatabaseDevicesChange_deinit :: proc(change: ^DatabaseDevicesChange) {
	delete(change.devices)
	deviceListsDelete(&change.lists)
	roomLogUpdatesDelete(&change.roomUpdates)
	change^ = {}
}

DatabaseDevicesRequest_deinit :: proc(request: ^DatabaseDevicesRequest) {
	deviceListsDelete(&request.lists)
	delete(request.names)
	request.names = nil
}

DatabaseDevicesResult_deinit :: proc(result: ^DatabaseDevicesResult) {
	deviceListsDelete(&result.lists)
	DatabaseDevicesChange_deinit(&result.changed)
	delete(result.seen)
}
