package client

import "../common"
import "core:crypto"
import "core:fmt"
import "core:slice"

// Takes in what the account's other computers say (own_messages.odin).
//
// - A session asks once for what is stored, page by page. What comes later is handed out as it
//   comes. The order does not matter, and taking something twice changes nothing.
// - A message counts only if its signature is by a device of the account that has not been removed,
//   as far as this computer knows. One by an unknown device, or that names a list which is not
//   here, stays on the server, and is read again when the lists have changed.
// - Every item stands for itself (State_receiveOwnItem).
// - A message is confirmed only when all that it changed is on the disk. A crash before that brings
//   it again, and so does a confirmation that the server dropped. One that says nothing here, now
//   or later, is confirmed as well: by a removed device, with a wrong signature, or that does not
//   open.

// Without an answer after this a page is asked for again. The server does not say when it cannot.
OWN_MESSAGES_FETCH_TIMEOUT_MS :: 20_000
// Confirmations are collected for this long. The server takes few of them, each with many messages.
OWN_MESSAGES_CONFIRM_INTERVAL_MS :: 250
// It does not say either when it dropped one. So this long after the last one the client looks
// whether something is still there, and twice as long each time that there is.
OWN_MESSAGES_CHECK_MS :: 30_000
// Room in the server's limit for requests, whose time runs a little differently.
@(private = "file")
OWN_REQUESTS_LEFT :: 4
// When messages that wait for a list, or that could not be stored, are read again. The same goes
// for own-messages.dat when it could not be written.
OWN_MESSAGES_WAIT_MIN_MS :: 10_000
OWN_MESSAGES_WAIT_MAX_MS :: 10 * 60_000
// How long a restored computer waits for the others (plan 10.4).
OWN_DEVICES_AWAITED_MS :: 60_000
// The most contacts of a server that other devices can add here. More than any server has, and a
// stolen device cannot fill the disk with them.
OWN_CONTACTS_TOLD_MAX :: 4_096

// The receiving half of OwnMessageSession.
OwnMessageReading :: struct {
	// The page that was asked for last (0: none is on its way), and behind which message.
	fetchedMS:       i64,
	readUpTo:        int,
	// All that was stored when the session began has been read.
	isRead:          bool,
	// Some of it has to be read again, when, and the pause before that.
	againMS:         i64,
	waitMS:          i64,
	// Done with, as soon as the key stores are on the disk.
	done:            [dynamic]int,
	requests:        OwnMessagePace,
	confirmedMS:     i64, // the last confirmation; 0: none in this session
	// When to look for confirmed messages that are still there (0: not at all), the pause before
	// that, and whether some were.
	checkMS:         i64,
	checkWaitMS:     i64,
	isCheck:         bool,
	missedNoted:     bool,
	// When this session made this computer ask the others for everything; 0: not at all.
	askedMS:         i64,
	// The server has said in this session which devices are online.
	knowsDevices:    bool,
	// The first moment of this run in which a restored computer was signed in here.
	restoredSinceMS: i64,
}

OwnMessageReading_deinit :: proc(read: ^OwnMessageReading) {
	delete(read.done)
	read^ = {}
}

// How far everything that a device had to say has come (SetPart).
OwnSetRead :: struct {
	deviceKey: common.DevicePublicKeyBytes,
	set:       u64,
	nextPart:  int,
	isWhole:   bool,
}

// A room head as another device named it.
OwnHeardHead :: struct {
	digest: OwnDigest,
	from:   common.DevicePublicKeyBytes,
}

