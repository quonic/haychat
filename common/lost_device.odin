package common

// A computer of the account that was lost or stolen (#86 package MD6, protocol 60,
// docs/plan/2026-12-24-multi-device.md, sections 8.1, 11.4, 12 and 12.2).
//
// The user's word (LostDevice), LOST_DEVICE_SIZE bytes:
//
//   0   32  the device
//   32  8   since u64, Unix seconds: from when on somebody else may have had it, 0 if the user does
//             not know
//   40  8   saidAt u64, Unix milliseconds, not 0 and not before since
//   48  64  signature: Ed25519(account key, "haychat-lost-device-v1" || account key || [0, 48))
//
//   A device list says that a device was removed, not why. This says why. It is signed by the
//   account key, which is locked with the passphrase, so a thief cannot say it of another computer,
//   nor anything about the stolen one. Whoever has it can pass it on, and taking it twice changes
//   nothing. Of two about one device the later one counts (LostDevice_countsMore).
//
// What the user then says about the encrypted rooms goes to the account's other devices only
// (OwnItemKind.RemovedDeviceAnswers), and the word goes to a server when it is to help
// (ClientRemoveAddedByLost). A server that knows it can do nothing with it but that: it is about
// one device that its own lists show as removed.

LOST_DEVICE_DOMAIN :: "haychat-lost-device-v1"
@(private = "file")
LOST_DEVICE_SIGNED_SIZE :: AUTH_IDENTITY_PUBLIC_KEY_SIZE + 8 + 8
LOST_DEVICE_SIZE :: LOST_DEVICE_SIGNED_SIZE + AUTH_SIGNATURE_SIZE

LostDevice :: struct {
	deviceKey: DevicePublicKeyBytes,
	since:     u64, // Unix seconds, 0: not known
	saidAt:    u64, // Unix milliseconds
	signature: SignatureBytes,
}

// False when the times cannot be so, or without a key.
signLostDevice :: proc(
	accountPrivateKey: IdentityPrivateKeyBytes,
	deviceKey: DevicePublicKeyBytes,
	since, saidAt: u64,
) -> (
	lost: LostDevice,
	ok: bool,
) {
	accountKey := identityPublicKeyFromPrivateKey(accountPrivateKey) or_return
	lost = {
		deviceKey = deviceKey,
		since     = since,
		saidAt    = saidAt,
	}
	LostDevice_timesFit(lost) or_return
	signed := lostDeviceSignedBytes(accountKey, lost)
	lost.signature = signBytes(accountPrivateKey, signed[:]) or_return
	return lost, true
}

// Whether the account key said it.
verifyLostDevice :: proc(lost: LostDevice, accountKey: IdentityPublicKeyBytes) -> bool {
	if !LostDevice_timesFit(lost) {
		return false
	}
	signed := lostDeviceSignedBytes(accountKey, lost)
	return verifySignature(accountKey, signed[:], lost.signature)
}

@(private = "file")
LostDevice_timesFit :: proc(lost: LostDevice) -> bool {
	return lost.saidAt != 0 && lost.since <= lost.saidAt / 1_000
}

@(private = "file")
lostDeviceSignedBytes :: proc(
	accountKey: IdentityPublicKeyBytes,
	lost: LostDevice,
) -> (
	signed: [len(LOST_DEVICE_DOMAIN) + AUTH_IDENTITY_PUBLIC_KEY_SIZE + LOST_DEVICE_SIGNED_SIZE]u8,
) {
	accountKey, encoded := accountKey, encodeLostDevice(lost)
	writer := e2eeWriter(signed[:])
	e2eeWriteString(&writer, LOST_DEVICE_DOMAIN)
	e2eeWriteBytes(&writer, accountKey[:])
	e2eeWriteBytes(&writer, encoded[:LOST_DEVICE_SIGNED_SIZE])
	return signed
}

encodeLostDevice :: proc(lost: LostDevice) -> (encoded: [LOST_DEVICE_SIZE]u8) {
	lost := lost
	writer := e2eeWriter(encoded[:])
	e2eeWriteBytes(&writer, lost.deviceKey[:])
	e2eeWriteU64(&writer, lost.since)
	e2eeWriteU64(&writer, lost.saidAt)
	e2eeWriteBytes(&writer, lost.signature[:])
	return encoded
}

// Its shape only: whether the account said it is verifyLostDevice's to tell.
decodeLostDevice :: proc(data: []u8) -> (lost: LostDevice, ok: bool) {
	if len(data) != LOST_DEVICE_SIZE {
		return {}, false
	}
	reader := e2eeReader(data)
	copy(lost.deviceKey[:], e2eeReadBytes(&reader, AUTH_IDENTITY_PUBLIC_KEY_SIZE))
	lost.since = e2eeReadU64(&reader)
	lost.saidAt = e2eeReadU64(&reader)
	copy(lost.signature[:], e2eeReadBytes(&reader, AUTH_SIGNATURE_SIZE))
	return lost, true
}

