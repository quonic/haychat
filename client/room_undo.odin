package client

import "../common"
import "core:fmt"
import "core:math/rand"
import "core:strings"

// Undoes in the encrypted rooms what a lost computer of the account did there and the user does not
// want to stay (#86 package MD6, docs/plan/2026-12-24-multi-device.md, section 8.1, D33 and D40),
// and says what comes of it. What there is to undo is in room_lost.odin.
//
// - A manager signs the opposite of the entry. Somebody who may manage the members of the room, but
//   is not a manager, has the server take the person out, as on the Members page. Anybody else can
//   ask the server for that too, for whom the lost computer had let in itself, on the day that the
//   user named or later (ClientRemoveAddedByLost, common/lost_device.odin). For all else a manager
//   has to do it.
// - One step at a time, because two changes would name the same version of the log. The next one
//   goes out when the log shows the last, and the same one again after a pause when nothing comes
//   of it. No refusal is an error of the user's, so none is shown as one.
// - The computer on which the user answered begins at once. The others wait a while, so that they
//   do not all sign the same: they are there in case that one went off.
// - When a minute has passed without a step, the room says that it is not done, and the user can
//   write to the members (State_tellRoomMembers) or say that the person may stay after all.

// How long the other computers leave it to the one that the user answered on.
ROOM_UNDO_OTHERS_SECONDS :: 30
// When the room says that the server does not do it: that long after the last step that the log
// shows. The server's limits let a client change only so much at once.
ROOM_UNDO_NOTE_MS :: 60_000

RoomUndo :: struct {
	retry:    E2EERetry,
	sinceMS:  i64, // Since when nothing was undone (State_e2eeNowMS), 0: there is nothing to undo
	left:     int, // How much there is to undo
	isLate:   bool, // ROOM_UNDO_NOTE_MS have passed
	refusals: [dynamic]RoomHelpRefusal, // in memory only: a restart asks once more
}

// Why the server does not take somebody out for this account. With another day it may.
RoomHelpRefusal :: struct {
	deviceKey: common.DevicePublicKeyBytes,
	since:     u64,
	userID:    int,
	result:    common.AddedByLostResult,
}

// Tests swap it under roomLogSendBridgeTestMutex.
roomLostHelpBridge: proc(
	transport: ^ClientServerTransport,
	roomID, userID: int,
	lost: common.LostDevice,
) -> bool = ClientServerTransport_removeAddedByLost

RoomUndoWay :: enum u8 {
	Sign, // This account is a manager
	Server, // It manages the room's members on the server
	Help, // The server helps because the computer was lost
	Manager, // Only a manager can, or another one
}

State_roomUndoWay :: proc(
	state: ^State,
	serverID, roomID: int,
	question: RoomLostQuestion,
) -> RoomUndoWay {
	selfUserID := State_selfUserID(state, serverID)
	if question.userID == selfUserID {
		return .Manager // Nobody lets themselves in
	}
	rights := roomLogRights(state, serverID, roomID)
	if .TookOut in question.deeds && !rights.canAdd {
		return .Manager
	}
	if .SetAccess in question.deeds && !rights.canSetAccess {
		return .Manager
	}
	if rights.isManager || question.deeds == {.TookOut} {
		return .Sign
	}
	if question.deeds != {.LetIn} {
		return .Manager // A manager could let themselves in again
	}
	if rights.canRemove {
		return .Server
	}
	lost, _ := State_lostDevice(state, question.deviceKey)
	if !question.member.byLostDevice || lost.since == 0 {
		return .Manager
	}
	if State_roomHelpRefusal(state, serverID, roomID, question) != .Removed {
		return .Manager
	}
	return .Help
}

// Why the server does not help with it, or Removed.
State_roomHelpRefusal :: proc(
	state: ^State,
	serverID, roomID: int,
	question: RoomLostQuestion,
) -> common.AddedByLostResult {
	room := State_findRoomLog(state, serverID, roomID)
	lost, _ := State_lostDevice(state, question.deviceKey)
	if room != nil {
		for refusal in room.lost.undo.refusals {
			if refusal.userID == question.userID &&
			   refusal.deviceKey == question.deviceKey &&
			   refusal.since == lost.since {
				return refusal.result
			}
		}
	}
	return .Removed
}

