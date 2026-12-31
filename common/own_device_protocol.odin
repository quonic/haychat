package common

// The packets for messages between the computers of one account (#86 package MD6, protocol 59,
// docs/plan/2026-12-24-multi-device.md, sections 11.4 and 12.2). What is in such a message only the
// account's devices can read: own_device_messages.odin.
//
// A device sends one with ClientOwnDeviceMessage, for some or all of the account's other devices,
// and hears with ServerOwnDeviceMessageResult what became of it. The server keeps it for each of
// those devices until that one has confirmed it (ClientConfirmOwnDeviceMessages), and hands it out
// at once to a device that is online, and to one that asks (ClientFetchOwnDeviceMessages, once
// after its sign-in). It drops
//
// - what was stored OWN_DEVICE_MESSAGE_DAYS_MAX days ago, and tells the device that it missed
//   something with the next page (missed),
// - what is for a device that does not count any more, or was sent by one, with the list that
//   says so.
//
// Room for every device: OWN_DEVICE_MAILBOX_MAX_BYTES. Each of the up to four other devices may
// fill a quarter of it, so none can use up the others' room. Of its quarter the last
// OWN_DEVICE_MAILBOX_URGENT_BYTES are for messages marked as urgent: what must not wait behind a
// flood of news about contacts (OwnItemKind_isUrgent). A message without room is not stored for
// anybody, and its sender keeps it and tries again.
//
// The server cannot check the mark, and it need not: it changes only what a device can do with its
// own quarter.
//
// An account with one device never sends or gets any of these.

OWN_DEVICE_MESSAGE_DAYS_MAX :: 30

OWN_DEVICE_MAILBOX_MAX_BYTES :: 4 * 1024 * 1024
OWN_DEVICE_MAILBOX_SENDER_MAX_BYTES :: OWN_DEVICE_MAILBOX_MAX_BYTES / OWN_DEVICE_RECIPIENTS_MAX
OWN_DEVICE_MAILBOX_URGENT_BYTES :: 256 * 1024

// What one stored message counts for each device it is for: the signed core and that device's wrap.
ownDeviceMessageCost :: proc(coreLength: int) -> int {
	return coreLength + ENVELOPE_V3_WRAP_SIZE
}

// A message with every wrap it can have.
OWN_DEVICE_ENVELOPE_MAX_BYTES :: SEALED_ENVELOPE_CORE_MAX_BYTES +
	OWN_DEVICE_RECIPIENTS_MAX * ENVELOPE_V3_WRAP_SIZE

// Of each session: messages, and the other two packets together.
OWN_DEVICE_MESSAGES_BURST :: 32
OWN_DEVICE_MESSAGES_PER_SECOND :: 4
OWN_DEVICE_REQUESTS_BURST :: 64
OWN_DEVICE_REQUESTS_PER_SECOND :: 8

// The most messages in one page, about 75 KB.
OWN_DEVICE_MESSAGES_PAGE_MAX :: 8
OWN_DEVICE_CONFIRMED_MAX :: 64

OWN_DEVICE_REQUEST_INVALID_MESSAGE :: "Invalid message between your computers"

// Whether a message with such an item is sent as an urgent one.
OwnItemKind_isUrgent :: proc(kind: OwnItemKind) -> bool {
	#partial switch kind {
	case .SendEverything, .LockedAccountKey, .RemovedDeviceAnswers:
		return true
	}
	return false
}

// number is the sender's, and comes back with the answer. envelope is a whole version 3 envelope
// (sealOwnDeviceMessage), owned once decoded.
ClientOwnDeviceMessagePayload :: struct {
	number:   u64,
	urgent:   bool,
	envelope: []u8,
	signer:   MessageSigner `cbor_tag:"signer"`,
}

OwnDeviceMessageResult :: enum u8 {
	Stored,
	// There is no room for one of the devices (ServerOwnDeviceMessageResultPayload.full). The
	// sender goes on with the others, and tries again for these later.
	MailboxFull,
	// A wrap names no current key of another active device of the account. The sender fetches the
	// account's keys and seals again.
	OutdatedKeys,
	// The signature names a device list that the server does not have, or none although it has
	// some: the two have to exchange the account's lists first.
	UnknownDeviceList,
	// More than OWN_DEVICE_MESSAGES_PER_SECOND.
	TooFast,
	// Not a message that this device may send.
	Invalid,
	// The database did not take it. The sender tries again later.
	Failed,
}

