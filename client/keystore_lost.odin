package client

import "../common"
import "core:slice"

// What a key store has about lost computers of the account (#86 package MD6, format 13,
// docs/plan/2026-12-24-multi-device.md, sections 8.1, 11.4 and 12.2):
//
// - lostDevices: the user's word about each that has been used on this store (lost_devices.odin).
// - takenBack: the contacts of whom a lost computer had said something that nobody else says. The
//   user reads there whose numbers have to be compared again. An entry stays until they are, or
//   until the user has put it away.
// - lostAnswers: what the user said about the people whom a lost computer let into this server's
//   encrypted rooms, here or on another computer (room_undo.odin).

// The most answers that a store keeps. More than there are people in the rooms of a server whom one
// computer let in, and another stolen one cannot fill the disk with them.
LOST_ANSWERS_MAX :: 16_384
// The most of them from one other computer, or a stolen one that nobody has missed yet could take
// the place of all the others. An encrypted room has 100 people, so that is 40 full rooms.
LOST_ANSWERS_OF_ONE_MAX :: LOST_ANSWERS_MAX / 4

KeyStoreTakenBack :: struct {
	userID:    int,
	deviceKey: common.DevicePublicKeyBytes, // the lost computer
	at:        i64, // Unix seconds, when it was taken back
	// It had said that the user compared the numbers.
	mark:      bool,
	// It alone had said that this is the contact's account key. The pin stays, because the server
	// has given out keys of that account, but it is not confirmed (KeyPin.restoredFrom), and a
	// message by the contact does not change that: whoever put a false key there can write one.
	key:       bool,
}

KeyStoreLostAnswer :: struct {
	deviceKey:    common.DevicePublicKeyBytes, // the lost computer
	using answer: common.LostAnswer,
	toldBy:       common.DevicePublicKeyBytes, // where the user said it, zeros for here
	// By this computer's clock (Unix milliseconds): when the user said it here, or when it arrived.
	heardAt:      u64,
}

// Format 13, hex. told_by is left out for an answer that was given here, and user_id for one about
// who may invite people.
KeyStoreFileTakenBack :: struct {
	user_id:    int,
	device_key: string,
	at:         i64,
	mark:       bool,
	key:        bool,
}

KeyStoreFileLostAnswer :: struct {
	device_key:  string,
	room_id:     int,
	user_id:     Maybe(int) `json:"user_id,omitempty"`,
	did:         int, // common.LostDeeds as a number
	stays:       bool,
	answered_at: u64, // Unix milliseconds
	told_by:     string `json:"told_by,omitempty"`,
	heard_at:    u64,
}

keyStoreTakenBackFromFile :: proc(
	file: KeyStoreFileTakenBack,
) -> (
	entry: KeyStoreTakenBack,
	ok: bool,
) {
	common.decodeHexIntoBuffer(file.device_key, entry.deviceKey[:]) or_return
	entry.userID, entry.at, entry.mark, entry.key = file.user_id, file.at, file.mark, file.key
	return entry, entry.userID > 0 && (entry.mark || entry.key)
}

keyStoreTakenBackToFile :: proc(entry: KeyStoreTakenBack) -> KeyStoreFileTakenBack {
	entry := entry
	return {
		user_id = entry.userID,
		device_key = common.encodeBytesToHex(entry.deviceKey[:]),
		at = entry.at,
		mark = entry.mark,
		key = entry.key,
	}
}

keyStoreLostAnswerFromFile :: proc(
	file: KeyStoreFileLostAnswer,
) -> (
	entry: KeyStoreLostAnswer,
	ok: bool,
) {
	common.decodeHexIntoBuffer(file.device_key, entry.deviceKey[:]) or_return
	if len(file.told_by) > 0 {
		common.decodeHexIntoBuffer(file.told_by, entry.toldBy[:]) or_return
	}
	if file.did <= 0 || file.did > int(max(u8)) {
		return {}, false
	}
	entry.answer = {
		roomID     = file.room_id,
		userID     = file.user_id.? or_else 0,
		deeds      = transmute(common.LostDeeds)u8(file.did),
		stays      = file.stays,
		answeredAt = file.answered_at,
	}
	entry.heardAt = file.heard_at
	return entry, common.LostAnswer_isValid(entry.answer)
}

