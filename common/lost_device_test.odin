package common

import "core:fmt"
import "core:testing"

// A computer that was lost or stolen (#86 package MD6): lost_device.odin.

// dev/tools/e2ee-vectors.py, lost_device_vectors.
@(private = "file")
KAT_LOST_DEVICE ::
	"7f121db6e189d07ba115bbbd208ceae5d2cc9ccf9ac98eecde97b87efa42ca7c0014196900000000" +
	"077c1c8f9a010000943341410dea0045c2f2d43bd01eefe920ff7beea33d47eb956af537857529c8" +
	"919bdb119e11ae66e6878eda05a32fd40e51556f7d1a920b7a5f8422486bd600"
@(private = "file")
KAT_LOST_ANSWERS ::
	"7f121db6e189d07ba115bbbd208ceae5d2cc9ccf9ac98eecde97b87efa42ca7c0014196900000000" +
	"077c1c8f9a010000943341410dea0045c2f2d43bd01eefe920ff7beea33d47eb956af537857529c8" +
	"919bdb119e11ae66e6878eda05a32fd40e51556f7d1a920b7a5f8422486bd600bbf324b19315c060" +
	"c0eeda3cfd001a3c80d529e2dfb89fadc5156a993b996cc62a000000000000000000000000000000" +
	"100000d842949a0100002a000000000000000900000000000000010101d842949a0100002a000000" +
	"000000000b00000000000000030002d842949a0100002b0000000000000009000000000000000c00" +
	"03d842949a010000"

@(private = "file")
lostTestWord :: proc() -> LostDevice {
	lost, ok := signLostDevice(
		deviceTestKey("alice").private,
		deviceTestKey("alice-laptop").device,
		DEVICE_TEST_CREATED_AT + 2 * DEVICE_TEST_DAY,
		(DEVICE_TEST_CREATED_AT + 3 * DEVICE_TEST_DAY) * 1_000 + 7,
	)
	assert(ok, "expected the word to be signed")
	return lost
}

@(private = "file")
lostTestAnswers :: proc() -> [4]LostAnswer {
	at := (DEVICE_TEST_CREATED_AT + 4 * DEVICE_TEST_DAY) * 1_000
	bob, carol, room := DEVICE_TEST_BOB_ID, DEVICE_TEST_CAROL_ID, DEVICE_TEST_ROOM_ID
	return {
		{room, 0, {.SetAccess}, false, at},
		{room, bob, {.LetIn}, true, at + 1},
		{room, carol, {.LetIn, .MadeManager}, false, at + 2},
		{room + 1, bob, {.TookOut, .TookManager}, false, at + 3},
	}
}

@(test)
testLostDeviceHasTheseBytes :: proc(t: ^testing.T) {
	_ = t
	lost := lostTestWord()
	encoded := encodeLostDevice(lost)
	deviceTestExpectHex("the word", encoded[:], KAT_LOST_DEVICE)
	read, ok := decodeLostDevice(encoded[:])
	assert(ok && read == lost, "expected the same word back")
	assert(verifyLostDevice(read, deviceTestKey("alice").public), "expected alice's word")

	answers := lostTestAnswers()
	buffer: [1024]u8
	server := deviceTestKey("server").public
	content, told := encodeLostAnswers(lost, server, answers[:], buffer[:])
	assert(told == 4, "expected every answer to fit")
	deviceTestExpectHex("the answers", content, KAT_LOST_ANSWERS)
	item, itemOK := decodeLostAnswers(content)
	assert(itemOK && item.lost == lost && item.count == 4, "expected the item back")
	assert(item.serverIdentityPublicKey == server, "expected the server")
	for expected in answers {
		answer, more := LostAnswers_next(&item)
		assert(more && answer == expected, fmt.tprintf("expected %v, got %v", expected, answer))
	}
	_, more := LostAnswers_next(&item)
	assert(!more, "expected no fifth answer")
}

