package client

import "../common"
import "core:crypto"
import "core:fmt"
import "core:slice"

// Sends the account's other computers what they do not have yet (own_messages.odin), one message at
// a time on each server. The cursors move when the server says that it has stored the message. So a
// message that is lost on the way, or whose answer is, goes out again.

OwnMessageSendBridge :: proc(
	transport: ^ClientServerTransport,
	payload: common.ClientOwnDeviceMessagePayload,
) -> bool
OwnMessagesFetchBridge :: proc(transport: ^ClientServerTransport, afterID: int) -> bool
OwnMessagesConfirmBridge :: proc(
	transport: ^ClientServerTransport,
	ids: []int,
	missed: bool,
) -> bool

// Sends go through these, with the network worker's lock; tests swap them under
// e2eeSendBridgeTestMutex.
ownMessageSendBridge: OwnMessageSendBridge = ClientServerTransport_sendOwnDeviceMessage
ownMessagesFetchBridge: OwnMessagesFetchBridge = ClientServerTransport_fetchOwnDeviceMessages
ownMessagesConfirmBridge: OwnMessagesConfirmBridge =
	ClientServerTransport_confirmOwnDeviceMessages

OWN_MESSAGES_TICK_MS :: 100
// Without an answer after this a message counts as lost.
OWN_MESSAGE_ANSWER_TIMEOUT_MS :: 30_000
// How many of the messages that the server takes at once news leave for urgent ones.
OWN_MESSAGES_KEPT_FOR_URGENT :: 4
// The next try after a refusal that the account's keys or lists were the reason for, after one that
// was not for the rate, and for a device whose mailbox is full.
OWN_MESSAGE_KEYS_PAUSE_MS :: 5_000
OWN_MESSAGE_FAILED_PAUSE_MS :: 60_000
OWN_MESSAGE_FULL_PAUSE_MS :: 10 * 60_000
// After the first refusal for the rate. Each further one doubles it, up to the pause above.
OWN_MESSAGE_RATE_PAUSE_MS :: 1_000

// One message on its way.
OwnMessageSending :: struct {
	number:  u64, // 0: none
	sentMS:  i64,
	lane:    OwnMessageLane,
	upTo:    u64,
	set:     u64, // the route's set that it is a part of, or 0
	isLast:  bool,
	devices: [dynamic; common.OWN_DEVICE_RECIPIENTS_MAX]common.DevicePublicKeyBytes,
}

// What this client has sent in one session, counted as the server does it (RequestBucket_take). So
// it waits by itself instead of being refused.
OwnMessagePace :: struct {
	spent: f64,
	atMS:  i64,
}

// Whether the server takes one more now, and left others after it.
OwnMessagePace_has :: proc(
	pace: ^OwnMessagePace,
	burst, perSecond: int,
	nowMS: i64,
	left := 0,
) -> bool {
	pace.spent = max(pace.spent - f64(nowMS - pace.atMS) / 1_000 * f64(perSecond), 0)
	pace.atMS = nowMS
	return pace.spent + f64(1 + left) <= f64(burst)
}

// The part of own messages that is about one server's session.
OwnMessageSession :: struct {
	serverID:    int,
	number:      u64, // the last message's
	sending:     OwnMessageSending,
	pace:        OwnMessagePace,
	pausedUntil: [OwnMessageLane]i64,
	// Refusals for the rate since the last message that was stored.
	tooFast:     uint,
	// When the account's keys may be asked for again.
	keysNextMS:  i64,
	using read:  OwnMessageReading,
}

// Whether a message of the lane may go out now. News go at the server's rate and never wait for a
// refusal, or a full set for a new computer would hold up what is urgent as well.
@(private = "file")
OwnMessageSession_maySend :: proc(
	session: ^OwnMessageSession,
	lane: OwnMessageLane,
	nowMS: i64,
) -> bool {
	return(
		nowMS >= session.pausedUntil[lane] &&
		OwnMessagePace_has(
			&session.pace,
			common.OWN_DEVICE_MESSAGES_BURST,
			common.OWN_DEVICE_MESSAGES_PER_SECOND,
			nowMS,
			left = lane == .News ? OWN_MESSAGES_KEPT_FOR_URGENT : 0,
		) \
	)
}

