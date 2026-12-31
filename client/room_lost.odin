package client

import "../common"
import "core:slice"

// What a lost computer of the account did in the encrypted rooms, and what the user says to it
// (#86 package MD6, docs/plan/2026-12-24-multi-device.md, sections 8.1 and 12.2, D33). What
// follows from the answers is in room_undo.odin.
//
// The member log says who let in whom, and by which computer. roomLostWalk goes through it from the
// beginning and keeps what is left of what the lost one did:
//
// - Whom it let in and who is still there, whom it made a manager, whom it took out or took the
//   role from, and whether it changed who may invite people. The last entry about somebody decides,
//   whatever there was before: the user can have thrown Mallory out on that computer, and then the
//   thief let them in again there. The log cannot tell the two apart.
// - The same for what was done by somebody whom it had let in, or made a manager, unless the user
//   has said that this one may stay. And so on for those.
// - The manager's role of somebody whom it had let in, whoever gave it. That was in good faith, but
//   it outlives being taken out of the room, and a manager lets themselves in again. So it is asked
//   about too when that one had left, or the server or the lost computer had taken them out, before
//   they got the role. Only somebody else who takes them out or lets them in ends it.
// - Whoever was taken out and let in again since by somebody else, or by another computer of the
//   account, is that one's doing. An entry of the server only ever takes something away.
//
// The user is asked about all of it, whatever day they named: the dates in the log are the word of
// whoever signed the entry, and the lost computer can have written any. While something is not
// answered or not undone that lets people read (ROOM_LOST_HOLDS), this computer writes nothing in
// the room and gives out no keys there (State_roomWaits).
//
// Without a word that a computer was lost there is nothing of this.

// What keeps this computer from writing: somebody reads, or can let others read, whom the lost
// computer let in. Whom it took out reads less than before, and so does a room that it closed to
// invitations by members. The user is asked about that too, but can write meanwhile
// (RoomLostQuestion_holds).
ROOM_LOST_HOLDS :: common.LostDeeds{.LetIn, .MadeManager, .SetAccess}

RoomLostStatus :: enum u8 {
	Open, // The user has not said anything to it
	Stays,
	Undo, // It is to be undone, and the log does not show that yet
}

// One entry of the log: who signed it, and when by that one's word.
RoomLostEntry :: struct {
	byUserID:     int, // this account for the lost computer
	byLostDevice: bool,
	version:      int,
	createdAt:    u64, // Unix seconds
}

RoomLostQuestion :: struct {
	deviceKey: common.DevicePublicKeyBytes, // the lost computer, by the key that it had last
	userID:    int, // 0 for who may invite people
	deeds:     common.LostDeeds,
	status:    RoomLostStatus,
	// The entry by which the account is a member, or is none any more; and the one by which it is a
	// manager or not, or that changed who may invite. Version 0 without one.
	member:    RoomLostEntry,
	manager:   RoomLostEntry,
	// Who could invite people before, for SetAccess. With MemberInvite the lost computer closed the
	// room, and otherwise it opened it.
	access:    common.RoomLogAccess,
	// Of the answer, if it came from another computer: which one, and when (Unix seconds).
	toldBy:    common.DevicePublicKeyBytes,
	toldAt:    i64,
}

// What a room has of the lost computers, made again when the log or anything about them changed.
RoomLost :: struct {
	version:   int, // of the log
	revision:  int, // OwnDevices.lostRevision
	questions: [dynamic]RoomLostQuestion, // in the order of the log
	// As the room's keys were last told (State_roomLostTick).
	wasHeld:   bool,
	undo:      RoomUndo,
}

RoomLost_deinit :: proc(lost: ^RoomLost) {
	delete(lost.questions)
	delete(lost.undo.refusals)
	lost^ = {}
}

// What the user said about lostKey in one room. Temporary.
@(private = "file")
RoomLostAnswers :: map[int]KeyStoreLostAnswer

@(private = "file")
RoomLostPerson :: struct {
	deeds:           common.LostDeeds,
	// The lost computer, or somebody by it, let them in last, and nobody else has taken them out.
	isGuest:         bool,
	member, manager: RoomLostEntry,
}