// Nobody but the account key can say it, and no bit of it can be changed.
@(test)
testOnlyTheAccountSaysThatADeviceWasLost :: proc(t: ^testing.T) {
	_ = t
	alice, laptop := deviceTestKey("alice"), deviceTestKey("alice-laptop")
	encoded := encodeLostDevice(lostTestWord())
	assert(!verifyLostDevice(lostTestWord(), deviceTestKey("bob").public), "not bob's word")
	for index in 0 ..< len(encoded) {
		changed := encoded
		changed[index] ~= 1
		lost, ok := decodeLostDevice(changed[:])
		assert(ok, "expected its shape to be right")
		assert(!verifyLostDevice(lost, alice.public), fmt.tprintf("byte %d can change", index))
	}
	// The thief's own signature, by the laptop's key.
	lost := lostTestWord()
	lost.saidAt += 1
	signed := lostDeviceTestSigned(alice.public, lost)
	ok: bool
	lost.signature, ok = signBytes(laptop.private, signed)
	assert(ok && !verifyLostDevice(lost, alice.public), "expected no word by the laptop")
	for size in 0 ..< len(encoded) {
		_, short := decodeLostDevice(encoded[:size])
		assert(!short, "expected a whole word only")
	}
}

@(private = "file")
lostDeviceTestSigned :: proc(accountKey: IdentityPublicKeyBytes, lost: LostDevice) -> []u8 {
	accountKey, encoded := accountKey, encodeLostDevice(lost)
	signed := make([dynamic]u8, context.temp_allocator)
	append(&signed, "haychat-lost-device-v1")
	append(&signed, ..accountKey[:])
	append(&signed, ..encoded[:48])
	return signed[:]
}

// A day after the moment at which it was said would take nothing back.
@(test)
testLostSinceIsNotInTheFuture :: proc(t: ^testing.T) {
	_ = t
	alice, laptop := deviceTestKey("alice"), deviceTestKey("alice-laptop").device
	for times in ([?][2]u64{{0, 0}, {5, 0}, {5, 4_999}, {max(u64), max(u64)}}) {
		_, ok := signLostDevice(alice.private, laptop, times[0], times[1])
		assert(!ok, fmt.tprintf("expected no word with the times %v", times))
		lost := LostDevice {
			deviceKey = laptop,
			since     = times[0],
			saidAt    = times[1],
		}
		signed: bool
		lost.signature, signed = signBytes(
			alice.private,
			lostDeviceTestSigned(alice.public, lost),
		)
		assert(signed && !verifyLostDevice(lost, alice.public), "expected a reader to refuse it")
	}
	for times in ([?][2]u64{{0, 1}, {5, 5_000}}) {
		lost, ok := signLostDevice(alice.private, laptop, times[0], times[1])
		assert(ok && verifyLostDevice(lost, alice.public), "expected the word")
	}
}

// Of two words the same one counts on every computer.
@(test)
testTheLaterWordCounts :: proc(t: ^testing.T) {
	_ = t
	alice, laptop := deviceTestKey("alice"), deviceTestKey("alice-laptop").device
	at := DEVICE_TEST_CREATED_AT * 1_000
	first, _ := signLostDevice(alice.private, laptop, 7, at)
	later, _ := signLostDevice(alice.private, laptop, 0, at + 1)
	same, _ := signLostDevice(alice.private, laptop, 8, at)
	assert(LostDevice_countsMore(later, first) && !LostDevice_countsMore(first, later), "the later")
	assert(!LostDevice_countsMore(first, first), "expected nothing to count more than itself")
	assert(
		LostDevice_countsMore(first, same) != LostDevice_countsMore(same, first),
		"expected one of two of the same moment to count",
	)
}