// What the server said to State_roomUndoAsk.
State_receiveAddedByLost :: proc(
	state: ^State,
	serverID, roomID, userID: int,
	result: common.AddedByLostResult,
) {
	lost := State_roomLost(state, serverID, roomID)
	if lost == nil {
		return
	}
	switch result {
	case .Removed, .RequesterManages, .DeviceNotRemoved, .NotAllowed, .Failed:
		return // The log says it soon, or the next try is another one
	case .NotMember:
		State_requestRoomLog(state, serverID, roomID)
		return
	case .TargetManages, .OtherAdded, .DayUnknown, .AddedBefore, .AddedTooLongAgo, .Invalid:
	}
	for question in lost.questions {
		if question.userID != userID {
			continue
		}
		word, _ := State_lostDevice(state, question.deviceKey)
		append(
			&lost.undo.refusals,
			RoomHelpRefusal{question.deviceKey, word.since, userID, result},
		)
	}
	lost.undo.retry = {} // for the next one
}

// Tells the keys of every room whether they may be given out, and does the next step of what is to
// be undone. State_e2eeTick calls it. Whether a room has something else to say.
State_roomLostTick :: proc(state: ^State) -> (changed: bool) {
	if len(state.config.lost_devices) == 0 {
		return false
	}
	places := make([dynamic][2]int, context.temp_allocator)
	for logs in state.roomLogs {
		for room in logs.rooms {
			append(&places, [2]int{logs.serverID, room.roomID})
		}
	}
	for place in places {
		serverID, roomID := place[0], place[1]
		lost := State_roomLost(state, serverID, roomID)
		if lost == nil {
			continue
		}
		if holds := State_roomLostHolds(state, serverID, roomID); holds != lost.wasHeld {
			lost.wasHeld = holds
			changed = true
			if holds {
				State_voiceE2EEHeld(state, serverID, roomID)
			} else {
				State_roomChainsLogChanged(state, serverID, roomID)
			}
			// That can have moved it.
			lost = State_roomLost(state, serverID, roomID)
			if lost == nil {
				continue
			}
		}
		changed |= State_roomUndoTick(state, serverID, roomID, lost)
	}
	return changed
}

@(private = "file")
State_roomUndoTick :: proc(
	state: ^State,
	serverID, roomID: int,
	lost: ^RoomLost,
) -> (
	changed: bool,
) {
	undo := &lost.undo
	left := 0
	for question in lost.questions {
		left += question.status == .Undo ? card(question.deeds) : 0
	}
	isStep := left < undo.left
	undo.left = left
	if left == 0 {
		changed = undo.isLate
		undo.sinceMS, undo.isLate, undo.retry = 0, false, {}
		return changed
	}
	nowMS := State_e2eeNowMS(state)
	if undo.sinceMS == 0 || isStep {
		changed = undo.isLate
		undo.sinceMS, undo.isLate = max(nowMS, 1), false
	}
	if !undo.isLate && nowMS - undo.sinceMS >= ROOM_UNDO_NOTE_MS {
		undo.isLate = true
		changed = true
	}
	if E2EERetry_paused(undo.retry, nowMS) ||
	   !State_isServerConnected(state, serverID) ||
	   State_roomLogChangeOnItsWay(state, serverID, roomID) {
		return changed
	}
	if State_roomUndoNext(state, serverID, roomID, lost) {
		// Nothing is left of the pause once the log moves (State_roomLost).
		E2EERetry_failed(&undo.retry, nowMS, rand.float64())
	}
	return changed
}

