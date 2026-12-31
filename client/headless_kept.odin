package client

import "core:time"

// The harness's part in a computer that was removed from the account (#86 MD6;
// docs/testing-harness.md "Devices"): reading its messages, and deleting everything on it. By the
// same procedures as the window (kept_messages.odin, delete_everything.odin).

HeadlessKeptConversationJSON :: struct {
	number: int,
	kind:   string, // Room or Direct
	id:     int, // The room, or the user ID
	title:  string,
}

HeadlessKeptListJSON :: struct {
	ok:            bool,
	cmd:           string,
	conversations: []HeadlessKeptConversationJSON,
}

HeadlessKeptLineJSON :: struct {
	messageID: int,
	userID:    int,
	sender:    string,
	text:      string,
	isEdited:  bool,
	isBroken:  bool,
}

HeadlessKeptMessagesJSON :: struct {
	ok:       bool,
	cmd:      string,
	number:   int,
	title:    string,
	messages: []HeadlessKeptLineJSON, // All of them, the oldest first
}

HeadlessDeletedJSON :: struct {
	ok:     bool, // Everything that HayChat had is gone
	cmd:    string,
	path:   string,
	left:   []string, // What is left, with why
	manual: []string, // Files outside the profile that have the account's key
}

@(private = "file")
HEADLESS_NOT_REMOVED_TEXT :: "this computer was not removed from its account"

// "kept-messages [NUMBER]": the conversations that this removed computer has, or one's messages.
headlessCommandKeptMessages :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	state := &harness.state
	if !State_canReadKept(state) {
		headlessWriteError(harness, command.name, HEADLESS_NOT_REMOVED_TEXT)
		return
	}
	State_listKept(state)
	kept := &state.kept
	if command.argCount == 0 {
		count := len(kept.conversations)
		list := make([]HeadlessKeptConversationJSON, count, context.temp_allocator)
		for conversation, index in kept.conversations {
			list[index] = {
				number = index,
				kind   = conversation.key.kind == .Room ? "Room" : "Direct",
				id     = conversation.key.id,
				title  = State_keptTitle(state, conversation),
			}
		}
		headlessWriteJSON(harness, HeadlessKeptListJSON{true, command.name, list})
		return
	}
	defer KeptMessages_close(kept)
	number, ok := headlessParseNumber(command.args[0])
	if !ok || number >= len(kept.conversations) {
		headlessWriteError(harness, command.name, "usage: kept-messages [NUMBER]")
		return
	}
	State_openKept(state, number)
	start := time.tick_now()
	for State_pollKept(state) == .Reading && time.tick_since(start) < 30 * time.Second {
		time.sleep(time.Millisecond)
		State_pollMessageCache(state)
	}
	if State_pollKept(state) != .Ready {
		headlessWriteError(harness, command.name, KEPT_FAILED_TEXT)
		return
	}
	for KeptMessages_hasOlder(kept^) {
		State_openOlderKept(state)
	}
	lines := make([dynamic]HeadlessKeptLineJSON, context.temp_allocator)
	names := buildKeptLines(state)
	for message in kept.messages {
		line := HeadlessKeptLineJSON {
			messageID = message.place.messageID,
			userID    = message.place.ref.senderUserID,
			text      = message.text,
			isEdited  = message.isEdited,
			isBroken  = message.isBroken,
		}
		for shown in names {
			if shown.messageID == line.messageID {
				line.sender = shown.senderLabel
				break
			}
		}
		append(&lines, line)
	}
	headlessWriteJSON(
		harness,
		HeadlessKeptMessagesJSON {
			true,
			command.name,
			number,
			State_keptTitle(state, kept.conversations[number]),
			lines[:],
		},
	)
}

// "delete-everything": deletes everything that HayChat has in this profile, and ends.
headlessCommandDeleteEverything :: proc(
	harness: ^HeadlessHarness,
	command: ^HeadlessParsedCommand,
) {
	state := &harness.state
	if problem := State_deleteEverything(state); len(problem) > 0 {
		headlessWriteError(harness, command.name, problem)
		return
	}
	State_pollDeleteEverything(state, wait = true)
	everything := &state.everything
	left := make([dynamic]string, context.temp_allocator)
	for rest in everything.deletion.rest {
		append(&left, ProfileRest_text(rest))
	}
	manual := make([dynamic]string, context.temp_allocator)
	append(&manual, ..everything.files[:])
	if len(everything.oldConfig) > 0 {
		append(&manual, everything.oldConfig)
	}
	headlessWriteJSON(
		harness,
		HeadlessDeletedJSON {
			ok = !everything.deletion.failed,
			cmd = command.name,
			path = everything.profileDir,
			left = left[:],
			manual = manual[:],
		},
	)
	// There is no account any more to go on with.
	harness.running = false
}
