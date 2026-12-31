package client

import "../common"
import "core:fmt"
import "core:strconv"
import "core:strings"

// The harness's part in computers that were lost or stolen (#86 MD6; docs/testing-harness.md
// "Devices"): the word that one was, what it did in the encrypted rooms, the user's answers, and
// the message to the members. By the same procedures as the window (lost_window.odin).

HeadlessLostQuestionJSON :: struct {
	roomID:  int,
	userID:  int, // 0 for who may invite people
	device:  string, // The lost computer
	deeds:   []string, // LetIn, MadeManager, TookOut, TookManager, SetAccess
	status:  string, // Open, Stays or Undo
	by:      int, // Who signed the last of it: this account, or somebody that it had let in
	way:     string, // Of undoing it: Sign, Server, Help or Manager (RoomUndoWay)
	refusal: string, // Why the server does not help, or "" (common.AddedByLostResult)
	text:    string,
}

HeadlessLostRoomJSON :: struct {
	roomID: int,
	note:   string, // What the room says while this computer writes nothing in it
	tell:   []int, // The members to write to
}

HeadlessTakenBackJSON :: struct {
	userID: int,
	device: string,
	mark:   bool, // It had said that the numbers were compared
	key:    bool, // Only it had said that this is the contact's key
}

HeadlessLostJSON :: struct {
	ok:        bool,
	cmd:       string,
	serverID:  int,
	lost:      []HeadlessLostDeviceJSON,
	questions: []HeadlessLostQuestionJSON,
	rooms:     []HeadlessLostRoomJSON, // Those that this computer writes nothing in
	takenBack: []HeadlessTakenBackJSON,
}

HeadlessLostDeviceJSON :: struct {
	key:   string,
	since: u64, // Unix seconds, or 0
}

HeadlessLostToldJSON :: struct {
	ok:            bool,
	cmd:           string,
	roomID:        int,
	sent, members: int,
}

// "device-lost KEY [SINCE]": the computer was lost or stolen, since then (Unix seconds).
headlessCommandDeviceLost :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	state := &harness.state
	since: u64
	if command.argCount > 1 {
		ok: bool
		if since, ok = strconv.parse_u64_of_base(command.args[1], 10); !ok {
			headlessWriteError(harness, command.name, "usage: device-lost KEY [SINCE]")
			return
		}
	}
	key, errorText := headlessFindDevice(state, command.args[0], removedToo = true)
	if len(errorText) == 0 {
		change := State_removeLostDevice(state, key, since)
		errorText = deviceChangeText(change)
		if change == .Locked {
			errorText = headlessUseAccountKey(harness, .RemoveLost, key, since = since)
		}
	}
	if len(errorText) > 0 {
		headlessWriteError(harness, command.name, errorText)
		return
	}
	headlessWriteJSON(
		harness,
		HeadlessDeviceChangeJSON{true, command.name, headlessDeviceHex(key), ""},
	)
}