// The next step, if there is one that this account can do. Managers go first: they could let
// anybody in again.
@(private = "file")
State_roomUndoNext :: proc(
	state: ^State,
	serverID, roomID: int,
	lost: ^RoomLost,
) -> (
	tried: bool,
) {
	order := [?]common.LostDeed{.MadeManager, .SetAccess, .LetIn, .TookManager, .TookOut}
	for deed in order {
		for question in lost.questions {
			if question.status != .Undo ||
			   deed not_in question.deeds ||
			   (question.toldAt != 0 &&
					   e2eeNowUnix() - question.toldAt < ROOM_UNDO_OTHERS_SECONDS) {
				continue
			}
			switch State_roomUndoWay(state, serverID, roomID, question) {
			case .Manager:
				continue
			case .Sign:
				State_roomUndoSign(state, serverID, roomID, question, deed)
			case .Server:
				State_removeRoomMember(state, serverID, roomID, question.userID)
			case .Help:
				State_roomUndoAsk(state, serverID, roomID, question)
			}
			return true
		}
	}
	return false
}

@(private = "file")
State_roomUndoSign :: proc(
	state: ^State,
	serverID, roomID: int,
	question: RoomLostQuestion,
	deed: common.LostDeed,
) {
	actions := [common.LostDeed]common.RoomLogAction {
		.LetIn       = .Remove,
		.MadeManager = .RemoveManager,
		.TookOut     = .Add,
		.TookManager = .AddManager,
		.SetAccess   = .SetAccess,
	}
	errorMessage, _ := State_roomLogAppend(
		state,
		serverID,
		roomID,
		actions[deed],
		question.userID,
		question.access,
		isUndo = true,
	)
	if len(errorMessage) > 0 {
		fmt.printfln("[Info] Room %d: what a lost computer did stays for now: %s", roomID, errorMessage)
	}
}

@(private = "file")
State_roomUndoAsk :: proc(
	state: ^State,
	serverID, roomID: int,
	question: RoomLostQuestion,
) {
	index := State_selectedTransportIndexForServerID(state^, serverID)
	lost, isLost := State_lostDevice(state, question.deviceKey)
	if index < 0 || !isLost {
		return
	}
	ClientNetworkWorker_lock(state.networkWorker)
	defer ClientNetworkWorker_unlock(state.networkWorker)
	roomLostHelpBridge(&state.serverTransports[index], roomID, question.userID, lost)
}

// ── What the user reads ──────────────────────────────────────────

State_roomNameInText :: proc(state: ^State, serverID, roomID: int) -> string {
	if room := State_knownRoom(state, serverID, roomID); room != nil && len(room.name) > 0 {
		return fmt.tprintf("#%s", common.nameInText(room.name))
	}
	return fmt.tprintf("room %d", roomID)
}

// What the room says while this computer writes nothing in it because of a lost one, or "". Temp.
State_roomLostNote :: proc(state: ^State, serverID, roomID: int) -> string {
	lost := State_roomLost(state, serverID, roomID)
	if lost == nil {
		return ""
	}
	open, undone, byManager: [dynamic; 4]RoomLostQuestion
	openCount := 0
	for question in lost.questions {
		if !RoomLostQuestion_holds(question) {
			continue
		}
		if question.status == .Open {
			openCount += 1
			append(&open, question)
		} else if State_roomUndoWay(state, serverID, roomID, question) == .Manager {
			append(&byManager, question)
		} else {
			append(&undone, question)
		}
	}
	room := State_roomNameInText(state, serverID, roomID)
	switch {
	case openCount > 0:
		device := State_deviceTitle(state, open[0].deviceKey)
		what := "changed who can invite people to this room"
		if openCount > 1 {
			what = fmt.tprintf("did %d things in this room", openCount)
		} else if open[0].userID != 0 {
			name := State_roomLogUserName(state, serverID, open[0].userID)
			what = fmt.tprintf(
				.LetIn in open[0].deeds ? "let %s into this room" : "made %s a manager here",
				common.nameInText(name),
			)
			if !open[0].member.byLostDevice && .LetIn in open[0].deeds {
				what = fmt.tprintf("let somebody in who let %s in", common.nameInText(name))
			}
		}
		return fmt.tprintf(
			"%s, which was lost, %s. Say what may stay before you write here.",
			device,
			what,
		)
	case len(byManager) > 0:
		return fmt.tprintf(
			"Only a manager can %s. You are not writing there until one does.",
			State_roomUndoText(state, serverID, room, byManager[:]),
		)
	case len(undone) > 0 && lost.undo.isLate:
		return fmt.tprintf(
			"The server does not %s. You are not writing there until it does. Tell the others " +
			"another way.",
			State_roomUndoText(state, serverID, room, undone[:]),
		)
	case len(undone) > 0:
		return fmt.tprintf(
			"HayChat is about to %s. Your messages wait until that is done.",
			State_roomUndoText(state, serverID, room, undone[:]),
		)
	}
	return ""
}