// Nothing goes out before untilMS.
@(private = "file")
OwnMessageSession_pause :: proc(session: ^OwnMessageSession, untilMS: i64) {
	for &until in session.pausedUntil {
		until = untilMS
	}
}

OwnMessageSession_deinit :: proc(session: ^OwnMessageSession) {
	OwnMessageReading_deinit(&session.read)
	session^ = {}
}

// The server's session, made when missing. Valid until the next one is made.
State_ownMessageSession :: proc(state: ^State, serverID: int) -> ^OwnMessageSession {
	sessions := &state.ownMessages.sessions
	for &session in sessions {
		if session.serverID == serverID {
			return &session
		}
	}
	append(sessions, OwnMessageSession{serverID = serverID})
	return &sessions[len(sessions) - 1]
}

// The profile is closed.
State_ownMessagesClose :: proc(state: ^State) {
	if state.ownMessages.isLoaded && state.ownMessages.isChanged {
		State_ownMessagesSave(state)
	}
	OwnMessages_deinit(&state.ownMessages)
}

// The connection began or ended: nothing is on its way.
State_ownMessagesReset :: proc(state: ^State, serverID: int) {
	for &session in state.ownMessages.sessions {
		if session.serverID == serverID {
			restoredSince := session.restoredSinceMS
			OwnMessageSession_deinit(&session)
			session.serverID = serverID
			session.restoredSinceMS = restoredSince
		}
	}
}

// Periodic work (State_e2eeTick). Nothing is done for an account with one computer. Returns whether
// the window may have to show something else now.
State_ownMessagesTick :: proc(state: ^State) -> (changed: bool) {
	nowMS := State_e2eeNowMS(state)
	if nowMS < state.ownMessages.nextMS {
		return false
	}
	state.ownMessages.nextMS = nowMS + OWN_MESSAGES_TICK_MS
	hasOthers := false
	for server in state.config.servers {
		if State_isServerConnected(state, server.id) {
			changed |= State_ownDevicesAwaitedTick(state, server.id)
			hasOthers ||= State_ownHasOtherDevices(state, server.id)
		}
	}
	if !hasOthers {
		return changed
	}
	own, ok := State_ownMessages(state)
	if !ok {
		return changed
	}
	State_ownFactsTick(state)
	State_ownMessagesTidy(state)
	for server in state.config.servers {
		if State_isServerConnected(state, server.id) &&
		   State_ownHasOtherDevices(state, server.id) {
			State_ownMessagesRead(state, server.id)
			State_ownMessagesSend(state, server.id)
		}
	}
	if own.isChanged &&
	   nowMS >= own.saveNextMS &&
	   nowMS - own.savedMS >= OWN_MESSAGES_SAVE_INTERVAL_MS {
		State_ownMessagesSave(state)
	}
	return changed
}