keyStoreLostAnswerToFile :: proc(entry: KeyStoreLostAnswer) -> (file: KeyStoreFileLostAnswer) {
	entry := entry
	file = {
		device_key  = common.encodeBytesToHex(entry.deviceKey[:]),
		room_id     = entry.roomID,
		did         = int(transmute(u8)entry.deeds),
		stays       = entry.stays,
		answered_at = entry.answeredAt,
		heard_at    = entry.heardAt,
	}
	if entry.userID != 0 {
		file.user_id = entry.userID
	}
	if entry.toldBy != {} {
		file.told_by = common.encodeBytesToHex(entry.toldBy[:])
	}
	return
}

// ── Taking back ──────────────────────────────────────────────────

// Takes back what the lost computers said, which are named by the keys that they have now. The
// second time changes nothing. known has the account's own devices, now is in Unix seconds.
KeyStore_takeBack :: proc(
	store: ^KeyStore,
	known: ^common.KnownDeviceLists,
	lostDevices: []common.LostDevice,
	now: i64,
) -> (
	changed: bool,
) {
	for lost in lostDevices {
		if slice.contains(store.lostDevices[:], lost) {
			continue
		}
		KeyStore_takeBackOne(
			store,
			common.KnownDeviceLists_currentDevice(known, lost.deviceKey),
			lost,
			now,
		)
		#reverse for other, index in store.lostDevices {
			if other.deviceKey == lost.deviceKey {
				ordered_remove(&store.lostDevices, index)
			}
		}
		append(&store.lostDevices, lost)
		changed = true
	}
	return changed
}

@(private = "file")
KeyStore_takeBackOne :: proc(
	store: ^KeyStore,
	lostKey: common.DevicePublicKeyBytes,
	lost: common.LostDevice,
	now: i64,
) {
	#reverse for &pin, index in store.pins {
		wasVerified, wasVouched := KeyPin_isVerified(pin), KeyPin_isVouched(pin)
		if !KeyPin_takeBack(&pin, lostKey, lost) {
			continue
		}
		isVerified := KeyPin_isVerified(pin)
		entry := KeyStoreTakenBack {
			userID    = pin.userID,
			deviceKey = lostKey,
			at        = now,
			mark      = wasVerified && !isVerified,
			key       = wasVouched && !KeyPin_isVouched(pin) && !isVerified,
		}
		if entry.key && len(pin.bundles) == 0 {
			// The server was never seen to have this key, so there is nothing to it but that word.
			// The account is met anew when it is needed.
			KeyPin_deinit(&pin)
			ordered_remove(&store.pins, index)
			entry.key = false
		} else if entry.key {
			pin.restoredFrom = max(pin.restoredFrom, i64(lost.saidAt / 1_000))
		}
		if entry.mark || entry.key {
			KeyStore_noteTakenBack(store, entry)
		}
	}
	#reverse for answer, index in store.lostAnswers {
		if answer.toldBy == lostKey &&
		   lostDeviceCanHaveSaid(lost, i64(answer.heardAt / 1_000)) {
			ordered_remove(&store.lostAnswers, index)
		}
	}
}

// Drops what lostKey said, and what others had from it. Returns whether there was any.
@(private = "file")
KeyPin_takeBack :: proc(
	pin: ^KeyPin,
	lostKey: common.DevicePublicKeyBytes,
	lost: common.LostDevice,
) -> (
	changed: bool,
) {
	#reverse for &source, index in pin.sources {
		if source.deviceKey != lostKey &&
		   !slice.contains(source.via[:source.viaCount], lostKey) {
			continue
		}
		for at in ([?]^i64{&source.vouchedAt, &source.verifiedAt}) {
			if at^ != 0 && lostDeviceCanHaveSaid(lost, at^) {
				at^ = 0
				changed = true
			}
		}
		if source.vouchedAt == 0 && source.verifiedAt == 0 {
			ordered_remove(&pin.sources, index)
		}
	}
	return changed
}

