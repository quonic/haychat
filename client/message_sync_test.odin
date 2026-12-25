package client

import "../common"
import "core:fmt"
import "core:strings"
import "core:testing"

// The rules of the message sync (message_sync.odin) without a server: what becomes of an item, and
// how far the cursor and the mark go.

// Every line of the table in docs/plan/2026-12-24-forward-secrecy.md 6.3, with the pin confirmed in
// this session and not.
@(test)
testMessageSyncJudgesEveryFinding :: proc(t: ^testing.T) {
	Case :: struct {
		finding:             MessageSyncFinding,
		confirmed, unproven: MessageSyncVerdict,
	}
	finished := MessageSyncVerdict{.Finished, .None}
	left := MessageSyncVerdict{.LeftBehind, .None}
	waits :: proc(wait: MessageSyncWait) -> MessageSyncVerdict {
		return {.Waits, wait}
	}
	cases := [?]Case {
		{.Opened, finished, finished},
		{.NeverOpens, finished, finished},
		{.SignatureFails, finished, waits(.Sender)},
		{.DeviceUnknown, waits(.Device), waits(.Device)},
		{.SenderMissing, waits(.Sender), waits(.Sender)},
		{.KeyMissing, waits(.Key), waits(.Key)},
		{.LogBehind, waits(.Log), waits(.Log)},
		{.LogFailed, waits(.LogFailed), waits(.LogFailed)},
		{.CacheLoading, waits(.Cache), waits(.Cache)},
		{.OtherKey, left, left},
	}
	testing.expect_value(t, len(cases), len(MessageSyncFinding))
	for entry in cases {
		testing.expect_value(t, messageSyncJudge(entry.finding, true), entry.confirmed)
		testing.expect_value(t, messageSyncJudge(entry.finding, false), entry.unproven)
	}
}

// What the procedures that open a row, an envelope and an edit say, as findings.
@(test)
testMessageSyncReadsWhatOpeningSaid :: proc(t: ^testing.T) {
	// An error that is added later has to be decided here.
	for err in common.E2EEError {
		expected := MessageSyncFinding.NeverOpens
		#partial switch err {
		case .None:
			expected = .Opened
		case .BadSignature, .BadSenderKey:
			expected = .SignatureFails
		case .UnknownWrapKey, .UnsupportedVersion, .UnsupportedKEMAlgorithm, .UnknownKind,
		     .MissingKEMKey:
			expected = .OtherKey
		}
		testing.expect_value(t, messageSyncFindingOfError(err), expected)
	}

	Room :: struct {
		security: RoomMessageSecurity,
		expected: MessageSyncFinding,
	}
	rooms := [?]Room {
		{{protection = .Encrypted}, .Opened},
		{{protection = .Pending, wait = .Key}, .KeyMissing},
		{{protection = .Pending, wait = .Log}, .LogBehind},
		{{protection = .Pending, wait = .Sender}, .SenderMissing},
		{{protection = .Pending, wait = .Cache}, .CacheLoading},
		{{protection = .Failed, failure = .Sealed, sealedError = .BadCiphertext}, .NeverOpens},
		{{protection = .Hidden, failure = .Sealed, sealedError = .BadSignature}, .SignatureFails},
		{{protection = .Failed, failure = .BadIndex}, .KeyMissing},
		{{protection = .Failed, failure = .LogFailed}, .LogFailed},
		{{protection = .Failed, failure = .NotMember}, .NeverOpens},
		{{protection = .Failed, failure = .Replayed}, .NeverOpens},
		{{protection = .Hidden, failure = .NotSealed}, .NeverOpens},
		{{protection = .Hidden, failure = .NoKey}, .SenderMissing},
		{{protection = .Hidden, failure = .BadSignature}, .SignatureFails},
		{{protection = .Hidden, failure = .Device}, .SignatureFails},
	}
	for entry in rooms {
		testing.expect_value(t, messageSyncFindingOfRoom(entry.security), entry.expected)
	}

	Direct :: struct {
		security: DirectMessageSecurity,
		expected: MessageSyncFinding,
	}
	directs := [?]Direct {
		{{protection = .Encrypted}, .Opened},
		{{protection = .Pending}, .SenderMissing},
		{{protection = .Pending, waitsCache = true}, .CacheLoading},
		{
			{protection = .Failed, failure = .Envelope, envelopeError = .UnknownWrapKey},
			.OtherKey,
		},
		{
			{protection = .Hidden, failure = .Envelope, envelopeError = .BadSignature},
			.SignatureFails,
		},
		{{protection = .Failed, failure = .OwnKey}, .OtherKey},
		{{protection = .Failed, failure = .Replayed}, .NeverOpens},
		{{protection = .Hidden, failure = .NoKey}, .SenderMissing},
		{{protection = .Hidden, failure = .BadSignature}, .SignatureFails},
		{{protection = .Hidden, failure = .Device}, .SignatureFails},
	}
	for entry in directs {
		testing.expect_value(t, messageSyncFindingOfDirect(entry.security), entry.expected)
	}

	Edit :: struct {
		verdict:  MessageEditVerdict,
		expected: MessageSyncFinding,
	}
	edits := [?]Edit {
		{{status = .Verified}, .Opened},
		{{status = .Pending}, .KeyMissing}, // What the caller found out
		{{status = .Failed, failure = .Moved}, .NeverOpens},
		{{status = .Failed, failure = .NotEdit}, .NeverOpens},
		{{status = .Failed, failure = .NotMember}, .NeverOpens},
		{{status = .Failed, failure = .Signature}, .SignatureFails},
		{{status = .Failed, failure = .Device}, .SignatureFails},
		{
			{status = .Failed, failure = .Sealed, sealedError = .UnknownWrapKey},
			.OtherKey,
		},
		{{status = .Failed, failure = .Sealed, sealedError = .BadCiphertext}, .NeverOpens},
		{{status = .Failed, failure = .NoKey}, .SenderMissing},
		{{status = .Failed, failure = .BadIndex}, .KeyMissing},
		{{status = .Failed, failure = .LogFailed}, .LogFailed},
	}
	for entry in edits {
		testing.expect_value(
			t,
			messageSyncFindingOfEdit(entry.verdict, .KeyMissing),
			entry.expected,
		)
	}
}