// "device-lost-list": what there is to say about lost computers on the selected server.
headlessCommandLostList :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	state := &harness.state
	serverID := state.selected_server_id
	answer := HeadlessLostJSON {
		ok       = true,
		cmd      = command.name,
		serverID = serverID,
	}
	lost := make([dynamic]HeadlessLostDeviceJSON, context.temp_allocator)
	for word in State_lostDevices(state) {
		append(&lost, HeadlessLostDeviceJSON{headlessDeviceHex(word.deviceKey), word.since})
	}
	questions := make([dynamic]HeadlessLostQuestionJSON, context.temp_allocator)
	rooms := make([dynamic]HeadlessLostRoomJSON, context.temp_allocator)
	for place in State_lostPlaces(state) {
		if place.serverID != serverID {
			continue
		}
		deeds := make([dynamic]string, context.temp_allocator)
		for deed in place.deeds {
			append(&deeds, fmt.tprint(deed))
		}
		refusal := State_roomHelpRefusal(state, serverID, place.roomID, place.question)
		last := place.member.version > place.manager.version ? place.member : place.manager
		append(
			&questions,
			HeadlessLostQuestionJSON {
				roomID = place.roomID,
				userID = place.userID,
				device = headlessDeviceHex(place.deviceKey),
				deeds = deeds[:],
				status = fmt.tprint(place.status),
				by = last.byUserID,
				way = fmt.tprint(State_roomUndoWay(state, serverID, place.roomID, place.question)),
				refusal = refusal == .Removed ? "" : fmt.tprint(refusal),
				text = State_lostQuestionText(state, place),
			},
		)
		if len(rooms) > 0 && rooms[len(rooms) - 1].roomID == place.roomID {
			continue
		}
		if State_roomLostHolds(state, serverID, place.roomID) {
			append(
				&rooms,
				HeadlessLostRoomJSON {
					place.roomID,
					State_roomLostNote(state, serverID, place.roomID),
					State_roomMembersToTell(state, serverID, place.roomID)[:],
				},
			)
		}
	}
	takenBack := make([dynamic]HeadlessTakenBackJSON, context.temp_allocator)
	if index := State_e2eeServerIndex(state^, serverID); index >= 0 {
		for entry in state.e2ee[index].store.takenBack {
			append(
				&takenBack,
				HeadlessTakenBackJSON {
					entry.userID,
					headlessDeviceHex(entry.deviceKey),
					entry.mark,
					entry.key,
				},
			)
		}
	}
	answer.lost, answer.questions = lost[:], questions[:]
	answer.rooms, answer.takenBack = rooms[:], takenBack[:]
	headlessWriteJSON(harness, answer)
}

// "device-undo ROOM_ID USER_ID stay|undo", or "device-undo stay-all": the user's answer.
headlessCommandDeviceUndo :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	USAGE :: "usage: device-undo ROOM_ID USER_ID stay|undo, or device-undo stay-all"
	state := &harness.state
	if command.argCount == 1 && command.args[0] == "stay-all" {
		State_answerAllRoomsLost(state)
		headlessWriteJSON(harness, HeadlessOKJSON{ok = true, cmd = command.name})
		return
	}
	if command.argCount != 3 || (command.args[2] != "stay" && command.args[2] != "undo") {
		headlessWriteError(harness, command.name, USAGE)
		return
	}
	roomID, roomOK := headlessParseNumber(command.args[0])
	userID, userOK := headlessParseNumber(command.args[1])
	if !roomOK || !userOK {
		headlessWriteError(harness, command.name, USAGE)
		return
	}
	isAnswered := false
	for place in State_lostPlaces(state) {
		if place.serverID == state.selected_server_id &&
		   place.roomID == roomID &&
		   place.userID == userID {
			isAnswered |= State_answerRoomLost(
				state,
				place.serverID,
				roomID,
				place.deviceKey,
				userID,
				command.args[2] == "stay",
			)
		}
	}
	if !isAnswered {
		headlessWriteError(harness, command.name, "nothing is asked about that account there")
		return
	}
	headlessWriteJSON(harness, HeadlessOKJSON{ok = true, cmd = command.name})
}

// "device-tell ROOM_ID [TEXT]": writes to the members of a room that this computer writes nothing in.
headlessCommandLostTell :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	state := &harness.state
	roomID, ok := headlessParseNumber(command.args[0])
	if !ok {
		headlessWriteError(harness, command.name, "usage: device-tell ROOM_ID [TEXT]")
		return
	}
	serverID := state.selected_server_id
	text := command.args[1]
	if len(strings.trim_space(text)) == 0 {
		text = common.textWithoutIsolates(State_roomTellText(state, serverID, roomID))
	}
	sent, members := State_tellRoomMembers(state, serverID, roomID, text)
	headlessWriteJSON(
		harness,
		HeadlessLostToldJSON{true, command.name, roomID, sent, members},
	)
}