// Asks for messages and confirms them.
State_ownMessagesRead :: proc(state: ^State, serverID: int) {
	session := State_ownMessageSession(state, serverID)
	transportIndex := State_selectedTransportIndexForServerID(state^, serverID)
	if transportIndex < 0 {
		return
	}
	transport := &state.serverTransports[transportIndex]
	nowMS := State_e2eeNowMS(state)
	isDue :: proc(atMS, nowMS: i64) -> bool {
		return atMS != 0 && nowMS >= atMS
	}
	if session.isRead && (isDue(session.againMS, nowMS) || isDue(session.checkMS, nowMS)) {
		session.isCheck = isDue(session.checkMS, nowMS)
		session.againMS, session.checkMS, session.readUpTo, session.isRead = 0, 0, 0, false
	}
	isLost :=
		session.fetchedMS != 0 && nowMS - session.fetchedMS >= OWN_MESSAGES_FETCH_TIMEOUT_MS
	if !session.isRead &&
	   (session.fetchedMS == 0 || isLost) &&
	   OwnMessageSession_mayAsk(session, nowMS) {
		session.fetchedMS = nowMS
		session.requests.spent += 1
		ClientNetworkWorker_lock(state.networkWorker)
		ownMessagesFetchBridge(transport, session.readUpTo)
		ClientNetworkWorker_unlock(state.networkWorker)
	}
	if (len(session.done) > 0 || session.missedNoted) &&
	   nowMS - session.confirmedMS >= OWN_MESSAGES_CONFIRM_INTERVAL_MS &&
	   State_ownReceivedIsStored(state) &&
	   OwnMessageSession_mayAsk(session, nowMS) {
		count := min(len(session.done), common.OWN_DEVICE_CONFIRMED_MAX)
		ClientNetworkWorker_lock(state.networkWorker)
		sent := ownMessagesConfirmBridge(transport, session.done[:count], session.missedNoted)
		ClientNetworkWorker_unlock(state.networkWorker)
		if sent {
			remove_range(&session.done, 0, count)
			session.missedNoted = false
			session.requests.spent += 1
			session.confirmedMS = nowMS
			session.checkMS = nowMS + max(session.checkWaitMS, OWN_MESSAGES_CHECK_MS)
		}
	}
}

// Whether the server takes one more fetch or confirmation now.
@(private = "file")
OwnMessageSession_mayAsk :: proc(session: ^OwnMessageSession, nowMS: i64) -> bool {
	return OwnMessagePace_has(
		&session.requests,
		common.OWN_DEVICE_REQUESTS_BURST,
		common.OWN_DEVICE_REQUESTS_PER_SECOND,
		nowMS,
		left = OWN_REQUESTS_LEFT,
	)
}

// Whether every key store that was changed is on the disk. Without a message cache it was written
// at once (State_ownKeepReceived).
@(private = "file")
State_ownReceivedIsStored :: proc(state: ^State) -> bool {
	worker := State_messageCacheWorker(state)
	return(
		len(state.unsavedKeyStores) == 0 &&
		(worker == nil || MessageCacheWorker_keyStoresAreWritten(worker)) \
	)
}

// The worker could not write a key store. What was not confirmed yet is not: it is read again.
State_ownReceivedNotStored :: proc(state: ^State) {
	for &session in state.ownMessages.sessions {
		clear(&session.done)
		OwnMessageSession_readAgain(&session, State_e2eeNowMS(state))
	}
}

@(private = "file")
OwnMessageSession_readAgain :: proc(session: ^OwnMessageSession, nowMS: i64) {
	if session.againMS != 0 {
		return // for another message
	}
	session.waitMS = clamp(2 * session.waitMS, OWN_MESSAGES_WAIT_MIN_MS, OWN_MESSAGES_WAIT_MAX_MS)
	session.againMS = nowMS + session.waitMS
}

// This account's device lists changed: what waited for one is read again at once.
State_ownMessagesListsChanged :: proc(state: ^State, serverID: int) {
	for &session in state.ownMessages.sessions {
		if session.serverID == serverID && session.againMS != 0 {
			session.againMS = 1
			session.waitMS = 0
			state.ownMessages.nextMS = 0
		}
	}
}

// The others answer no more often than once an hour, and with all that they know by then. Whether
// the question is on the disk.
@(private = "file")
OwnMessageSession_askForEverything :: proc(session: ^OwnMessageSession, state: ^State) -> bool {
	nowMS := State_e2eeNowMS(state)
	if session.askedMS != 0 &&
	   nowMS - session.askedMS < OWN_EVERYTHING_INTERVAL_SECONDS * 1_000 {
		return true
	}
	if !State_askForEverything(state) {
		return false
	}
	session.askedMS = nowMS
	return true
}

// ── A message ────────────────────────────────────────────────────