// What is left in the log of what the lost computer did. lostKeys: every key that it has had.
// founders: the managers that the first entry names. questions gets one for each account, and one
// for who may invite people.
roomLostWalk :: proc(
	events: []RoomLogEventLine,
	founders: []int,
	selfUserID: int,
	lostKey: common.DevicePublicKeyBytes,
	lostKeys: []common.DevicePublicKeyBytes,
	answers: map[int]KeyStoreLostAnswer,
	questions: ^[dynamic]RoomLostQuestion,
) {
	people := make(map[int]RoomLostPerson, context.temp_allocator)
	access, accessBefore: common.RoomLogAccess
	isLostOne :: proc(
		line: RoomLogEventLine,
		selfUserID: int,
		lostKeys: []common.DevicePublicKeyBytes,
	) -> bool {
		return line.actorUserID == selfUserID && slice.contains(lostKeys, line.actorDeviceKey)
	}
	for line in events {
		isLostOnes := isLostOne(line, selfUserID, lostKeys)
		isDoubtful := isLostOnes
		if line.actorUserID != 0 && line.actorUserID != selfUserID {
			// By what it could do this: as a manager, or because members may invite.
			by := common.LostDeed.LetIn
			if line.actorWasManager {
				by = .MadeManager
			}
			mayStay := roomLostStays(answers, line.actorUserID, {by})
			isDoubtful = by in people[line.actorUserID].deeds && !mayStay
		}
		entry := RoomLostEntry{line.actorUserID, isLostOnes, line.version, line.createdAt}
		person := people[line.targetUserID]
		switch line.action {
		case .Create:
			access = line.access
			for founder in founders {
				if isLostOnes && founder != selfUserID {
					people[founder] = {
						deeds   = {.MadeManager},
						manager = entry,
					}
				}
			}
			continue
		case .Add:
			person.deeds -= {.LetIn, .TookOut}
			// The user's own account needs no question.
			person.isGuest = isDoubtful && line.targetUserID != selfUserID
			if person.isGuest {
				person.deeds += {.LetIn}
				person.member = entry
			}
		case .Remove, .Leave:
			person.deeds -= {.LetIn, .TookOut}
			// Somebody who leaves does so themselves, whoever let them in.
			if line.action == .Leave ? isLostOnes : isDoubtful {
				person.deeds += {.TookOut}
				person.member = entry
			}
			if line.action == .Remove && !isDoubtful && line.actorUserID != 0 {
				person.isGuest = false
			}
		case .AddManager:
			person.deeds -= {.MadeManager, .TookManager}
			isGuest := person.isGuest && !roomLostStays(answers, line.targetUserID, {.LetIn})
			if (isDoubtful || isGuest) && line.targetUserID != selfUserID {
				person.deeds += {.MadeManager}
				person.manager = entry
			}
		case .RemoveManager:
			person.deeds -= {.MadeManager, .TookManager}
			if isDoubtful {
				person.deeds += {.TookManager}
				person.manager = entry
			}
		case .SetAccess:
			// Under 0, which is no account.
			if !isDoubtful {
				people[0] = {}
			} else if line.access != access {
				// Nothing is left of it when it closes again what it had opened. The other way
				// round there is: who opens it may not be the one who had closed it.
				isClosedAgain := line.access == .AdminInvite && .SetAccess in people[0].deeds
				people[0] = {}
				if !isClosedAgain {
					people[0] = {
						deeds   = {.SetAccess},
						manager = entry,
					}
				}
				accessBefore = access
			}
			access = line.access
			continue
		case .SetDevices:
			continue
		}
		people[line.targetUserID] = person
	}
	first := len(questions)
	for userID, &person in people {
		if person.deeds == {} {
			continue
		}
		// A guest of the lost computer's whom it took out itself, with a role: to undo both would
		// let them in again.
		if person.isGuest &&
		   person.deeds == {.TookOut, .MadeManager} &&
		   !roomLostStays(answers, userID, {.LetIn}) {
			person.deeds = {.MadeManager}
		}
		question := RoomLostQuestion {
			deviceKey = lostKey,
			userID    = userID,
			deeds     = person.deeds,
			member    = person.member,
			manager   = person.manager,
			access    = accessBefore,
		}
		if answer, isAnswered := answers[userID]; isAnswered {
			if roomLostStays(answers, userID, person.deeds) {
				question.status = .Stays
			} else if !answer.stays && answer.deeds & person.deeds != {} {
				question.status = .Undo
			}
			if answer.toldBy != {} {
				question.toldBy, question.toldAt = answer.toldBy, i64(answer.heardAt / 1_000)
			}
		}
		append(questions, question)
	}
	slice.sort_by(questions[first:], proc(a, b: RoomLostQuestion) -> bool {
		at, bt := max(a.member.version, a.manager.version), max(b.member.version, b.manager.version)
		return at < bt || (at == bt && a.userID < b.userID)
	})
}