// "remove Mallory from #plans", for a sentence. Temporary.
@(private = "file")
State_roomUndoText :: proc(
	state: ^State,
	serverID: int,
	room: string,
	questions: []RoomLostQuestion,
) -> string {
	names := make([dynamic]string, 0, 4, context.temp_allocator)
	isRole := true
	for question in questions {
		if question.userID == 0 {
			continue
		}
		append(&names, State_roomLogUserName(state, serverID, question.userID))
		isRole &&= .LetIn not_in question.deeds
	}
	switch {
	case len(names) == 0:
		return fmt.tprintf("change back who can invite people to %s", room)
	case isRole:
		return fmt.tprintf("take the manager role in %s from %s", room, common.namesInText(names[:]))
	}
	return fmt.tprintf("remove %s from %s", common.namesInText(names[:]), room)
}

// Who signed one of the entries of a question, ready for a sentence, and " on 2027-01-03" or "".
// The day is the word of whoever signed it. Temporary.
@(private = "file")
State_lostEntryWords :: proc(
	state: ^State,
	place: RoomLostPlace,
	entry: RoomLostEntry,
) -> (
	who, dated: string,
) {
	if entry.byLostDevice {
		who = State_deviceTitle(state, place.deviceKey)
	} else if entry.byUserID == State_selfUserID(state, place.serverID) {
		who = "You" // on another computer, to somebody whom the lost one had let in
	} else {
		who = common.nameInText(State_roomLogUserName(state, place.serverID, entry.byUserID))
	}
	if day := messageDeviceDate(entry.createdAt); len(day) > 0 {
		dated = fmt.tprintf(" on %s", day)
	}
	return who, dated
}

// What the lost computer did, as a sentence: "Laptop added Mallory to #plans on 2027-01-03."
// Temporary.
State_lostQuestionText :: proc(state: ^State, place: RoomLostPlace) -> string {
	serverID := place.serverID
	room := State_roomNameInText(state, serverID, place.roomID)
	memberBy, memberOn := State_lostEntryWords(state, place, place.member)
	managerBy, managerOn := State_lostEntryWords(state, place, place.manager)
	if place.userID == 0 {
		// What it was before is what the user can have back.
		text := "%s changed %s%s: now only admins can invite people."
		if place.access == .AdminInvite {
			text = "%s changed %s%s: now every member can invite people."
		}
		return fmt.tprintf(text, managerBy, room, managerOn)
	}
	if place.userID == State_selfUserID(state, serverID) {
		if .TookOut in place.deeds {
			return fmt.tprintf(
				"%s took you out of %s%s. Somebody who can invite people has to add you again.",
				memberBy,
				room,
				memberOn,
			)
		}
		return fmt.tprintf(
			"%s took the manager role in %s from you%s. Another manager has to give it back.",
			managerBy,
			room,
			managerOn,
		)
	}
	whom := common.nameInText(State_roomLogUserName(state, serverID, place.userID))
	parts: [dynamic; 2]string
	if .LetIn in place.deeds {
		append(&parts, fmt.tprintf("%s added %s to %s%s.", memberBy, whom, room, memberOn))
	} else if .TookOut in place.deeds {
		append(&parts, fmt.tprintf("%s took %s out of %s%s.", memberBy, whom, room, memberOn))
	}
	if .MadeManager in place.deeds {
		text := "%s made %s a manager of %s%s."
		append(&parts, fmt.tprintf(text, managerBy, whom, room, managerOn))
	} else if .TookManager in place.deeds {
		text := "%s took the manager role from %s in %s%s."
		append(&parts, fmt.tprintf(text, managerBy, whom, room, managerOn))
	}
	return strings.join(parts[:], " ", context.temp_allocator)
}