// An item that waits, or was left behind, for the change number and the chain.
@(private = "file")
syncTestOpen :: proc(
	changeID: int,
	wait: MessageSyncWait,
	leftBehind := false,
	chain: u8 = 1,
) -> MessageSyncOpenItem {
	return {
		changeID = changeID,
		messageID = 1000 + changeID,
		senderUserID = 7,
		header = {epoch = 2, chainID = {0 = chain}},
		wait = wait,
		leftBehind = leftBehind,
	}
}

@(private = "file")
syncTestExpect :: proc(
	t: ^testing.T,
	progress: MessageSyncProgress,
	readTo, cursor, mark: int,
	loc := #caller_location,
) {
	made := messageCacheCursorMark(
		{changeID = progress.cursor, leftBehind = progress.leftBehind[:]},
	)
	testing.expectf(
		t,
		progress.readTo == readTo && progress.cursor == cursor && made == mark,
		"expected to have read to %d with the cursor at %d and the mark at %d, got %d, %d and %d",
		readTo,
		cursor,
		mark,
		progress.readTo,
		progress.cursor,
		made,
		loc = loc,
	)
}

// The cursor stops before the first item that waits, whatever comes after it, and the mark before
// the first one left behind.
@(test)
testMessageSyncCursorStopsWhereSomethingWaits :: proc(t: ^testing.T) {
	progress: MessageSyncProgress
	defer MessageSyncProgress_deinit(&progress)
	MessageSyncProgress_read(&progress, 0, 10, nil)
	syncTestExpect(t, progress, 10, 10, 10)
	testing.expect(t, progress.isDirty)

	waiting := [2]MessageSyncOpenItem{syncTestOpen(13, .Key), syncTestOpen(17, .Log)}
	MessageSyncProgress_read(&progress, 10, 20, waiting[:])
	MessageSyncProgress_read(&progress, 20, 30, nil)
	syncTestExpect(t, progress, 30, 12, 12)
	testing.expect(t, MessageSyncProgress_waits(progress))

	// The first one opened: the page is read again, and only the other is still there.
	MessageSyncProgress_read(&progress, 12, 20, waiting[1:])
	syncTestExpect(t, progress, 30, 16, 16)
	testing.expect_value(t, len(progress.open), 1)

	// It was given up: the cursor passes it, the mark does not.
	MessageSyncProgress_giveUp(&progress, 16)
	syncTestExpect(t, progress, 30, 16, 16)
	MessageSyncProgress_giveUp(&progress, 17)
	syncTestExpect(t, progress, 30, 30, 16)
	testing.expect_value(t, len(progress.leftBehind), 1)
	testing.expect_value(
		t,
		progress.leftBehind[0],
		MessageCacheLeftBehind {
			senderUserID = 7,
			epoch = 2,
			chainID = {0 = 1},
			firstChangeID = 17,
			count = 1,
		},
	)
	// Finished with everything after it, and the mark stays.
	MessageSyncProgress_read(&progress, 30, 40, nil)
	syncTestExpect(t, progress, 40, 40, 16)
}