// Whether the user has said that all of deeds may stay as it is.
@(private = "file")
roomLostStays :: proc(
	answers: map[int]KeyStoreLostAnswer,
	userID: int,
	deeds: common.LostDeeds,
) -> bool {
	answer, isAnswered := answers[userID]
	return isAnswered && answer.stays && deeds - answer.deeds == {}
}

// Every key that the computer had that goes by lostKey now. Temporary.
@(private = "file")
lostDeviceKeys :: proc(
	known: ^common.KnownDeviceLists,
	lostKey: common.DevicePublicKeyBytes,
) -> []common.DevicePublicKeyBytes {
	keys := make([dynamic]common.DevicePublicKeyBytes, 0, 2, context.temp_allocator)
	append(&keys, lostKey)
	for device in known.devices {
		if device.deviceKey != lostKey &&
		   common.KnownDeviceLists_currentDevice(known, device.deviceKey) == lostKey {
			append(&keys, device.deviceKey)
		}
	}
	return keys[:]
}

// ── In the running client ────────────────────────────────────────

// What the room has of the lost computers, or nil: no computer was lost, or the log is not here.
// Borrowed from State.
State_roomLost :: proc(state: ^State, serverID, roomID: int) -> ^RoomLost {
	if len(state.config.lost_devices) == 0 {
		return nil
	}
	room := State_findRoomLog(state, serverID, roomID)
	index := State_e2eeServerIndex(state^, serverID)
	if room == nil || room.status != .Verified || room.state.version == 0 || index < 0 {
		return nil
	}
	lost := &room.lost
	if lost.version == room.state.version && lost.revision == state.ownDevices.lostRevision {
		return lost
	}
	if lost.version != room.state.version {
		lost.undo.retry = {} // the last step is through, or somebody else's was
	}
	lost.version, lost.revision = room.state.version, state.ownDevices.lostRevision
	clear(&lost.questions)
	known := State_ownDeviceLists(state)
	for word in State_lostDevices(state) {
		lostKey := common.KnownDeviceLists_currentDevice(known, word.deviceKey)
		roomLostWalk(
			room.events[:],
			room.founders[:],
			State_selfUserID(state, serverID),
			lostKey,
			lostDeviceKeys(known, lostKey),
			KeyStore_lostAnswersIn(state.e2ee[index].store, lostKey, roomID),
			&lost.questions,
		)
	}
	return lost
}

// Something about the lost computers or the answers changed: every room looks again.
State_roomLostChanged :: proc(state: ^State) {
	state.ownDevices.lostRevision += 1
}

// Whether somebody may read in the room whom the user has not said yes to, because of a lost
// computer.
State_roomLostHolds :: proc(state: ^State, serverID, roomID: int) -> bool {
	if lost := State_roomLost(state, serverID, roomID); lost != nil {
		for question in lost.questions {
			if RoomLostQuestion_holds(question) {
				return true
			}
		}
	}
	return false
}

// Whether the user said of whom this entry of the log let in that they may stay, and on which
// computer if it was not this one.
State_roomLostEntryStays :: proc(
	state: ^State,
	serverID, roomID, version: int,
) -> (
	stays: bool,
	toldBy: common.DevicePublicKeyBytes,
) {
	if lost := State_roomLost(state, serverID, roomID); lost != nil {
		for question in lost.questions {
			if question.member.version == version {
				return question.status == .Stays, question.toldBy
			}
		}
	}
	return
}

RoomLostQuestion_holds :: proc(question: RoomLostQuestion) -> bool {
	held := question.deeds & ROOM_LOST_HOLDS
	if question.access == .MemberInvite {
		held -= {.SetAccess} // only admins could invite people since, and not before
	}
	return question.status != .Stays && held != {}
}