@(private = "file")
OwnMessageOutcome :: enum u8 {
	Done,
	Waits,
	NotStored,
}

// ServerOwnDeviceMessages.
State_receiveOwnMessages :: proc(
	state: ^State,
	serverID: int,
	payload: common.ServerOwnDeviceMessagesPayload,
) {
	own, ok := State_ownMessages(state)
	e2ee, storeOK := State_e2eeEnsureStore(state, serverID)
	if !ok || !storeOK || e2ee == nil {
		return
	}
	session := State_ownMessageSession(state, serverID)
	own.nextMS = 0
	if own.contactsMS != 0 {
		// What was changed here is told to the others, and only what comes now is not.
		State_retellContacts(state)
	}
	State_retellLost(state)
	outcomes := make([]OwnMessageOutcome, len(payload.messages), context.temp_allocator)
	keys := State_directOpenKeys(state, serverID)
	defer DirectOpenKeys_wipe(&keys)
	clear(&own.heardKeys)
	for message, index in payload.messages {
		outcomes[index] = State_receiveOwnMessage(state, serverID, &keys, message, index)
	}
	for index in State_takeHeardKeys(state) {
		outcomes[index] = .NotStored
	}
	learned := make([dynamic]int, 0, 1, context.temp_allocator)
	for e2ee in state.e2ee {
		if e2ee.toldChanged {
			append(&learned, e2ee.serverID)
		}
	}
	isKept := State_ownKeepReceived(state)
	for message, index in payload.messages {
		outcome := outcomes[index]
		if outcome == .Done && isKept {
			if !slice.contains(session.done[:], message.id) {
				append(&session.done, message.id)
			}
		} else {
			OwnMessageSession_readAgain(session, State_e2eeNowMS(state))
		}
	}
	if payload.isPage {
		session.fetchedMS = 0
		if session.isCheck {
			session.isCheck = false
			doubled := max(2 * session.checkWaitMS, OWN_MESSAGES_CHECK_MS)
			session.checkWaitMS = min(doubled, OWN_MESSAGES_WAIT_MAX_MS)
			if len(payload.messages) == 0 {
				session.checkWaitMS = 0
			}
		}
		if payload.hasMore && len(payload.messages) > 0 {
			session.readUpTo = payload.messages[len(payload.messages) - 1].id
		} else {
			session.isRead = true
		}
	}
	for changedID in learned {
		State_directKeysChanged(state, changedID)
	}
	if payload.missed {
		// Said again until it is confirmed, which it is once the question is on the disk.
		session.missedNoted = OwnMessageSession_askForEverything(session, state)
		if !session.missedNoted {
			OwnMessageSession_readAgain(session, State_e2eeNowMS(state))
		}
	}
}

