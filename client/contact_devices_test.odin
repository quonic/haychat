package client

import "../common"
import "core:fmt"
import "core:strings"
import "core:testing"

// What contacts see of somebody's devices (#86 MD5, contact_devices.odin).

@(private = "file")
SERVER :: 1301
@(private = "file")
SELF :: 1
@(private = "file")
BOB :: 7

// A conversation with Bob, two messages an hour apart from 1970-01-02 on, and Bob's pin.
@(private = "file")
conversationState :: proc(account: TestDeviceAccount, listedAt: u64) -> State {
	servers := make([dynamic]Server, 0, 1, context.temp_allocator)
	append(&servers, testDirectServer(SERVER))
	state := testStateWithServers(servers)
	delete(state.keyStoreDir)
	state.keyStoreDir = ""
	testApplyConnectedAs(&state, SERVER, SELF, false)
	state.selected_server_id = SERVER
	testApplyUserList(&state, SERVER, {id = BOB, nickname = "Bob"})
	testApplyDirectHistory(&state, SERVER, SELF, BOB, true, 11, 12)
	state.selected_dm_peer_id = BOB
	for &message, index in testDirectCache(&state, SERVER, BOB).messages {
		delete(message.timestamp)
		message.timestamp = fmt.aprintf("1970-01-02 %02d:00:00+00", index)
	}
	learn(&state, account, listedAt)
	return state
}

// Bob's pin has the account's devices as they are now.
@(private = "file")
learn :: proc(state: ^State, account: TestDeviceAccount, listedAt: u64) {
	pin := KeyPin_init(BOB, TestDeviceAccount_key(account))
	KeyPin_takeKeys(&pin, {}, nil, {TestDeviceAccount_list(account, listedAt)}, false)
	KeyStore_setPin(&State_e2eeServer(state, SERVER).store, pin)
}

// The transcript, one line for each, with "* " before what nobody wrote.
@(private = "file")
transcriptText :: proc(state: ^State) -> string {
	builder := strings.builder_make(context.temp_allocator)
	for line in buildDirectConversationView(state).lines {
		fmt.sbprintfln(&builder, "%s%s", line.isEvent ? "* " : "", line.content)
	}
	return strings.to_string(builder)
}

// The first list says nothing: nobody added the computer that was there from the start. What came
// or went later is a grey line at its time, but not above the first message here.
@(test)
testContactsSeeDevicesComeAndGo :: proc(t: ^testing.T) {
	DAY :: u64(24 * 60 * 60)
	account := testDeviceAccount(BOB)
	state := conversationState(account, 1_000)
	defer State_deinit(&state)
	testing.expect_value(t, transcriptText(&state), "message 11\nmessage 12\n")

	TestDeviceAccount_add(&account, 2_000) // before the first message
	between := TestDeviceAccount_add(&account, DAY + 60)
	TestDeviceAccount_remove(&account, between, DAY + 2 * 60 * 60)
	learn(&state, account, 2 * DAY)
	testing.expect_value(
		t,
		transcriptText(&state),
		"message 11\n* Bob added a device.\nmessage 12\n* Bob removed a device.\n",
	)
	seen: map[int]bool
	defer delete(seen)
	for line in buildDirectConversationView(&state).lines {
		testing.expectf(t, !seen[line.messageID], "expected %d once", line.messageID)
		seen[line.messageID] = true
		testing.expect(t, !line.isEvent || (line.messageID < 0 && len(line.senderLabel) == 0), "")
	}

	// The account's own first computer goes without a line.
	TestDeviceAccount_remove(&account, account.first, 2 * DAY)
	learn(&state, account, 2 * DAY)
	testing.expect(
		t,
		strings.count(transcriptText(&state), "removed") == 1,
		"expected nothing about the first computer",
	)

	// A time that no clock shows stays below everything.
	TestDeviceAccount_add(&account, max(u64))
	learn(&state, account, 3 * DAY)
	lines := buildDirectConversationView(&state).lines
	testing.expect_value(t, lines[len(lines) - 1].content, "Bob added a device.")

	// Nothing was said yet: no history of somebody's computers.
	clearMessages(&state)
	testing.expect_value(t, transcriptText(&state), "")
}

// What contacts read when a device with a new key has taken the place of Bob's first one.
@(private = "file")
REPLACED_LINE ::
	"* A device with a new key took the place of Bob's first one. That happens when somebody sets " +
	"a passphrase for their account.\n"

// Bob's account got a passphrase, and his first computer has a key of its own since. Somebody else
// who has the account's key can do the same with a computer of theirs, and contacts cannot tell
// (#453). So a line says what happened, and the dialog that compares keys counts one computer and
// has both days. Two that came in that second are no such thing: both were added.
@(test)
testContactsAreToldOfANewKeyInTheFirstOnesPlace :: proc(t: ^testing.T) {
	DAY :: u64(24 * 60 * 60)
	account := testDeviceAccount(BOB)
	state := conversationState(account, 1_000)
	defer State_deinit(&state)
	TestDeviceAccount_add(&account, 5 * DAY)
	TestDeviceAccount_remove(&account, account.first, 5 * DAY)
	learn(&state, account, 5 * DAY)
	testing.expect_value(
		t,
		transcriptText(&state),
		"message 11\nmessage 12\n" + REPLACED_LINE,
	)
	assert(State_openVerifyDialog(&state, SERVER, BOB), "expected the dialog")
	testing.expect_value(
		t,
		buildVerifyDialogView(&state).devicesText,
		"1 device: since 1970-01-01 (with a new key since 1970-01-06)",
	)

	TestDeviceAccount_add(&account, 5 * DAY)
	learn(&state, account, 6 * DAY)
	testing.expect_value(
		t,
		transcriptText(&state),
		"message 11\nmessage 12\n* Bob added a device.\n* Bob added a device.\n",
	)
}