// Of what two lost computers said of one contact the last one is named.
@(private = "file")
KeyStore_noteTakenBack :: proc(store: ^KeyStore, entry: KeyStoreTakenBack) {
	entry := entry
	#reverse for other, index in store.takenBack {
		if other.userID == entry.userID {
			entry.mark ||= other.mark
			entry.key ||= other.key
			ordered_remove(&store.takenBack, index)
		}
	}
	append(&store.takenBack, entry)
}

KeyStore_takenBackOf :: proc(store: ^KeyStore, userID: int) -> ^KeyStoreTakenBack {
	for &entry in store.takenBack {
		if entry.userID == userID {
			return &entry
		}
	}
	return nil
}

// Ends what does not need the user any more: the numbers were compared again, here or on another
// computer, or another computer knows the key without the lost one. Returns whether anything did.
KeyStore_settleTakenBack :: proc(store: ^KeyStore) -> (changed: bool) {
	#reverse for &entry, index in store.takenBack {
		pinIndex := KeyStore_pinIndex(store^, entry.userID)
		if pinIndex < 0 {
			continue
		}
		pin := &store.pins[pinIndex]
		before := entry
		if KeyPin_isVerified(pin^) {
			if entry.key {
				pin.restoredFrom = 0
			}
			entry.mark, entry.key = false, false
		} else if entry.key && pin.restoredFrom == 0 {
			entry.key = false
		}
		changed ||= entry != before
		if !entry.mark && !entry.key {
			ordered_remove(&store.takenBack, index)
		}
	}
	return changed
}

// The user has read that the numbers of this contact have to be compared again, or of everybody
// with 0. What the dialog that compares them says stays.
KeyStore_putAwayTakenBack :: proc(store: ^KeyStore, userID := 0) -> (changed: bool) {
	#reverse for &entry, index in store.takenBack {
		if (userID == 0 || entry.userID == userID) && entry.mark {
			entry.mark = false
			changed = true
			if !entry.key {
				ordered_remove(&store.takenBack, index)
			}
		}
	}
	return changed
}

// ── The answers about rooms ──────────────────────────────────────

// Of each computer there is one answer to a question, the last that it gave. Which of them counts
// is asked when it is needed. So the answers of a computer that is called lost later take nothing
// with them that the user has said on another one.

// When an answer was given, as far as this computer can tell: never later than it was heard here.
// Otherwise a stolen computer that nobody has missed yet could date one so far ahead that nothing
// outranks it any more.
@(private = "file")
lostAnswerTime :: proc(answer: KeyStoreLostAnswer) -> u64 {
	return min(answer.answeredAt, answer.heardAt)
}

// How far ahead another computer's clock may be for an answer to be counted on from there.
@(private = "file")
LOST_ANSWER_AHEAD_MS :: 24 * 60 * 60 * 1_000

// The date that answer has itself, of those that were heard in the same millisecond. One from a
// clock that is a little ahead says which of them the user gave last. One that no clock can have
// says nothing: it is from when it was heard.
@(private = "file")
lostAnswerDate :: proc(answer: KeyStoreLostAnswer) -> u64 {
	ahead := answer.answeredAt - lostAnswerTime(answer)
	return ahead <= LOST_ANSWER_AHEAD_MS ? answer.answeredAt : answer.heardAt
}

// Whether answer counts and not other, of two to one question: the later one does. The clocks of
// two computers can both be ahead of this one's, and it hears of both at once when it starts. Then
// their own dates decide. The order is the same whichever is heard first.
@(private = "file")
lostAnswerCountsMore :: proc(answer, other: KeyStoreLostAnswer) -> bool {
	at, otherAt := lostAnswerTime(answer), lostAnswerTime(other)
	if at != otherAt {
		return at > otherAt
	}
	date, otherDate := lostAnswerDate(answer), lostAnswerDate(other)
	if date != otherDate {
		return date > otherDate
	}
	return lostAnswerIsSafer(answer, other)
}