@(private = "file")
State_receiveOwnMessage :: proc(
	state: ^State,
	serverID: int,
	keys: ^DirectOpenKeys,
	message: common.OwnDeviceMessage,
	index: int, // among those that came with it
) -> OwnMessageOutcome {
	known, isKnown := State_accountDevices(state, serverID, keys.ownUserID).?
	if !keys.ready || !keys.hasOwnKeyPair || !isKnown {
		return .Waits
	}
	key, device, found := common.findMessageSigner(&known, message.signer)
	if found != .Valid {
		#partial switch found {
		case .UnknownDevice, .WaitingForLists:
			State_messageSignerWaits(state, serverID, keys.ownUserID, message.signer)
			return .Waits
		}
		return .Done
	}
	fields := common.OwnDeviceAADFields {
		serverIdentityPublicKey = keys.serverIdentityPublicKey,
		accountKey              = keys.ownIdentityPublicKey,
		deviceKey               = device.deviceKey,
	}
	envelope, decodeErr := common.decodeSealedEnvelope(message.envelope)
	fits :=
		decodeErr == .None &&
		common.verifyOwnDeviceEnvelope(envelope, fields, key, keys.ownUserID) == .None
	#partial switch common.judgeMessageSigner(&known, message.signer, device, fits) {
	case .Valid:
	case .UnknownDevice, .WaitingForLists:
		State_messageSignerWaits(state, serverID, keys.ownUserID, message.signer)
		return .Waits
	case:
		return .Done
	}
	if device.deviceKey == state.ownMessages.deviceKey {
		return .Done
	}
	buffer: [common.SEALED_ENVELOPE_CIPHERTEXT_MAX_BYTES]u8
	defer crypto.zero_explicit(&buffer, size_of(buffer))
	plaintext, err := common.openOwnDeviceMessage(
		message.envelope,
		fields,
		key,
		keys.ownUserID,
		keys.ownKeyPair,
		common.directMessageOwnWrap(message.ownWrap),
		keys.ownKEMKey,
		buffer[:],
		keys.olderKeys,
	)
	if err != .None {
		fmt.println("[Warning] A message from another computer of this account does not open:", err)
		// The device that sent it counts it as told. Once in a session is enough: whoever sends one
		// that does not open can send more of them.
		session := State_ownMessageSession(state, serverID)
		if session.askedMS != 0 || OwnMessageSession_askForEverything(session, state) {
			return .Done
		}
		return .NotStored
	}
	items, _ := common.readOwnItems(plaintext)
	from := OwnItemFrom{serverID, device.deviceKey, items.saidAt, index}
	outcome := OwnMessageOutcome.Done
	for item in common.OwnItems_next(&items) {
		if !State_receiveOwnItem(state, from, item) {
			outcome = .NotStored
		}
	}
	if state.ownMessages.contactsMS != 0 {
		State_retellContacts(state, from.deviceKey)
	}
	State_retellLost(state, from.deviceKey)
	return outcome
}

// Writes the key stores that messages have changed. With a message cache its worker does, and the
// messages are confirmed when it is through.
@(private = "file")
State_ownKeepReceived :: proc(state: ^State) -> (isKept: bool) {
	isKept = true
	for &e2ee in state.e2ee {
		if !e2ee.toldChanged {
			continue
		}
		if State_messageCacheWorker(state) != nil && e2ee.store.writable {
			State_e2eeSaveStore(state, &e2ee)
			e2ee.toldChanged = false
			continue
		}
		ok, reason := State_writeKeyStoreNow(state, &e2ee.store, {.Flush})
		if ok {
			e2ee.toldChanged = false
		} else {
			fmt.println("[Warning] What the account's other computers said is not stored:", reason)
			isKept = false
		}
	}
	return isKept
}

// ── An item ──────────────────────────────────────────────────────

OwnItemFrom :: struct {
	serverID:  int, // that the message came through
	deviceKey: common.DevicePublicKeyBytes, // the one that signed it, on the list and not removed
	saidAt:    u64, // Unix milliseconds, by its clock
	message:   int, // which one of those that came together
}

// Takes in one item from another device of this account. This is the only place that looks at the
// kinds. An item may come more than once, late, and in any order, and a stolen computer can send
// whatever it likes until it is removed.
//
// False when it could not be stored: then its message stays on the server and is read again. What
// goes into a key store is only marked there (ServerE2EEState.toldChanged), and State_receiveOwn-
// Messages writes it. The same goes for a locked account key (State_takeHeardKeys). An item that
// does not read, or whose kind this version does not know, is skipped.
State_receiveOwnItem :: proc(state: ^State, from: OwnItemFrom, item: common.OwnItem) -> bool {
	own := &state.ownMessages
	switch item.kind {
	case .SetPart:
		if part, ok := common.decodeOwnSetPart(item.content); ok {
			OwnMessages_readPart(own, from.deviceKey, part)
		}
	case .SendEverything:
		// Nothing is sent to one that is on the list and does not count. If it counts one day it
		// gets everything then.
		others: [dynamic; common.OWN_DEVICE_RECIPIENTS_MAX]common.DevicePublicKeyBytes
		State_ownOtherDevices(state, &others)
		if askedAt, ok := common.decodeOwnSendEverything(item.content);
		   ok && slice.contains(others[:], from.deviceKey) {
			OwnMessages_everythingAsked(own, from.deviceKey, askedAt)
		}
	case .Contact:
		if contact, ok := common.decodeOwnContact(item.content); ok {
			State_receiveOwnContact(state, from, contact)
		}
	case .RoomHead:
		if head, ok := common.decodeOwnRoomHead(item.content); ok {
			State_receiveOwnRoomHead(state, from, head, item.content)
		}
	case .DeviceName:
		if named, ok := common.decodeOwnDeviceName(item.content); ok {
			return State_receiveOwnDeviceName(state, from, named)
		}
	case .LockedAccountKey:
		OwnMessages_hearLockedKey(own, from, item.content)
	case .RemovedDeviceAnswers:
		if answers, ok := common.decodeLostAnswers(item.content); ok {
			return State_receiveOwnLost(state, from, answers)
		}
	}
	return true
}

