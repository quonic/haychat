package client

import "../common"
import "core:strings"
import "core:testing"
import "ui"

@(private = "file")
NAME_TEST_SERVER :: 1180

// "alice" with a character that does not show in it: another name to the server, the same to the
// eye.
@(private = "file")
NAME_TEST_HIDDEN :: "ali\u200bce"

// #304: what somebody types is refused before it is sent, in the server's words.
@(test)
testTypedNamesMustBeClear :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	names := [?][2]string {
		{NAME_TEST_HIDDEN, common.NAME_HIDDEN_MESSAGE},
		{"ali\u202ece", common.NAME_HIDDEN_MESSAGE},
		{"ali\tce", common.NAME_HIDDEN_MESSAGE},
		{"alice\u20e3", common.NAME_HIDDEN_MESSAGE},
		{"alice🏽", common.NAME_HIDDEN_MESSAGE},
		{"ali  ce", common.NAME_SPACES_MESSAGE},
		{"alice", ""},
		{"alice 👍🏽 1\ufe0f\u20e3", ""},
		{"  Zoë 👩‍💻  ", ""}, // The spaces around it are the field's, not the name's.
	}
	for name in names {
		_, displayName := validateDisplayName(name[0])
		testExpectString(t, displayName, name[1], "the display name's problem")
		_, serverName := validateServerSettings(name[0], "", "", "localhost", "")
		testExpectString(t, serverName, name[1], "the name's problem on one server")
		_, _, room := validateRoomMetadata(name[0], "")
		testExpectString(t, room, name[1], "the room name's problem")
		trimmed := strings.trim_space(name[0]) // As State_sendAdminRequest does.
		rename := validateAdminRequest({action = .Rename, userID = 9, nickname = trimmed})
		testExpectString(t, rename, name[1], "the new name's problem")
		role := validateAdminRequest({action = .SaveRole, roleName = trimmed})
		testExpectString(t, role, name[1], "the role name's problem")
	}
	// Two characters are a name, one is none, however many bytes it has.
	for name in ([]string{"李明", "Al"}) {
		_, problem := validateDisplayName(name)
		testExpectString(t, problem, "", "the problem of a name of two characters")
		problem = validateAdminRequest({action = .Rename, userID = 9, nickname = name})
		testExpectString(t, problem, "", "the problem of a rename to two characters")
	}
	for name in ([]string{"李", "👩", "A"}) {
		_, short := validateDisplayName(name)
		testing.expect(t, strings.contains(short, "at least 2 characters"), short)
		short = validateAdminRequest({action = .Rename, userID = 9, nickname = name})
		testing.expect(t, strings.contains(short, "at least 2 characters"), short)
	}

	_, err := headlessParseOptions({"--name", NAME_TEST_HIDDEN})
	testing.expect(t, len(err) > 0, "expected --name to be a name that shows what it is")
	options: HeadlessOptions
	options, err = headlessParseOptions({"--name", "李明"})
	testing.expect(t, err == "" && options.name == "李明", err)
}

// A name from before the rule does not stand in the way: every form starts with the name as it
// shows, so that saving another change works, and a key backup keeps it.
@(test)
testOldNamesAreCleanedInForms :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	server := testRoomAdminServer(NAME_TEST_SERVER)
	server.display_name = NAME_TEST_HIDDEN
	state := testUpdateStateForServer(server)
	defer State_deinit(&state)
	delete(state.config.display_name)
	state.config.display_name = strings.clone(NAME_TEST_HIDDEN)

	State_openSettings(&state)
	testExpectString(t, string(state.settings.displayName[:]), "alice", "the display name's field")
	State_closeSettings(&state)

	testApplyConnectedAs(&state, NAME_TEST_SERVER, 3, true)
	testApplyNamedRooms(&state, NAME_TEST_SERVER, {id = 2, name = "ca\u200bfe"})
	testApplyRoles(&state, NAME_TEST_SERVER, {"admin", {}}, {"mo\u200bds", {.KickMembers}})
	testing.expect(t, State_openServerSettings(&state, NAME_TEST_SERVER), "expected it open")
	form := &state.serverSettings
	testExpectString(t, string(form.displayName[:]), "alice", "the name's field on one server")
	testing.expect(t, State_openRoleEditor(&state, NAME_TEST_SERVER, 2), "expected the role open")
	testExpectString(t, string(form.roleEditor.name[:]), "mods", "the role's field")
	State_openRoomEditor(&state, 2)
	testExpectString(t, string(state.roomEditor.name[:]), "cafe", "the room's field")

	contents := KeyBackupContents {
		displayName = NAME_TEST_HIDDEN,
	}
	problem, ok := keyBackupCheckNames(&contents)
	testing.expect(t, ok, problem)
}