@(private = "file")
State_ownMessagesSend :: proc(state: ^State, serverID: int) {
	own := &state.ownMessages
	session := State_ownMessageSession(state, serverID)
	nowMS := State_e2eeNowMS(state)
	if session.sending.number != 0 {
		if nowMS - session.sending.sentMS < OWN_MESSAGE_ANSWER_TIMEOUT_MS {
			return
		}
		session.sending = {}
	}
	pin := State_ownPin(state, serverID)
	if pin == nil {
		return
	}
	serverKey := State_e2eeServer(state, serverID).store.serverPublicKey
	buffer: [common.DEVICES_ACTIVE_MAX]^KeyPinBundle
	bundles := KeyPin_sealingBundles(pin, &buffer)
	first: OwnRoute
	lane: OwnMessageLane
	found, lacksKey := false, false
	search: for wanted in ([?]OwnMessageLane{.Urgent, .News}) {
		if !OwnMessageSession_maySend(session, wanted, nowMS) {
			continue
		}
		for bundle in bundles {
			if bundle.deviceKey == own.deviceKey {
				continue
			}
			route := OwnMessages_route(own, serverKey, bundle.deviceKey)
			if route.fullUntil[wanted] > nowMS || !OwnMessages_lacks(own, route^, wanted) {
				continue
			}
			if bundle.kemKey == nil {
				lacksKey = true
				continue
			}
			first, lane, found = route^, wanted, true
			break search
		}
	}
	if (!found && !lacksKey) || State_ownDevicesAwaited(state, serverID) {
		return
	}
	// The keys of the account's own devices are fetched like a contact's, once something is to be
	// sealed to them. While it is not certain which devices there are, nothing goes out. A device
	// whose key does not come, or fails its check, does not hold up the others.
	isKnown := State_ownDevicesKnown(state, serverID)
	if (lacksKey || !isKnown) && nowMS >= session.keysNextMS {
		pause := isKnown ? OWN_MESSAGE_FAILED_PAUSE_MS : OWN_MESSAGE_KEYS_PAUSE_MS
		session.keysNextMS = nowMS + i64(pause)
		State_e2eeRequestUserKeys(state, serverID, {pin.userID})
	}
	if !found || !isKnown {
		return
	}

	plaintext: [common.OWN_DEVICE_PLAINTEXT_MAX_BYTES]u8
	defer crypto.zero_explicit(&plaintext, size_of(plaintext))
	items := common.ownItemsWriter(plaintext[:], ownNowMS())
	sending := OwnMessageSending {
		number = session.number + 1,
		sentMS = nowMS,
		lane   = lane,
		set    = lane == .News ? first.set : 0,
	}
	sending.upTo, sending.isLast = OwnMessages_fill(own, first, lane, &items)
	recipients: [dynamic; common.OWN_DEVICE_RECIPIENTS_MAX]common.EnvelopeRecipient
	for bundle in bundles {
		if bundle.deviceKey == own.deviceKey || bundle.kemKey == nil {
			continue
		}
		route := OwnMessages_route(own, serverKey, bundle.deviceKey)
		isFirst := bundle.deviceKey == first.deviceKey
		if isFirst ||
		   (route.fullUntil[lane] <= nowMS &&
				   OwnMessages_lackTheSame(own, first, route^, lane, sending.upTo)) {
			append(&sending.devices, bundle.deviceKey)
			append(
				&recipients,
				common.EnvelopeRecipient {
					pin.userID,
					bundle.encryptionPublicKey,
					bundle.kemKey,
				},
			)
		}
	}
	if !slice.contains(sending.devices[:], first.deviceKey) ||
	   !State_sendOwnMessage(
			   state,
			   serverID,
			   sending.number,
			   lane == .Urgent,
			   common.OwnItemsWriter_plaintext(items),
			   recipients[:],
		   ) {
		OwnMessageSession_pause(session, nowMS + OWN_MESSAGE_KEYS_PAUSE_MS)
		return
	}
	session.pace.spent += 1
	session.number = sending.number
	session.sending = sending
}

@(private = "file")
State_sendOwnMessage :: proc(
	state: ^State,
	serverID: int,
	number: u64,
	isUrgent: bool,
	plaintext: []u8,
	recipients: []common.EnvelopeRecipient,
) -> bool {
	transportIndex := State_selectedTransportIndexForServerID(state^, serverID)
	accountKey := common.identityPublicKeyFromHex(state.config.public_key) or_return
	signingKey, problem := State_messageSigningKey(state, serverID)
	defer MessageSigningKey_wipe(&signingKey)
	if transportIndex < 0 || len(problem) > 0 {
		return false
	}
	envelope := make([]u8, common.sealedEnvelopeV3Size(len(plaintext), len(recipients)))
	defer delete(envelope)
	n, err := common.sealOwnDeviceMessage(
		{
			serverIdentityPublicKey = State_e2eeServer(state, serverID).store.serverPublicKey,
			accountKey = accountKey,
			deviceKey = state.ownMessages.deviceKey,
		},
		plaintext,
		recipients,
		signingKey,
		envelope,
	)
	if err != .None {
		fmt.println("[Warning] Could not encrypt a message for the other computers:", err)
		return false
	}
	ClientNetworkWorker_lock(state.networkWorker)
	defer ClientNetworkWorker_unlock(state.networkWorker)
	return ownMessageSendBridge(
		&state.serverTransports[transportIndex],
		{
			number = number,
			urgent = isUrgent,
			envelope = envelope[:n],
			signer = common.MessageSigningKey_signer(signingKey),
		},
	)
}