// The user's word on another computer that one was lost, and what the user answered there about the
// rooms of a server. The account key signed the word, so it counts whoever passes it on, and
// nothing here counts without one. Answers are not signed by it: they are the word of the computer
// that sent them, and are gone with it if that one is lost in its turn (KeyStore_takeBack). The
// lost computer has no say about itself: once it is off the list its messages are not read, and one
// that it sent before that the check here drops.
@(private = "file")
State_receiveOwnLost :: proc(
	state: ^State,
	from: OwnItemFrom,
	answers: common.LostAnswers,
) -> bool {
	answers := answers
	accountKey, _ := common.identityPublicKeyFromHex(state.config.public_key)
	if !common.verifyLostDevice(answers.lost, accountKey) {
		fmt.println("[Warning] A computer was called lost, but not by this account")
		return true
	}
	// This one is in the user's hands. If it were not, it would be off the list and not hear this.
	known := State_ownDeviceLists(state)
	lostKey := common.KnownDeviceLists_currentDevice(known, answers.lost.deviceKey)
	if ownKey, hasKey := Config_deviceKey(state.config); hasKey && lostKey == ownKey {
		fmt.println("[Warning] Another computer of this account calls this one lost. It is not")
		return true
	}
	if !State_learnLostDevice(state, answers.lost) {
		return false
	}
	e2ee := State_e2eeOfServerKey(state, answers.serverIdentityPublicKey)
	if e2ee == nil || State_anyIsLost(state, {from.deviceKey}) {
		return true
	}
	for answer in common.LostAnswers_next(&answers) {
		told := KeyStoreLostAnswer {
			deviceKey = lostKey,
			answer    = answer,
			toldBy    = from.deviceKey,
			heardAt   = ownNowMS(),
		}
		if KeyStore_hearLostAnswer(&e2ee.store, told) {
			e2ee.toldChanged = true
			state.ownMessages.knowsLost = false
			State_roomLostChanged(state)
		}
	}
	return true
}

@(private = "file")
OwnMessages_readPart :: proc(
	own: ^OwnMessages,
	deviceKey: common.DevicePublicKeyBytes,
	part: common.OwnSetPart,
) {
	read: ^OwnSetRead
	for &other in own.sets {
		if other.deviceKey == deviceKey && other.set == part.set {
			read = &other
		}
	}
	if read == nil {
		if part.index != 0 {
			return // its beginning came in an earlier run, or not at all
		}
		append(&own.sets, OwnSetRead{deviceKey = deviceKey, set = part.set})
		read = &own.sets[len(own.sets) - 1]
	}
	if part.index == read.nextPart {
		read.nextPart += 1
		read.isWhole ||= part.isLast
	}
}

// Whether an unchanged client can have said it. What it has from others it has from devices of this
// account, each one named once and never itself, and it had their list when it signed the message.
// So the list is here too.
@(private = "file")
State_ownContactIsPossible :: proc(
	state: ^State,
	from: OwnItemFrom,
	contact: common.OwnContact,
) -> bool {
	contact := contact
	via := contact.via[:contact.viaCount]
	known, _ := State_accountDevices(
		state,
		from.serverID,
		State_selfUserID(state, from.serverID),
	).?
	for deviceKey, index in via {
		if deviceKey == from.deviceKey ||
		   slice.contains(via[:index], deviceKey) ||
		   !deviceIsListed(known.devices[:], deviceKey) {
			return false
		}
	}
	return true
}