// Of two from the same millisecond the one counts that takes somebody out: the other one can still
// be given.
@(private = "file")
lostAnswerIsSafer :: proc(answer, other: common.LostAnswer) -> bool {
	if answer.stays != other.stays {
		return other.stays
	}
	return transmute(u8)answer.deeds > transmute(u8)other.deeds
}

@(private = "file")
lostAnswerIsTo :: proc(answer, other: KeyStoreLostAnswer) -> bool {
	return(
		answer.deviceKey == other.deviceKey &&
		answer.roomID == other.roomID &&
		answer.userID == other.userID \
	)
}

// Notes answer under key if it counts more than the one there.
@(private = "file")
lostAnswerNote :: proc(answers: ^map[$K]KeyStoreLostAnswer, key: K, answer: KeyStoreLostAnswer) {
	if other, isAnswered := answers[key]; !isAnswered || lostAnswerCountsMore(answer, other) {
		answers[key] = answer
	}
}

// The answers that count in a room, about what the lost computer did to each account there: the
// last one that the user gave, on whichever computer. Temporary.
KeyStore_lostAnswersIn :: proc(
	store: KeyStore,
	deviceKey: common.DevicePublicKeyBytes,
	roomID: int,
) -> map[int]KeyStoreLostAnswer {
	answers := make(map[int]KeyStoreLostAnswer, context.temp_allocator)
	for answer in store.lostAnswers {
		if answer.deviceKey == deviceKey && answer.roomID == roomID {
			lostAnswerNote(&answers, answer.userID, answer)
		}
	}
	return answers
}

// What this computer tells the others: the answers that were given here and count. Of one that the
// user has changed on another computer since, that one is told by the other. Temporary.
KeyStore_lostAnswersToTell :: proc(
	store: KeyStore,
	deviceKey: common.DevicePublicKeyBytes,
) -> [dynamic]common.LostAnswer {
	answers := make(map[[2]int]KeyStoreLostAnswer, context.temp_allocator)
	for answer in store.lostAnswers {
		if answer.deviceKey == deviceKey {
			lostAnswerNote(&answers, [2]int{answer.roomID, answer.userID}, answer)
		}
	}
	told := make([dynamic]common.LostAnswer, 0, len(answers), context.temp_allocator)
	for _, answer in answers {
		if answer.toldBy == {} {
			append(&told, answer.answer)
		}
	}
	slice.sort_by(told[:], common.lostAnswerIsBefore)
	return told
}

KeyStore_lostAnswer :: proc(
	store: KeyStore,
	deviceKey: common.DevicePublicKeyBytes,
	roomID, userID: int,
) -> (
	answer: KeyStoreLostAnswer,
	found: bool,
) {
	return KeyStore_lostAnswersIn(store, deviceKey, roomID)[userID]
}

// Takes in an answer from another computer or another store. Returns whether it is new. Two by one
// computer go by what that one says: a server can hand an old message out again.
KeyStore_hearLostAnswer :: proc(store: ^KeyStore, answer: KeyStoreLostAnswer) -> bool {
	if !common.LostAnswer_isValid(answer.answer) {
		return false
	}
	ofThatOne := 0
	for &known in store.lostAnswers {
		if known.toldBy != answer.toldBy {
			continue
		}
		ofThatOne += 1
		if !lostAnswerIsTo(known, answer) {
			continue
		}
		if answer.answeredAt < known.answeredAt ||
		   (answer.answeredAt == known.answeredAt && !lostAnswerIsSafer(answer, known)) {
			return false
		}
		known = answer
		return true
	}
	if answer.toldBy != {} && ofThatOne >= LOST_ANSWERS_OF_ONE_MAX {
		return false
	}
	if len(store.lostAnswers) >= LOST_ANSWERS_MAX {
		// What the user says here has room before what another computer says, which can be a
		// stolen one that nobody has missed yet.
		told := -1
		for known, index in store.lostAnswers {
			if answer.toldBy == {} && known.toldBy != {} {
				told = index
				break
			}
		}
		if told < 0 {
			return false
		}
		ordered_remove(&store.lostAnswers, told)
	}
	append(&store.lostAnswers, answer)
	return true
}