// Saving another setting leaves an old name as it is, in the config and on the servers, until
// somebody changes it in its field (#304).
@(test)
testOldNamesStayUntilTheyAreChanged :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	server := testRoomAdminServer(NAME_TEST_SERVER)
	server.display_name = NAME_TEST_HIDDEN
	state := testUpdateStateForServer(server)
	defer State_deinit(&state)
	delete(state.config.display_name)
	state.config.display_name = strings.clone(NAME_TEST_HIDDEN)

	State_openSettings(&state)
	setField(&state.settings.serverHost, "other.example")
	testing.expect(t, State_applySettings(&state), state.settings.error)
	testing.expect_value(t, len(state.config.servers), 2)
	testExpectString(t, state.config.display_name, NAME_TEST_HIDDEN, "the name nobody changed")

	testing.expect(t, State_openServerSettings(&state, NAME_TEST_SERVER), "expected it open")
	form := &state.serverSettings
	setField(&form.label, "Beach")
	testing.expect(t, State_applyServerSettings(&state), form.error)
	saved, _ := State_serverConfig(&state, NAME_TEST_SERVER)
	testExpectString(t, saved.name, "Beach", "the label")
	testExpectString(t, saved.display_name, NAME_TEST_HIDDEN, "the name on one server")

	setField(&form.displayName, "alice b")
	testing.expect(t, State_applyServerSettings(&state), form.error)
	saved, _ = State_serverConfig(&state, NAME_TEST_SERVER)
	testExpectString(t, saved.display_name, "alice b", "the changed name on one server")
	setField(&form.displayName, "")
	testing.expect(t, State_applyServerSettings(&state), form.error)
	saved, _ = State_serverConfig(&state, NAME_TEST_SERVER)
	testExpectString(t, saved.display_name, "", "the removed name on one server")

	State_openSettings(&state)
	setField(&state.settings.displayName, "bob")
	testing.expect(t, State_applySettings(&state), state.settings.error)
	testExpectString(t, state.config.display_name, "bob", "the changed name")

	setField :: proc(field: ^[dynamic]u8, value: string) {
		clear(field)
		append(field, value)
	}
}

// Whoever has no name to show is called by the account's number, and a sign-in refused for a name
// that nobody can have does not say that somebody has it.
@(test)
testNamesThatShowNothing :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for name in ([]string{"", "\u200b\u200b\u200b", "\u2800\u2800\u2800", " \u3000 "}) {
		testExpectString(t, userLabel(name, 7), "User 7", "the label of a name without one")
	}
	testExpectString(t, userLabel("alice", 7), "alice", "the label of a name")

	invalid := describeConnectFailure(.InvalidName, "", "", "")
	unusable := describeConnectFailure(.NameUnavailable, "", "李\u200b", "")
	testExpectString(t, unusable, invalid, "the explanation for a name of one character")
	taken := describeConnectFailure(.NameUnavailable, "", NAME_TEST_HIDDEN, "")
	testing.expect(t, strings.contains(taken, "already in use"), taken)
}

// The transcript's own texts are drawn as they are, so the name over a message is cleaned first,
// and the message is not.
@(test)
testTranscriptCleansNamesOnly :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	ctx: ui.Context
	units := transcriptUnits(
		&ctx,
		{{messageID = 5, senderLabel = "ali\u202ece", content = "a\u202eb"}},
		NAME_TEST_SERVER,
		.Room,
		1,
	)
	testing.expect_value(t, len(units), 2)
	testExpectString(t, units[0].text, "alice", "the name over the message")
	testExpectString(t, units[1].text, "a\u202eb", "the message")
}

// A line of ours in the transcript, as the member list's, is copied with plain names, so that one
// can be pasted into a field for a name. A message is copied as it was sent.
@(test)
testTranscriptCopiesPlainNames :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	ctx: ui.Context
	NAME :: "\u05d0\u05d1\u05d9"
	LINE :: "\u2068" + NAME + "\u2069 added bob"
	units := transcriptUnits(
		&ctx,
		{
			{messageID = -1, senderLabel = "Member list", content = LINE, placeholder = true},
			{messageID = 5, senderLabel = "bob", content = LINE},
		},
		NAME_TEST_SERVER,
		.Room,
		1,
	)
	testing.expect_value(t, len(units), 4)
	last := units[len(units) - 1]
	selection := ui.TranscriptSelection {
		anchor = {units[0].key, 0},
		focus  = {last.key, len(last.text)},
	}
	copied := ui.transcriptSelectionText(units, selection)
	expected := "Member list: " + NAME + " added bob\nbob: " + LINE
	testExpectString(t, copied, expected, "what is copied")
	// Also from inside of a name on.
	selection.anchor = {units[1].key, len("\u2068") + len("\u05d0")}
	selection.focus = {units[1].key, len(LINE)}
	copied = ui.transcriptSelectionText(units, selection)
	testExpectString(t, copied, "\u05d1\u05d9 added bob", "a part of it")
}