// A contact on any server that this computer is on, not only the one that the message came through.
@(private = "file")
State_receiveOwnContact :: proc(
	state: ^State,
	from: OwnItemFrom,
	contact: common.OwnContact,
) {
	contact := contact
	e2ee := State_e2eeOfServerKey(state, contact.serverIdentityPublicKey)
	accountKey, _ := common.identityPublicKeyFromHex(state.config.public_key)
	if e2ee == nil || contact.accountKey == accountKey || contact.accountKey == {} {
		return
	}
	if !State_ownContactIsPossible(state, from, contact) {
		fmt.println("[Warning] Another computer of this account named sources that cannot be so")
		return
	}
	// It may have them from before the account got its passphrase. So this computer knows its own
	// word when that comes back, also if it went by the account key then.
	contact.viaCount = keyPinFollowVia(State_ownDeviceLists(state), &contact.via, contact.viaCount)
	lists := make([dynamic][]u8, 0, contact.listCount, context.temp_allocator)
	for list in common.OwnContact_nextList(&contact) {
		append(&lists, list)
	}
	now := e2eeNowUnix()
	ownDevice := state.ownMessages.deviceKey
	// Said by one that has not heard yet that another one was lost, or before it had. Only what the
	// contact signed counts.
	isTakenBack := State_anyIsLost(state, contact.via[:contact.viaCount])
	pin, hasPin := KeyStore_pin(&e2ee.store, contact.userID)
	if !hasPin {
		// An accepted change is not passed on: this computer sees by itself whose key it is.
		if .KeyChanged in contact.flags ||
		   isTakenBack ||
		   slice.contains(contact.via[:contact.viaCount], ownDevice) ||
		   len(e2ee.store.pins) >= OWN_CONTACTS_TOLD_MAX {
			return
		}
		fresh := KeyPin_init(contact.userID, contact.accountKey, now)
		if .NotConfirmed in contact.flags {
			fresh.restoredFrom = now
		}
		KeyPin_takeKeys(&fresh, e2ee.store.serverPublicKey, nil, lists[:], false)
		KeyPin_hear(&fresh, contact, from.deviceKey, ownDevice, from.saidAt, now, isNew = true)
		KeyStore_setPin(&e2ee.store, fresh)
		// The server says whether it knows the account under the same key.
		ServerE2EEState_user(e2ee, contact.userID).digestWanted = true
		e2ee.toldChanged = true
		State_ownContactLearned(state, contact, learned = len(lists) > 0)
		return
	}
	if pin.known.accountKey != contact.accountKey {
		return // never replaced
	}
	// The letter can have come over another server.
	State_e2eeHeardUntil(state, e2ee.serverID)
	serverKey := e2ee.store.serverPublicKey
	answer := KeyPin_takeKeys(pin, serverKey, nil, lists[:], false, fromElsewhere = true)
	heard :=
		!isTakenBack && KeyPin_hear(pin, contact, from.deviceKey, ownDevice, from.saidAt, now)
	if heard {
		KeyStore_settleTakenBack(&e2ee.store)
	}
	if answer.changed || heard {
		e2ee.toldChanged = true
		if answer.learned {
			State_e2eeAskAgain(state, e2ee.serverID, contact.userID)
		}
		State_ownContactLearned(state, contact, answer.learned)
	}
}

@(private = "file")
State_ownContactLearned :: proc(state: ^State, contact: common.OwnContact, learned: bool) {
	if state.ownMessages.contactsMS == 0 {
		state.ownMessages.contactsMS = State_e2eeNowMS(state)
	}
	if learned {
		State_e2eeShareLists(state, contact.accountKey)
	}
}

// The key store of a server that this computer is on, or nil.
State_e2eeOfServerKey :: proc(
	state: ^State,
	serverKey: common.IdentityPublicKeyBytes,
) -> ^ServerE2EEState {
	for &e2ee in state.e2ee {
		if e2ee.store.loaded && e2ee.store.serverPublicKey == serverKey {
			return &e2ee
		}
	}
	return nil
}