// Whether this client writes nothing in the room and gives out no keys there: a removed device
// could still sign something in it (State_roomLogWaitsForRemoval, D34), or a lost computer let
// somebody in (D33).
State_roomWaits :: proc(state: ^State, serverID, roomID: int) -> bool {
	return(
		State_roomLogWaitsForRemoval(state, serverID, roomID) != 0 ||
		State_roomLostHolds(state, serverID, roomID) \
	)
}

// The same, when the user is told of it. The log mostly has a removal in a moment, and for that
// long nothing is said (State_roomLogRemovalNote).
State_roomWaitsForLong :: proc(state: ^State, serverID, roomID: int) -> bool {
	return(
		State_roomLostHolds(state, serverID, roomID) ||
		len(State_roomLogRemovalNote(state, serverID, roomID)) > 0 \
	)
}

// A question in one of the rooms.
RoomLostPlace :: struct {
	serverID, roomID: int,
	using question:   RoomLostQuestion,
}

// All that there is to ask or to tell about lost computers, room after room. The logs come in any
// order, so this has one of its own: nothing changes places under the pointer. Temporary.
State_lostPlaces :: proc(state: ^State) -> [dynamic]RoomLostPlace {
	places := make([dynamic]RoomLostPlace, context.temp_allocator)
	if len(state.config.lost_devices) == 0 {
		return places
	}
	rooms := make([dynamic][2]int, context.temp_allocator)
	for logs in state.roomLogs {
		for room in logs.rooms {
			append(&rooms, [2]int{logs.serverID, room.roomID})
		}
	}
	slice.sort_by(rooms[:], proc(first, second: [2]int) -> bool {
		return first[0] < second[0] || (first[0] == second[0] && first[1] < second[1])
	})
	for room in rooms {
		if lost := State_roomLost(state, room[0], room[1]); lost != nil {
			for question in lost.questions {
				append(&places, RoomLostPlace{room[0], room[1], question})
			}
		}
	}
	return places
}

// The user says whether what the lost computer did to userID in the room stays so. It can be said
// again at any time, and the last answer counts, on every computer. False when there is no such
// question.
State_answerRoomLost :: proc(
	state: ^State,
	serverID, roomID: int,
	deviceKey: common.DevicePublicKeyBytes,
	userID: int,
	stays: bool,
) -> bool {
	lost := State_roomLost(state, serverID, roomID)
	index := State_e2eeServerIndex(state^, serverID)
	if lost == nil || index < 0 {
		return false
	}
	for question in lost.questions {
		if question.deviceKey == deviceKey && question.userID == userID {
			State_giveLostAnswer(state, &state.e2ee[index], roomID, question, stays)
			State_lostAnswersGiven(state, serverID)
			return true
		}
	}
	return false
}

// "All of these may stay": everything that is not answered yet.
State_answerAllRoomsLost :: proc(state: ^State) {
	for place in State_lostPlaces(state) {
		index := State_e2eeServerIndex(state^, place.serverID)
		if place.status == .Open && index >= 0 {
			State_giveLostAnswer(state, &state.e2ee[index], place.roomID, place.question, true)
		}
	}
	for &e2ee in state.e2ee {
		State_lostAnswersGiven(state, e2ee.serverID)
	}
}

@(private = "file")
State_giveLostAnswer :: proc(
	state: ^State,
	e2ee: ^ServerE2EEState,
	roomID: int,
	question: RoomLostQuestion,
	stays: bool,
) {
	KeyStore_giveLostAnswer(
		&e2ee.store,
		question.deviceKey,
		{roomID = roomID, userID = question.userID, deeds = question.deeds, stays = stays},
		ownNowMS(),
	)
	if room := State_findRoomLog(state, e2ee.serverID, roomID); room != nil {
		// What the user has just said is tried at once, whatever the last answer led to.
		room.lost.undo = {
			refusals = room.lost.undo.refusals,
		}
	}
}

@(private = "file")
State_lostAnswersGiven :: proc(state: ^State, serverID: int) {
	State_roomLostChanged(state)
	state.ownMessages.knowsLost = false
	state.ownMessages.nextMS = 0
	if index := State_e2eeServerIndex(state^, serverID); index >= 0 {
		State_e2eeSaveStore(state, &state.e2ee[index])
	}
}