// A member log that did not verify, and a file that is read, are not given up on, and what comes
// after them waits with them.
@(test)
testMessageSyncDoesNotGiveUpOnAFailedLog :: proc(t: ^testing.T) {
	progress: MessageSyncProgress
	defer MessageSyncProgress_deinit(&progress)
	items := [3]MessageSyncOpenItem {
		syncTestOpen(3, .LogFailed),
		syncTestOpen(4, .Key),
		syncTestOpen(5, .Cache),
	}
	MessageSyncProgress_read(&progress, 0, 9, items[:])
	MessageSyncProgress_giveUp(&progress, 9)
	syncTestExpect(t, progress, 9, 2, 2)
	testing.expect(t, !progress.open[0].leftBehind)
	testing.expect(t, progress.open[1].leftBehind)
	testing.expect(t, !progress.open[2].leftBehind)
	// The log was repaired: then the one that was given up behind it goes onto the list.
	MessageSyncProgress_read(&progress, 2, 3, nil)
	syncTestExpect(t, progress, 9, 4, 3)
	MessageSyncProgress_read(&progress, 4, 5, nil)
	syncTestExpect(t, progress, 9, 9, 3)
}

// Items are left behind for each sender chain, with the first number and how many there are, and
// one entry stands for all chains above the most that a cursor names.
@(test)
testMessageSyncLeavesBehindPerChain :: proc(t: ^testing.T) {
	progress: MessageSyncProgress
	defer MessageSyncProgress_deinit(&progress)
	for changeID in 1 ..= 6 {
		item := [1]MessageSyncOpenItem {
			syncTestOpen(changeID, .None, true, chain = u8(1 + changeID % 2)),
		}
		MessageSyncProgress_read(&progress, changeID - 1, changeID, item[:])
	}
	testing.expect_value(t, len(progress.leftBehind), 2)
	testing.expect_value(t, progress.leftBehind[0].firstChangeID, 1)
	testing.expect_value(t, progress.leftBehind[1].firstChangeID, 2)
	testing.expect_value(t, progress.leftBehind[0].count, 3)
	testing.expect_value(t, progress.leftBehind[1].count, 3)
	syncTestExpect(t, progress, 6, 6, 0)

	for index in 0 ..< MESSAGE_CACHE_LEFT_BEHIND_MAX + 5 {
		item := [1]MessageSyncOpenItem{syncTestOpen(7 + index, .None, true)}
		item[0].header.epoch = 100 + index
		MessageSyncProgress_read(&progress, 6 + index, 7 + index, item[:])
	}
	testing.expect_value(t, len(progress.leftBehind), MESSAGE_CACHE_LEFT_BEHIND_MAX + 1)
	others := progress.leftBehind[MESSAGE_CACHE_LEFT_BEHIND_MAX]
	testing.expect_value(t, others.senderUserID, 0)
	testing.expect_value(t, others.epoch, 0)
	testing.expect_value(t, others.count, 7)
	// Exactly what a cursor record takes.
	body: [dynamic]u8
	defer delete(body)
	cursor := MessageCacheCursor{{0 = 1}, progress.cursor, progress.leftBehind[:]}
	messageCacheAppendCursorBody(&body, cursor, 5)
	read, ok := messageCacheReadCursorBody(body[:], 5, context.temp_allocator)
	testing.expect(t, ok && len(read.leftBehind) == len(progress.leftBehind))
	free_all(context.temp_allocator)
}