// Any number can be signed as the day of the new key. One that is no day is left out.
@(test)
testADayThatIsNoneIsNotInTheDialog :: proc(t: ^testing.T) {
	for at in ([]u64{253_402_300_800, max(u64)}) {
		account := testDeviceAccount(BOB)
		state := conversationState(account, 1_000)
		defer State_deinit(&state)
		TestDeviceAccount_add(&account, at)
		TestDeviceAccount_remove(&account, account.first, at)
		learn(&state, account, 1_000)
		pin, _ := KeyStore_pin(&State_e2eeServer(&state, SERVER).store, BOB)
		_, _, isReplaced := common.KnownDeviceLists_deviceAfterAccountKey(&pin.known)
		assert(isReplaced, "expected the list learned")
		assert(State_openVerifyDialog(&state, SERVER, BOB), "expected the dialog")
		testing.expect_value(
			t,
			buildVerifyDialogView(&state).devicesText,
			"1 device: since 1970-01-01",
		)
	}
}

// Somebody with Bob's account key from before says that it was removed earlier, in the second in
// which their own device came. Whoever knew of the passphrase before sees that a device came, and
// Bob's computer keeps its date.
@(test)
testContactsSeeADeviceThatIsDatedBack :: proc(t: ^testing.T) {
	DAY :: u64(24 * 60 * 60)
	account := testDeviceAccount(BOB)
	state := conversationState(account, 1_000)
	defer State_deinit(&state)
	TestDeviceAccount_add(&account, 5 * DAY)
	TestDeviceAccount_remove(&account, account.first, 5 * DAY)
	learn(&state, account, 5 * DAY)
	stranger := testDevice()
	list := accountTestForgedList(
		account.first.privateKey,
		account.devices[:],
		stranger.key,
		4 * DAY,
	)
	pin, _ := KeyStore_pin(&State_e2eeServer(&state, SERVER).store, BOB)
	_, err := common.KnownDeviceLists_learn(&pin.known, list)
	assert(err == .None, "expected the list learned")
	testing.expect_value(
		t,
		transcriptText(&state),
		"message 11\nmessage 12\n* Bob added a device.\n" + REPLACED_LINE,
	)
	assert(State_openVerifyDialog(&state, SERVER, BOB), "expected the dialog")
	testing.expect_value(
		t,
		buildVerifyDialogView(&state).devicesText,
		"2 devices: since 1970-01-01 (with a new key since 1970-01-06), since 1970-01-05",
	)
}

@(private = "file")
clearMessages :: proc(state: ^State) {
	cache := testDirectCache(state, SERVER, BOB)
	for &message in cache.messages {
		message.security.protection = .Hidden
	}
}

// A computer that was set up from a backup says what it may not know, until Bob writes.
@(test)
testAContactFromABackupIsNotConfirmed :: proc(t: ^testing.T) {
	account := testDeviceAccount(BOB)
	state := conversationState(account, 1_000)
	defer State_deinit(&state)
	pin, _ := KeyStore_pin(&State_e2eeServer(&state, SERVER).store, BOB)
	pin.restoredFrom = 60 * 60 * 24
	testing.expect_value(
		t,
		transcriptText(&state),
		"message 11\nmessage 12\n* This computer was set up from a backup of 1970-01-02. If Bob " +
		"has removed a device since, it learns that with the next message from Bob.\n",
	)
	State_contactHeard(&state, SERVER, BOB, "1970-01-03 00:00:00+00")
	testing.expect_value(t, transcriptText(&state), "message 11\nmessage 12\n")
}

// The dialog that compares keys says how many devices there are, and since when.
@(test)
testTheKeyDialogSaysHowManyDevices :: proc(t: ^testing.T) {
	DAY :: u64(24 * 60 * 60)
	account := testDeviceAccount(BOB)
	state := conversationState(account, 1_000)
	defer State_deinit(&state)
	assert(State_openVerifyDialog(&state, SERVER, BOB), "expected the dialog")
	text := buildVerifyDialogView(&state).devicesText
	testing.expect_value(t, text, "1 device: since 1970-01-01")

	TestDeviceAccount_add(&account, 5 * DAY)
	gone := TestDeviceAccount_add(&account, 2 * DAY)
	TestDeviceAccount_add(&account, 3 * DAY)
	TestDeviceAccount_remove(&account, gone, 4 * DAY)
	learn(&state, account, 6 * DAY)
	text = buildVerifyDialogView(&state).devicesText
	testing.expect_value(t, text, "3 devices: since 1970-01-01, since 1970-01-04, since 1970-01-06")

	KeyStore_setPin(
		&State_e2eeServer(&state, SERVER).store,
		KeyPin_init(BOB, TestDeviceAccount_key(account)),
	)
	testing.expect_value(t, buildVerifyDialogView(&state).devicesText, "")
}