// Which of two words about one device counts: the later one. Two computers can say it in the same
// millisecond; then the greater bytes decide, which comes out the same everywhere.
LostDevice_countsMore :: proc(lost, other: LostDevice) -> bool {
	if lost.saidAt != other.saidAt {
		return lost.saidAt > other.saidAt
	}
	a, b := encodeLostDevice(lost), encodeLostDevice(other)
	return bytesCompare(a[:], b[:]) > 0
}

// ---------------------------------------------------------------------------------------------
// The user's answers about the encrypted rooms (section 8.1, D33).
//
// An item of kind RemovedDeviceAnswers is about one lost device and one server:
//
//   0    112  the user's word that the device was lost
//   112  32   the server's identity key, zeros when there are no answers
//   144  26n  the answers, ascending by room and then by account:
//               0   8  the room (i64)
//               8   8  the account that it is about (i64); 0: the room's rule about who may invite
//               16  1  what the lost device did (LostDeeds, not 0)
//               17  1  1 if it stays so, 0 if it is to be undone
//               18  8  when the user said so, Unix milliseconds (u64)
//
//   The word goes with every item, so that the items may come in any order.

// What a lost device, or somebody whom it let in, did to an account in a room.
LostDeed :: enum u8 {
	LetIn, // The account is a member because of it
	MadeManager,
	TookOut, // The account was a member and is none because of it
	TookManager,
	SetAccess, // It changed who may invite people. Not about an account.
}
LostDeeds :: bit_set[LostDeed;u8]

LOST_DEEDS_ALL :: LostDeeds{.LetIn, .MadeManager, .TookOut, .TookManager, .SetAccess}

LostAnswer :: struct {
	roomID:     int,
	userID:     int, // 0 with SetAccess, which then is the only one of deeds
	deeds:      LostDeeds, // what the user was asked about
	stays:      bool,
	answeredAt: u64, // Unix milliseconds
}

LOST_ANSWER_SIZE :: 8 + 8 + 1 + 1 + 8
LOST_ANSWERS_FIXED_SIZE :: LOST_DEVICE_SIZE + AUTH_IDENTITY_PUBLIC_KEY_SIZE

LostAnswers :: struct {
	lost:                    LostDevice,
	serverIdentityPublicKey: IdentityPublicKeyBytes,
	count:                   int,
	// Read with LostAnswers_next; to encode, the answers are given apart.
	rest:                    []u8, // borrowed
}

// An answer from another year is taken, one from another age is not: with the greatest number
// nobody could ever say anything later.
LOST_ANSWER_AT_MAX :: u64(1) << 52

LostAnswer_isValid :: proc(answer: LostAnswer) -> bool {
	return(
		answer.roomID > 0 &&
		answer.userID >= 0 &&
		answer.deeds != {} &&
		answer.deeds - LOST_DEEDS_ALL == {} &&
		(.SetAccess in answer.deeds) == (answer.userID == 0) &&
		(answer.userID != 0 || answer.deeds == {.SetAccess}) &&
		answer.answeredAt <= LOST_ANSWER_AT_MAX \
	)
}

lostAnswerIsBefore :: proc(a, b: LostAnswer) -> bool {
	return a.roomID < b.roomID || (a.roomID == b.roomID && a.userID < b.userID)
}

// Writes the item with as many of answers as fit. nil when one cannot be told, or when they are not
// in order.
encodeLostAnswers :: proc(
	lost: LostDevice,
	serverKey: IdentityPublicKeyBytes,
	answers: []LostAnswer,
	dst: []u8,
) -> (
	content: []u8,
	told: int,
) {
	if len(dst) < LOST_ANSWERS_FIXED_SIZE || (serverKey == {}) != (len(answers) == 0) {
		return nil, 0
	}
	serverKey, encoded := serverKey, encodeLostDevice(lost)
	writer := e2eeWriter(dst)
	e2eeWriteBytes(&writer, encoded[:])
	e2eeWriteBytes(&writer, serverKey[:])
	for answer, index in answers {
		if writer.offset + LOST_ANSWER_SIZE > len(dst) {
			break
		}
		if !LostAnswer_isValid(answer) ||
		   (index > 0 && !lostAnswerIsBefore(answers[index - 1], answer)) {
			return nil, 0
		}
		e2eeWriteInt(&writer, answer.roomID)
		e2eeWriteInt(&writer, answer.userID)
		e2eeWriteU8(&writer, transmute(u8)answer.deeds)
		e2eeWriteU8(&writer, u8(answer.stays))
		e2eeWriteU64(&writer, answer.answeredAt)
		told += 1
	}
	return dst[:writer.offset], told
}