// A key came late: what was left behind is read again up to where the cursor was. What opens goes
// off the list, what does not goes back, and nothing in there makes the cursor wait again.
@(test)
testMessageSyncReadsAgainWhatWasLeftBehind :: proc(t: ^testing.T) {
	progress: MessageSyncProgress
	defer MessageSyncProgress_deinit(&progress)
	items := [4]MessageSyncOpenItem {
		syncTestOpen(10, .None, true, chain = 1),
		syncTestOpen(20, .None, true, chain = 2),
		syncTestOpen(30, .None, true, chain = 1),
		syncTestOpen(45, .Key, chain = 3),
	}
	MessageSyncProgress_read(&progress, 0, 50, items[:])
	syncTestExpect(t, progress, 50, 44, 9)
	testing.expect_value(t, MessageSyncProgress_firstLeftBehind(progress), 10)

	progress.isDirty = false
	MessageSyncProgress_passFrom(&progress, 20)
	testing.expect_value(t, progress.readTo, 19)
	testing.expect_value(t, progress.passTo, 44)
	testing.expect_value(t, len(progress.leftBehind), 1)
	// Another one has to wait for this to end.
	MessageSyncProgress_passFrom(&progress, 10)
	testing.expect_value(t, progress.readTo, 19)
	// 20 opened. 30 waits again, which is not waited for.
	again := [1]MessageSyncOpenItem{syncTestOpen(30, .Key, chain = 1)}
	MessageSyncProgress_read(&progress, 19, 44, again[:])
	syncTestExpect(t, progress, 50, 44, 9)
	testing.expect(t, progress.passTo == 0 && progress.isDirty)
	testing.expect_value(t, len(progress.leftBehind), 1)
	testing.expect_value(t, progress.leftBehind[0].count, 2)
	testing.expect_value(t, len(progress.open), 1)

	// From the first one: all of the chain opened, and the mark is free again.
	MessageSyncProgress_passFrom(&progress, 10)
	MessageSyncProgress_read(&progress, 9, 25, nil)
	testing.expect_value(t, progress.passTo, 44)
	MessageSyncProgress_read(&progress, 25, 60, nil)
	syncTestExpect(t, progress, 60, 60, 60)
	testing.expect_value(t, len(progress.leftBehind), 0)
}

// What stands behind an item that waits goes onto the list when the cursor comes there, not while a
// pass reads what is before it.
@(test)
testMessageSyncLeavesNothingBehindAheadOfAPass :: proc(t: ^testing.T) {
	progress: MessageSyncProgress
	defer MessageSyncProgress_deinit(&progress)
	items := [3]MessageSyncOpenItem {
		syncTestOpen(10, .None, true, chain = 1),
		syncTestOpen(44, .LogFailed, chain = 2),
		syncTestOpen(45, .None, true, chain = 3),
	}
	MessageSyncProgress_read(&progress, 0, 50, items[:])
	syncTestExpect(t, progress, 50, 43, 9)
	MessageSyncProgress_passFrom(&progress, 10)
	MessageSyncProgress_forgetMessage(&progress, items[1].messageID)
	testing.expect_value(t, len(progress.leftBehind), 0)
	testing.expect_value(t, len(progress.open), 1)
	MessageSyncProgress_read(&progress, 9, 43, nil)
	syncTestExpect(t, progress, 50, 50, 44)
	testing.expect_value(t, len(progress.leftBehind), 1)
}

// An item whose bytes were not kept is read again, and everything after it.
@(test)
testMessageSyncReadsAgainFromAnItemItDidNotKeep :: proc(t: ^testing.T) {
	progress: MessageSyncProgress
	defer MessageSyncProgress_deinit(&progress)
	items := [3]MessageSyncOpenItem {
		syncTestOpen(5, .Key),
		syncTestOpen(6, .Key),
		syncTestOpen(8, .Key),
	}
	MessageSyncProgress_read(&progress, 0, 10, items[:])
	MessageSyncProgress_readAgain(&progress, 6)
	syncTestExpect(t, progress, 5, 4, 4)
	testing.expect_value(t, len(progress.open), 1)
	// During a pass it only comes after it.
	left := [1]MessageSyncOpenItem{syncTestOpen(5, .None, true)}
	MessageSyncProgress_read(&progress, 4, 5, left[:])
	MessageSyncProgress_read(&progress, 5, 10, items[2:])
	syncTestExpect(t, progress, 10, 7, 4)
	MessageSyncProgress_passFrom(&progress, 5)
	MessageSyncProgress_readAgain(&progress, 8)
	MessageSyncProgress_read(&progress, 4, 7, nil)
	syncTestExpect(t, progress, 7, 7, 7)
}