// Another device has checked a room's member log up to head. That is only a reason to ask the
// server for what follows this computer's own head: a room fails only on what is checked here.
@(private = "file")
State_receiveOwnRoomHead :: proc(
	state: ^State,
	from: OwnItemFrom,
	head: common.OwnRoomHead,
	content: []u8,
) {
	own := &state.ownMessages
	e2ee := State_e2eeOfServerKey(state, head.serverIdentityPublicKey)
	if e2ee == nil {
		return
	}
	subject := ownHeadSubject(head)
	heard := OwnHeardHead{ownDigest(.RoomHead, content), from.deviceKey}
	if own.heardHeads[subject].digest == heard.digest {
		return
	}
	known := KeyStore_roomHead(e2ee.store, head.roomID)
	if head.head.version < known.version {
		return
	}
	own.heardHeads[subject] = heard
	if head.head.version > known.version {
		State_roomLogHeardOf(state, e2ee.serverID, head.roomID, head.head.version)
	}
}

// A name for one of the account's devices. The name that was given here stays.
@(private = "file")
State_receiveOwnDeviceName :: proc(
	state: ^State,
	from: OwnItemFrom,
	named: common.OwnDeviceName,
) -> bool {
	if !deviceIsListed(State_ownDeviceLists(state).devices[:], named.deviceKey) {
		return true
	}
	next := Config_clone(state.config)
	defer Config_deinit(&next)
	return(
		!Config_learnDeviceName(
			&next,
			named.deviceKey,
			from.deviceKey,
			named.name,
			named.namedAt,
			ownNowMS(),
		) ||
		State_changeDevices(state, &next) \
	)
}

// ── After a restore ──────────────────────────────────────────────

// Whether this profile was just restored and waits for what the account's other computers know:
// the backup may name devices of contacts that were removed since, and a dishonest server would not
// say so. Nothing is encrypted on that server meanwhile (plan 10.4).
State_ownDevicesAwaited :: proc(state: ^State, serverID: int) -> bool {
	server, ok := State_serverConfig(state, serverID)
	return ok && server.own_devices_awaited
}

// What is said under a message that waits for keys, or for this account's other computers. Static.
State_settingUpText :: proc(state: ^State, serverID: int) -> string {
	return(
		State_ownDevicesAwaited(state, serverID) ? DIRECT_ASKING_OWN_TEXT :
		DIRECT_SETTING_UP_TEXT \
	)
}

// Ends the wait: at once when no other computer of the account is there that could say anything,
// when those that are online have said everything, or after a minute. Those that are offline are
// not waited for. What they know comes when they do.
State_ownDevicesAwaitedTick :: proc(state: ^State, serverID: int) -> (changed: bool) {
	if !State_ownDevicesAwaited(state, serverID) {
		return false
	}
	session := State_ownMessageSession(state, serverID)
	nowMS := State_e2eeNowMS(state)
	if session.restoredSinceMS == 0 {
		session.restoredSinceMS = nowMS
	}
	if nowMS - session.restoredSinceMS < OWN_DEVICES_AWAITED_MS &&
	   !State_ownDevicesHaveSpoken(state, serverID) {
		return false
	}
	server, _ := State_serverConfig(state, serverID)
	server.own_devices_awaited = false
	if state.persistConfig || state.persistDevices {
		// If that fails, the next start waits once more.
		saveConfig(state.config)
	}
	State_directKeysChanged(state, serverID)
	return true
}

@(private = "file")
State_ownDevicesHaveSpoken :: proc(state: ^State, serverID: int) -> bool {
	if !State_ownDevicesKnown(state, serverID) {
		return false
	}
	if !State_ownHasOtherDevices(state, serverID) {
		return true
	}
	session := State_ownMessageSession(state, serverID)
	if !session.isRead || !session.knowsDevices {
		return false
	}
	others: [dynamic; common.OWN_DEVICE_RECIPIENTS_MAX]common.DevicePublicKeyBytes
	State_ownOtherDevices(state, &others)
	for device in State_e2eeServer(state, serverID).accountDevices {
		if !device.isOnline || !slice.contains(others[:], device.deviceKey) {
			continue
		}
		hasSpoken := false
		for read in state.ownMessages.sets {
			hasSpoken ||= read.isWhole && read.deviceKey == device.deviceKey
		}
		if !hasSpoken {
			return false
		}
	}
	return true
}