// Checks the whole item before anything of it is used. Whether the account said that the device was
// lost is verifyLostDevice's to tell.
decodeLostAnswers :: proc(content: []u8) -> (answers: LostAnswers, ok: bool) {
	if len(content) < LOST_ANSWERS_FIXED_SIZE ||
	   (len(content) - LOST_ANSWERS_FIXED_SIZE) % LOST_ANSWER_SIZE != 0 {
		return {}, false
	}
	answers.lost = decodeLostDevice(content[:LOST_DEVICE_SIZE]) or_return
	serverKey := content[LOST_DEVICE_SIZE:LOST_ANSWERS_FIXED_SIZE]
	copy(answers.serverIdentityPublicKey[:], serverKey)
	answers.rest = content[LOST_ANSWERS_FIXED_SIZE:]
	answers.count = len(answers.rest) / LOST_ANSWER_SIZE
	if (answers.serverIdentityPublicKey == {}) != (answers.count == 0) {
		return {}, false
	}
	check := answers
	before: LostAnswer
	for index in 0 ..< answers.count {
		if check.rest[17] > 1 {
			return {}, false
		}
		answer := LostAnswers_next(&check) or_return
		if !LostAnswer_isValid(answer) || (index > 0 && !lostAnswerIsBefore(before, answer)) {
			return {}, false
		}
		before = answer
	}
	return answers, true
}

// The next answer, false at the end.
LostAnswers_next :: proc(answers: ^LostAnswers) -> (answer: LostAnswer, ok: bool) {
	if len(answers.rest) < LOST_ANSWER_SIZE {
		return {}, false
	}
	reader := e2eeReader(answers.rest[:LOST_ANSWER_SIZE])
	answer.roomID = e2eeReadInt(&reader)
	answer.userID = e2eeReadInt(&reader)
	answer.deeds = transmute(LostDeeds)e2eeReadU8(&reader)
	answer.stays = e2eeReadU8(&reader) == 1
	answer.answeredAt = e2eeReadU64(&reader)
	answers.rest = answers.rest[LOST_ANSWER_SIZE:]
	return answer, true
}

// ---------------------------------------------------------------------------------------------
// The server's help (section 8.1, D40).
//
// In an encrypted room only a manager can take somebody out. A member who is none asks the server
// to do it with ClientRemoveAddedByLost, and the server writes its unsigned Remove, if
//
// - the account said that the device was lost, and since which day (LostDevice.since),
// - the server's lists show that device as removed,
// - the person is a member, and not a manager, because of an Add that this device signed for the
//   account that asks,
// - the server received that entry on that day or later, by its own clock, and
// - at most LOST_DEVICE_HELP_DAYS days before it first stored a list with the removal.
//
// Nobody can check the day that the user names. The last rule is there for that: otherwise a member
// could call an old computer of theirs stolen, and throw out everybody whom they ever invited.
// ServerRemoveAddedByLostResult says what came of it, after the entry went out to everybody.

LOST_DEVICE_HELP_DAYS :: 90

// lost is encodeLostDevice's, owned once decoded.
ClientRemoveAddedByLostPayload :: struct {
	roomId: int,
	userId: int,
	lost:   []u8,
}

// How many ClientRemoveAddedByLost one session may send at once, and how many of those come back
// per second (one in two seconds). Each has the server go through a whole log while nobody else can
// change it. What is above that is Failed: the client asks again later, and it asks about one
// person at a time in each room.
LOST_DEVICE_HELP_REQUESTS_BURST :: 20
LOST_DEVICE_HELP_REQUESTS_PER_SECOND :: 0.5

// Numbers on the wire: a new one goes to the end.
AddedByLostResult :: enum u8 {
	Removed,
	// Not in the log as a member any more. Somebody else did it, or it was done before.
	NotMember,
	// The requester is not a member of such a room. Nothing else is said of it.
	NotAllowed,
	// The requester is a manager, and signs the removal without the server.
	RequesterManages,
	// The person is a manager, and could come back. Only another manager can help.
	TargetManages,
	// Somebody else, or another computer, let the person in.
	OtherAdded,
	DayUnknown,
	AddedBefore, // the day
	AddedTooLongAgo, // LOST_DEVICE_HELP_DAYS
	// The server has no list yet that removes the device.
	DeviceNotRemoved,
	// Not the account's word.
	Invalid,
	// The log is damaged, the database did not take it, or the session asks too often.
	Failed,
}

ServerRemoveAddedByLostResultPayload :: struct {
	roomId: int,
	userId: int,
	result: AddedByLostResult,
}

DatabaseRemoveAddedByLostRequest :: struct {
	actorUserId:             int,
	roomId:                  int,
	targetUserId:            int,
	lost:                    LostDevice,
	serverIdentityPublicKey: IdentityPublicKeyBytes,
}

// memberUserIDs and update are owned, and set with Removed.
DatabaseRemoveAddedByLostResult :: struct {
	result:        AddedByLostResult,
	memberUserIDs: [dynamic]int,
	update:        RoomLogUpdate,
}

DatabaseRemoveAddedByLostResult_deinit :: proc(result: ^DatabaseRemoveAddedByLostResult) {
	delete(result.memberUserIDs)
	RoomLogUpdate_deinit(&result.update)
	result^ = {}
}

// When an entry has to have been received for the server's help, by a word that says since when,
// and when the server stored the removal: from is the first second. All in Unix seconds.
lostDeviceHelpFrom :: proc(since: u64, removalStoredAt: i64) -> (from: i64) {
	earliest := removalStoredAt - LOST_DEVICE_HELP_DAYS * 24 * 60 * 60
	return max(earliest, i64(min(since, u64(max(i64)))))
}