// ServerOwnDeviceMessageResult.
State_ownMessageAnswered :: proc(
	state: ^State,
	serverID: int,
	answer: common.ServerOwnDeviceMessageResultPayload,
) {
	own := &state.ownMessages
	session := State_ownMessageSession(state, serverID)
	sending := session.sending
	if answer.number == 0 || answer.number != sending.number {
		return
	}
	session.sending = {}
	session.tooFast = answer.result == .TooFast ? session.tooFast + 1 : 0
	own.nextMS = 0
	nowMS := State_e2eeNowMS(state)
	serverKey := State_e2eeServer(state, serverID).store.serverPublicKey
	switch answer.result {
	case .Stored:
		for deviceKey in sending.devices {
			route := OwnMessages_route(own, serverKey, deviceKey)
			if sending.lane == .News && route.set != sending.set {
				continue // it began to get everything meanwhile
			}
			route.told[sending.lane] = max(route.told[sending.lane], sending.upTo)
			if sending.set != 0 {
				route.nextPart += 1
				route.set = sending.isLast ? 0 : route.set
			}
		}
		own.isChanged = true
	case .MailboxFull:
		// The others get it without them. If the server names none, everybody waits. Where there is
		// no room for news there still is some for what is urgent.
		for deviceKey in sending.devices {
			if len(answer.full) == 0 || slice.contains(answer.full[:], deviceKey) {
				route := OwnMessages_route(own, serverKey, deviceKey)
				route.fullUntil[.News] = nowMS + OWN_MESSAGE_FULL_PAUSE_MS
				if sending.lane == .Urgent {
					route.fullUntil[.Urgent] = nowMS + OWN_MESSAGE_FULL_PAUSE_MS
				}
			}
		}
	case .OutdatedKeys:
		State_e2eeAskAgain(state, serverID, State_selfUserID(state, serverID))
		OwnMessageSession_pause(session, nowMS + OWN_MESSAGE_KEYS_PAUSE_MS)
	case .UnknownDeviceList:
		State_ownListsRefused(state, serverID)
		OwnMessageSession_pause(session, nowMS + OWN_MESSAGE_KEYS_PAUSE_MS)
	case .TooFast:
		// It counts otherwise than this client, or a message was long on its way.
		session.pace.spent = common.OWN_DEVICE_MESSAGES_BURST
		doubled := i64(OWN_MESSAGE_RATE_PAUSE_MS) << min(session.tooFast - 1, 6)
		OwnMessageSession_pause(session, nowMS + min(doubled, OWN_MESSAGE_FAILED_PAUSE_MS))
	case .Failed, .Invalid:
		session.pausedUntil[sending.lane] = nowMS + OWN_MESSAGE_FAILED_PAUSE_MS
	}
	#partial switch answer.result {
	case .TooFast, .Failed, .Invalid:
		fmt.printfln(
			"[Warning] Server %d did not take a message for the account's other computers: %v",
			serverID,
			answer.result,
		)
	}
}

// Devices that came online have room for more soon: they read what is there.
State_ownDevicesCame :: proc(state: ^State, serverID: int, devices: []common.AccountDevice) {
	index := State_e2eeServerIndex(state^, serverID)
	if index < 0 {
		return
	}
	for &route in state.ownMessages.routes {
		for device in devices {
			if device.isOnline &&
			   device.deviceKey == route.deviceKey &&
			   route.serverKey == state.e2ee[index].store.serverPublicKey {
				soon := State_e2eeNowMS(state) + OWN_MESSAGE_KEYS_PAUSE_MS
				for &until in route.fullUntil {
					until = min(until, soon)
				}
			}
		}
	}
	state.ownMessages.nextMS = 0
}