// The user answers here, at now (Unix milliseconds). That counts, whatever was heard before.
//
// The others compare it with what they have. An earlier answer may be from a computer whose clock
// is ahead, and that one would not take this one for later. So it is dated just after the earlier
// one, but not to a day that no clock can be at.
KeyStore_giveLostAnswer :: proc(
	store: ^KeyStore,
	deviceKey: common.DevicePublicKeyBytes,
	answer: common.LostAnswer,
	now: u64,
) {
	given := KeyStoreLostAnswer {
		deviceKey = deviceKey,
		answer    = answer,
		heardAt   = now,
	}
	given.answeredAt = now
	#reverse for &known, index in store.lostAnswers {
		if !lostAnswerIsTo(known, given) {
			continue
		}
		if known.answeredAt < now + LOST_ANSWER_AHEAD_MS {
			given.answeredAt = max(given.answeredAt, known.answeredAt + 1)
		}
		if known.toldBy == {} {
			ordered_remove(&store.lostAnswers, index)
		} else {
			// Also when this computer's clock was put back since.
			known.heardAt = min(known.heardAt, max(now, 1) - 1)
		}
	}
	KeyStore_hearLostAnswer(store, given)
}

// Gives answers another author or another lost computer. Two that are the same then become one.
@(private = "file")
KeyStore_moveLostAnswer :: proc(store: ^KeyStore, index: int, moved: KeyStoreLostAnswer) {
	ordered_remove(&store.lostAnswers, index)
	KeyStore_hearLostAnswer(store, moved)
}

// The store came with a copy of a profile, or a backup, from another computer: what was answered on
// that one is its word (KeyStore_marksCameFrom). None of it was heard later than now, whatever that
// one's clock said (at is in Unix seconds, now in milliseconds).
KeyStore_answersCameFrom :: proc(
	store: ^KeyStore,
	from: common.DevicePublicKeyBytes,
	at: i64,
	now: u64,
) -> (
	changed: bool,
) {
	for &answer in store.lostAnswers {
		if answer.heardAt > now {
			answer.heardAt = now
			changed = true
		}
	}
	#reverse for answer, index in store.lostAnswers {
		if answer.toldBy == {} {
			moved := answer
			moved.toldBy, moved.heardAt = from, min(u64(max(at, 1)) * 1_000 + 999, now)
			KeyStore_moveLostAnswer(store, index, moved)
			changed = true
		}
	}
	return changed
}

KeyStore_answersAreOwn :: proc(
	store: ^KeyStore,
	ownDevice: common.DevicePublicKeyBytes,
) -> (
	changed: bool,
) {
	#reverse for answer, index in store.lostAnswers {
		if answer.toldBy == ownDevice {
			moved := answer
			moved.toldBy = {}
			KeyStore_moveLostAnswer(store, index, moved)
			changed = true
		}
	}
	return changed
}

// As KeyStore_sourcesFollow, for the keys that answers name.
KeyStore_answersFollow :: proc(
	store: ^KeyStore,
	account, current: common.DevicePublicKeyBytes,
) -> (
	changed: bool,
) {
	#reverse for answer, index in store.lostAnswers {
		if answer.toldBy != account && answer.deviceKey != account {
			continue
		}
		moved := answer
		if moved.toldBy == account {
			moved.toldBy = current
		}
		if moved.deviceKey == account {
			moved.deviceKey = current
		}
		KeyStore_moveLostAnswer(store, index, moved)
		changed = true
	}
	return changed
}

// What another store of this account knows that this one lacks, for a restore. The words about lost
// computers are used again on what comes out of it, when it is read.
KeyStore_takeLost :: proc(store: ^KeyStore, other: KeyStore) {
	clear(&store.lostDevices)
	for entry in other.takenBack {
		if KeyStore_takenBackOf(store, entry.userID) == nil {
			append(&store.takenBack, entry)
		}
	}
	for answer in other.lostAnswers {
		KeyStore_hearLostAnswer(store, answer)
	}
}