@(test)
testLostAnswersHaveOneEncoding :: proc(t: ^testing.T) {
	_ = t
	lost, server := lostTestWord(), deviceTestKey("server").public
	buffer: [4096]u8
	answers := lostTestAnswers()
	good := answers[1]
	bad := [?]LostAnswer {
		{0, good.userID, good.deeds, true, 1},
		{good.roomID, -1, good.deeds, true, 1},
		{good.roomID, good.userID, {}, true, 1},
		{good.roomID, 0, {.LetIn}, true, 1},
		{good.roomID, good.userID, {.SetAccess}, true, 1},
		{good.roomID, 0, {.SetAccess, .LetIn}, true, 1},
		{good.roomID, good.userID, transmute(LostDeeds)u8(0x21), true, 1},
		{good.roomID, good.userID, good.deeds, true, LOST_ANSWER_AT_MAX + 1},
	}
	for answer in bad {
		content, _ := encodeLostAnswers(lost, server, {answer}, buffer[:])
		assert(content == nil, fmt.tprintf("expected %v to be refused", answer))
	}
	// Twice the same person, and not in order.
	content, _ := encodeLostAnswers(lost, server, {good, good}, buffer[:])
	assert(content == nil, "expected no two answers about one person")
	content, _ = encodeLostAnswers(lost, server, {answers[2], answers[1]}, buffer[:])
	assert(content == nil, "expected the answers in order")
	// The word alone names no server, and answers name one.
	content, _ = encodeLostAnswers(lost, server, nil, buffer[:])
	assert(content == nil, "expected no server without answers")
	content, _ = encodeLostAnswers(lost, {}, {good}, buffer[:])
	assert(content == nil, "expected no answers without a server")
	content, _ = encodeLostAnswers(lost, {}, nil, buffer[:])
	assert(len(content) == LOST_ANSWERS_FIXED_SIZE, "expected the word alone")
	item, ok := decodeLostAnswers(content)
	assert(ok && item.count == 0 && item.lost == lost, "expected the word alone back")

	content, _ = encodeLostAnswers(lost, server, answers[:], buffer[:])
	for size in 0 ..< len(content) {
		cut, cutOK := decodeLostAnswers(content[:size])
		assert(
			!cutOK || (size - LOST_ANSWERS_FIXED_SIZE == cut.count * LOST_ANSWER_SIZE),
			"expected whole answers only",
		)
	}
	content[LOST_ANSWERS_FIXED_SIZE + 17] = 2
	_, ok = decodeLostAnswers(content)
	assert(!ok, "expected 0 or 1 to say whether it stays")

	// What fits is told, the rest is left to another item.
	told: int
	short := buffer[:LOST_ANSWERS_FIXED_SIZE + 2 * LOST_ANSWER_SIZE + 5]
	content, told = encodeLostAnswers(lost, server, answers[:], short)
	assert(told == 2, "expected two answers to fit")
	item, ok = decodeLostAnswers(content)
	assert(ok && item.count == 2, "expected both back")
}

// Whatever comes, a reader says no or returns valid answers.
@(test)
testLostAnswersReadAnything :: proc(t: ^testing.T) {
	_ = t
	random := DeviceTestRandom{60}
	original := deviceTestHex(KAT_LOST_ANSWERS)
	for _ in 0 ..< 20_000 {
		item, ok := decodeLostAnswers(deviceTestMutate(&random, original))
		before: LostAnswer
		for answer in LostAnswers_next(&item) {
			assert(ok && LostAnswer_isValid(answer), "expected only valid answers")
			assert(before.roomID == 0 || lostAnswerIsBefore(before, answer), "expected an order")
			before = answer
		}
		free_all(context.temp_allocator)
		original = deviceTestHex(KAT_LOST_ANSWERS)
	}
}

@(test)
testTheServersHelpGoesBack90DaysAtMost :: proc(t: ^testing.T) {
	_ = t
	DAY :: 24 * 60 * 60
	removal := i64(DEVICE_TEST_CREATED_AT)
	assert(lostDeviceHelpFrom(u64(removal - 3 * DAY), removal) == removal - 3 * DAY, "the day")
	assert(lostDeviceHelpFrom(1, removal) == removal - 90 * DAY, "90 days")
	assert(lostDeviceHelpFrom(max(u64), removal) == max(i64), "a day that never comes")
}