ServerOwnDeviceMessageResultPayload :: struct {
	number: u64,
	result: OwnDeviceMessageResult,
	full:   [dynamic]DevicePublicKeyBytes, // owned once decoded
}

// Asks for the stored messages of the session's device with a higher ID than afterId, oldest first.
ClientFetchOwnDeviceMessagesPayload :: struct {
	afterId: int,
}

// As the server hands it to a device: the signed core, the device's own part of the envelope
// (directMessageOwnWrap) and the signer, which says whose signature it is. Owned once decoded.
OwnDeviceMessage :: struct {
	id:       int,
	envelope: []u8,
	ownWrap:  []u8,
	signer:   MessageSigner `cbor_tag:"signer"`,
}

// The answer, and with one message what was stored for the device just now. isPage tells them
// apart. hasMore: there are more behind the last one. missed: the server dropped messages for this
// device because it did not come for them; it says so until the device has confirmed it.
ServerOwnDeviceMessagesPayload :: struct {
	messages: [dynamic]OwnDeviceMessage,
	isPage:   bool,
	hasMore:  bool,
	missed:   bool,
}

// The device has what these messages said on its disk, or will never read them, and the server
// drops them. missed: it heard that it missed something. Has no answer.
ClientConfirmOwnDeviceMessagesPayload :: struct {
	ids:    [dynamic]int, // owned once decoded, at most OWN_DEVICE_CONFIRMED_MAX
	missed: bool,
}

OwnDeviceMessage_deinit :: proc(message: ^OwnDeviceMessage) {
	delete(message.envelope)
	delete(message.ownWrap)
	message^ = {}
}

OwnDeviceMessages_deinit :: proc(messages: ^[dynamic]OwnDeviceMessage) {
	for &message in messages {
		OwnDeviceMessage_deinit(&message)
	}
	delete(messages^)
	messages^ = nil
}

ClientOwnDeviceMessagePayload_deinit :: proc(payload: ^ClientOwnDeviceMessagePayload) {
	delete(payload.envelope)
	payload.envelope = nil
}

ServerOwnDeviceMessageResultPayload_deinit :: proc(payload: ^ServerOwnDeviceMessageResultPayload) {
	delete(payload.full)
	payload.full = nil
}

ServerOwnDeviceMessagesPayload_deinit :: proc(payload: ^ServerOwnDeviceMessagesPayload) {
	OwnDeviceMessages_deinit(&payload.messages)
}

ClientConfirmOwnDeviceMessagesPayload_deinit :: proc(
	payload: ^ClientConfirmOwnDeviceMessagesPayload,
) {
	delete(payload.ids)
	payload.ids = nil
}

// ---------------------------------------------------------------------------------------------
// Database IPC (server/database_own_devices.odin).

DatabaseOwnDevicesAction :: enum u8 {
	Store,
	Fetch,
	Confirm,
	Expire, // of all accounts
}

// userId and deviceKey are the session's. Store uses urgent, envelope (owned, a whole one that the
// router checked), and signer. Fetch uses afterId. Confirm uses ids (owned) and missed.
DatabaseOwnDevicesRequest :: struct {
	action:    DatabaseOwnDevicesAction,
	userId:    int,
	deviceKey: DevicePublicKeyBytes,
	urgent:    bool,
	envelope:  []u8,
	signer:    MessageSigner,
	afterId:   int,
	ids:       [dynamic]int,
	missed:    bool,
}

// Everything is owned. Store: result, and with MailboxFull full; with Stored id, core, signer and
// what each device gets. Fetch: messages, hasMore and missed. Expire: how many messages went.
DatabaseOwnDevicesResult :: struct {
	action:     DatabaseOwnDevicesAction,
	result:     OwnDeviceMessageResult,
	full:       [dynamic]DevicePublicKeyBytes,
	id:         int,
	core:       []u8,
	signer:     MessageSigner,
	recipients: [dynamic]DirectMessageDeviceWrap,
	messages:   [dynamic]OwnDeviceMessage,
	hasMore:    bool,
	missed:     bool,
	expired:    int,
}

DatabaseOwnDevicesRequest_deinit :: proc(request: ^DatabaseOwnDevicesRequest) {
	delete(request.envelope)
	delete(request.ids)
	request^ = {}
}

DatabaseOwnDevicesResult_deinit :: proc(result: ^DatabaseOwnDevicesResult) {
	delete(result.full)
	delete(result.core)
	DirectMessageDeviceWraps_deinit(&result.recipients)
	OwnDeviceMessages_deinit(&result.messages)
	result^ = {}
}