// What becomes of the user's answer, for a line below the question, or "". Static or temporary.
State_lostAnswerText :: proc(state: ^State, place: RoomLostPlace) -> string {
	switch place.status {
	case .Open:
		return ""
	case .Stays:
		if place.toldBy != {} {
			// Perhaps it was not the user who said it.
			return fmt.tprintf(
				"It was said on %s that this may stay. If that was not you, change it here.",
				State_otherDeviceTitle(state, place.toldBy),
			)
		}
		return "You said that this may stay."
	case .Undo:
	}
	if State_roomUndoWay(state, place.serverID, place.roomID, place.question) != .Manager {
		return "HayChat is undoing this."
	}
	// With a day named and none of the rest in the way the server would have helped.
	why := ""
	#partial switch State_roomHelpRefusal(state, place.serverID, place.roomID, place.question) {
	case .AddedBefore:
		why = " The server helps only with people who were added on the day that you named or later."
	case .AddedTooLongAgo:
		why =
			" The server helps only with people who were added in the 90 days before the computer " +
			"was removed."
	case .DayUnknown:
		why = " The server helps only when it knows since when somebody else had the computer."
	}
	managers := State_roomLogManagerNames(state, place.serverID, place.roomID)
	if verified := State_roomLogVerified(state, place.serverID, place.roomID);
	   verified == nil || len(verified.managers) == 0 {
		managers = "an admin of the server"
	}
	return fmt.tprintf("Only a manager can undo this. Ask %s.%s", managers, why)
}

// ── Telling the members ──────────────────────────────────────────

// Whom State_tellRoomMembers writes to: every member except this account and those whom the user
// did not say yes to. Ascending, temporary.
State_roomMembersToTell :: proc(state: ^State, serverID, roomID: int) -> [dynamic]int {
	members := make([dynamic]int, context.temp_allocator)
	verified := State_roomLogVerified(state, serverID, roomID)
	lost := State_roomLost(state, serverID, roomID)
	if verified == nil || lost == nil {
		return members
	}
	each: for userID in State_roomLogMemberIDs(state, serverID, roomID) {
		if userID == State_selfUserID(state, serverID) {
			continue
		}
		for question in lost.questions {
			if question.userID == userID && RoomLostQuestion_holds(question) {
				continue each
			}
		}
		append(&members, userID)
	}
	return members
}

// What the message says before the user changes it. Temporary.
State_roomTellText :: proc(state: ^State, serverID, roomID: int) -> string {
	names := make([dynamic]string, 0, 4, context.temp_allocator)
	if lost := State_roomLost(state, serverID, roomID); lost != nil {
		for question in lost.questions {
			if RoomLostQuestion_holds(question) && question.userID != 0 {
				append(&names, State_roomLogUserName(state, serverID, question.userID))
			}
		}
	}
	room := State_roomNameInText(state, serverID, roomID)
	if len(names) == 0 {
		return fmt.tprintf(
			"One of my computers was lost, and somebody else may have used it in %s. Please write " +
			"nothing there that not everybody may read, until I say that it is all right again.",
			room,
		)
	}
	return fmt.tprintf(
		"One of my computers was lost, and it was used to let %s into %s. I did not do that. Please " +
		"write nothing there for now that they should not read. A manager of the room can take " +
		"them out.",
		common.namesInText(names[:]),
		room,
	)
}

// Writes text to each of the members as a direct message. sent counts those that went out or wait
// for the person's key.
State_tellRoomMembers :: proc(
	state: ^State,
	serverID, roomID: int,
	text: string,
) -> (
	sent, count: int,
) {
	members := State_roomMembersToTell(state, serverID, roomID)
	for userID in members {
		sent += int(State_sendDirectText(state, serverID, userID, text))
	}
	return sent, len(members)
}