// A deleted message is not waited for, nor are its edits.
@(test)
testMessageSyncForgetsADeletedMessage :: proc(t: ^testing.T) {
	progress: MessageSyncProgress
	defer MessageSyncProgress_deinit(&progress)
	items := [3]MessageSyncOpenItem {
		syncTestOpen(5, .Key),
		syncTestOpen(6, .Key),
		syncTestOpen(7, .Key),
	}
	items[1].messageID = items[0].messageID
	items[0].item = {
		timestamp = strings.clone("a time"),
	}
	items[0].isHeld = true
	MessageSyncProgress_read(&progress, 0, 10, items[:])
	MessageSyncProgress_forgetMessage(&progress, items[0].messageID)
	syncTestExpect(t, progress, 10, 6, 6)
	testing.expect_value(t, len(progress.open), 1)
}

// The notes that say how long something waits: one an hour at most, so giving up may come up to an
// hour late and never early.
@(test)
testMessageSyncGivesUpAfterADayOfBeingSignedIn :: proc(t: ^testing.T) {
	seen: [dynamic]KeyStoreSeen
	defer delete(seen)
	HOUR :: 60 * 60
	testing.expect(t, messageSyncNoteSeen(&seen, .Room, 5, 100, 1000))
	testing.expect(t, !messageSyncNoteSeen(&seen, .Room, 5, 100, 1000 + 2 * HOUR), "nothing new")
	testing.expect(t, !messageSyncNoteSeen(&seen, .Room, 5, 110, 1000 + HOUR - 1), "too soon")
	testing.expect(t, messageSyncNoteSeen(&seen, .Room, 5, 120, 1000 + HOUR))
	testing.expect(t, messageSyncNoteSeen(&seen, .Direct, 5, 130, 1000 + HOUR), "another one")
	testing.expect_value(t, len(seen), 3)

	day := i64(1000 + 24 * HOUR)
	testing.expect_value(t, messageSyncGiveUpTo(&seen, .Room, 5, day - 1), 0)
	testing.expect_value(t, messageSyncGiveUpTo(&seen, .Room, 5, day), 100)
	testing.expect_value(t, messageSyncGiveUpTo(&seen, .Room, 6, day), 0)
	testing.expect_value(t, messageSyncGiveUpTo(&seen, .Room, 5, day + HOUR), 120)
	testing.expect_value(t, len(seen), 2)
	testing.expect(t, messageSyncForgetSeen(&seen, .Room, 5))
	testing.expect(t, !messageSyncForgetSeen(&seen, .Room, 5))
	testing.expect(t, len(seen) == 1 && seen[0].kind == .Direct)
}

// What an answer may have.
@(test)
testMessageSyncChecksItems :: proc(t: ^testing.T) {
	bytes := []u8{1}
	message := common.SyncedItem {
		changeId  = 11,
		kind      = .Message,
		messageId = 1,
		senderId  = 2,
		sealed    = bytes,
	}
	edit := message
	edit.changeId, edit.kind, edit.sealed, edit.edit.sealed = 12, .Edit, nil, bytes
	tombstone := message
	tombstone.changeId, tombstone.kind, tombstone.sealed = 13, .Tombstone, nil
	good := []common.SyncedItem{message, edit, tombstone}
	testing.expect(t, messageSyncItemsAreValid(good, 10, 13))
	testing.expect(t, messageSyncItemsAreValid(nil, 10, 10))
	testing.expect(t, !messageSyncItemsAreValid(nil, 10, 9), "an end before the beginning")
	testing.expect(t, !messageSyncItemsAreValid(good, 11, 13), "one that was not asked for")
	testing.expect(t, !messageSyncItemsAreValid(good, 10, 12), "one after the end")
	Change :: enum {
		Order,
		NoMessageID,
		NoSender,
		NoBytes,
		NoEditBytes,
		NoKind,
		UnknownKind,
	}
	for change in Change {
		items := [3]common.SyncedItem{message, edit, tombstone}
		switch change {
		case .Order:
			items[1].changeId = 11
		case .NoMessageID:
			items[2].messageId = 0
		case .NoSender:
			items[2].senderId = 0
		case .NoBytes:
			items[0].sealed = nil
		case .NoEditBytes:
			items[1].edit.sealed = nil
		case .NoKind:
			items[2].kind = .None
		case .UnknownKind:
			items[2].kind = common.SyncedItemKind(77)
		}
		testing.expect(
			t,
			!messageSyncItemsAreValid(items[:], 10, 13),
			fmt.tprintf("expected %v refused", change),
		)
	}
	free_all(context.temp_allocator)
}
