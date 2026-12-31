package client

import "../common"
import "core:fmt"
import "core:strings"

// What the window says and asks after a computer of the account was lost or stolen (#86 package
// MD6, docs/plan/2026-12-24-multi-device.md, sections 8.1, 11.4 and 12.2): two pages of Settings →
// Devices, a notice, and a strip above the encrypted room that this computer writes nothing in.
// Drawn by view_lost.odin; what the answers do is in room_lost.odin and room_undo.odin.

DEVICES_LOST_ROOMS_TEXT ::
	"You can change \"May stay\" later. \"Take out\" happens at once in a room where you may do that: " +
	"if you change your mind, somebody has to add the person again. Until everybody you take out " +
	"is gone, this computer writes nothing in that room. The days are what the computers wrote " +
	"down that did it, so a day can be wrong."
DEVICES_LOST_MARKS_TEXT ::
	"Somebody else may have marked them, to make you trust a false key. Compare the numbers in " +
	"person or over a call that you trust. OK only puts the line away: the contact is not marked as " +
	"verified before you compare."
DEVICES_LOST_NOTHING_TEXT :: "There is nothing left to say here."
DEVICES_TELL_TEXT ::
	"Each of them gets it from you as a direct message, encrypted. The server can keep a message " +
	"back. If it is urgent, call them."

// ── The questions about rooms ────────────────────────────────────

LostPlaceView :: struct {
	place:    RoomLostPlace,
	text:     string,
	answer:   string, // What becomes of the user's answer, or ""
	// The buttons. Without undoText it is about this account, and there is only something to read.
	stayText: string,
	undoText: string,
	tellText: string, // The user should write to the members (State_roomTellIsDue), or ""
}

// The words of the two answers. Static.
lostAnswerWords :: proc(deeds: common.LostDeeds) -> (stay, undo: string) {
	switch {
	case .LetIn in deeds:
		return "May stay", "Take out"
	case .MadeManager in deeds:
		return "May stay a manager", "Take the role away"
	case .TookOut in deeds:
		return "Leave it so", "Let them in again"
	case .TookManager in deeds:
		return "Leave it so", "Give the role back"
	}
	return "Leave it so", "Change it back"
}

// Everything that there is to say about what lost computers did in rooms, those without an answer
// first. What the user has read about their own account is left out. Temporary.
buildLostPlaces :: proc(state: ^State) -> [dynamic]LostPlaceView {
	views := make([dynamic]LostPlaceView, context.temp_allocator)
	places := State_lostPlaces(state)
	for wantsOpen in ([2]bool{true, false}) {
		for place in places {
			isOwn := place.userID == State_selfUserID(state, place.serverID)
			if (place.status == .Open) != wantsOpen || (isOwn && !wantsOpen) {
				continue
			}
			view := LostPlaceView {
				place    = place,
				text     = State_lostQuestionText(state, place),
				answer   = State_lostAnswerText(state, place),
				stayText = "OK",
			}
			if !isOwn {
				view.stayText, view.undoText = lostAnswerWords(place.deeds)
			}
			if RoomLostQuestion_holds(place.question) &&
			   State_roomTellIsDue(state, place.serverID, place.roomID) {
				members := State_roomMembersToTell(state, place.serverID, place.roomID)
				view.tellText = tellMembersText(len(members))
			}
			append(&views, view)
		}
	}
	return views
}

// Whether the user should write to the members themselves: what was done stays for now, because
// the server does not undo it, or only somebody else can.
State_roomTellIsDue :: proc(state: ^State, serverID, roomID: int) -> bool {
	lost := State_roomLost(state, serverID, roomID)
	if lost == nil {
		return false
	}
	for question in lost.questions {
		if question.status == .Undo &&
		   RoomLostQuestion_holds(question) &&
		   (lost.undo.isLate ||
				   State_roomUndoWay(state, serverID, roomID, question) == .Manager) {
			return true
		}
	}
	return false
}

// ── The contacts whose numbers have to be compared again ─────────

LostMarkView :: struct {
	serverID, userID: int,
	text:             string,
}

// Temporary.
buildLostMarks :: proc(state: ^State) -> [dynamic]LostMarkView {
	views := make([dynamic]LostMarkView, context.temp_allocator)
	for e2ee in state.e2ee {
		for entry in e2ee.store.takenBack {
			if !entry.mark {
				continue
			}
			who := common.nameInText(State_e2eeUserName(state, e2ee.serverID, entry.userID))
			text := fmt.tprintf(
				"%s had marked %s as verified. Compare the numbers again.",
				State_deviceTitle(state, entry.deviceKey),
				who,
			)
			append(&views, LostMarkView{e2ee.serverID, entry.userID, text})
		}
	}
	return views
}

// The user has read it, of one contact or with 0 of everybody.
State_lostMarksRead :: proc(state: ^State, serverID := 0, userID := 0) {
	for &e2ee in state.e2ee {
		if (serverID == 0 || e2ee.serverID == serverID) &&
		   KeyStore_putAwayTakenBack(&e2ee.store, userID) {
			State_e2eeSaveStore(state, &e2ee)
		}
	}
}

// ── The pages ────────────────────────────────────────────────────

// Whether Settings → Devices has something to show about lost computers.
State_hasLostToShow :: proc(state: ^State) -> bool {
	return len(buildLostPlaces(state)) > 0 || len(buildLostMarks(state)) > 0
}

State_openLost :: proc(state: ^State) {
	State_openDevices(state)
	State_devicesShowPage(state, .Lost)
}

// Write to the members…: what HayChat suggests, for the user to change.
State_askTellMembers :: proc(state: ^State, serverID, roomID: int) {
	text := common.textWithoutIsolates(State_roomTellText(state, serverID, roomID))
	State_openDevices(state)
	State_devicesShowPage(state, .Tell)
	form := &state.devices
	form.tellServerID, form.tellRoomID = serverID, roomID
	clear(&form.message)
	append(&form.message, text)
}

State_tellMembersConfirm :: proc(state: ^State) {
	form := &state.devices
	if form.page != .Tell {
		return
	}
	text := strings.trim_space(string(form.message[:]))
	if len(text) == 0 {
		form.problem = "Write something first."
		return
	}
	sent, count := State_tellRoomMembers(state, form.tellServerID, form.tellRoomID, text)
	clear(&form.message)
	State_devicesShowPage(state, .Lost)
	switch {
	case count == 0:
		form.done = "There is nobody left to write to."
	case sent == count:
		form.done = DEVICES_TOLD_ALL_TEXT
	case:
		form.problem = "HayChat could not write to all of them. Tell them another way."
	}
}

DEVICES_TOLD_ALL_TEXT :: "Your message is on its way."

// ── The notice ───────────────────────────────────────────────────

// What the user has to look at after a computer was lost. Texts are temporary or static.
State_lostNotice :: proc(state: ^State) -> (notice: OwnDeviceNotice) {
	if len(state.config.lost_devices) == 0 {
		return {}
	}
	rooms := make([dynamic][2]int, context.temp_allocator)
	holds := false
	first: RoomLostPlace
	for place in State_lostPlaces(state) {
		if place.status != .Open {
			continue
		}
		if len(rooms) == 0 {
			first = place
		}
		room := [2]int{place.serverID, place.roomID}
		if len(rooms) == 0 || rooms[len(rooms) - 1] != room {
			append(&rooms, room)
		}
		holds ||= RoomLostQuestion_holds(place.question)
	}
	if len(rooms) > 0 {
		what := State_roomNameInText(state, first.serverID, first.roomID)
		if len(rooms) > 1 {
			what = fmt.tprintf("%d encrypted rooms", len(rooms))
		}
		notice.kind = .Lost
		notice.device = first.deviceKey
		notice.title = fmt.tprintf(
			"%s, which was lost, changed who can read %s.",
			State_deviceTitle(state, first.deviceKey),
			what,
		)
		notice.text = "Somebody else may have done that. Say what may stay."
		if holds {
			notice.text =
				"Somebody else may have done that. This computer writes nothing there until you " +
				"have said what may stay."
		}
		return
	}
	marks := buildLostMarks(state)
	if len(marks) > 0 {
		notice.kind = .LostMarks
		notice.title = marks[0].text
		if len(marks) > 1 {
			notice.title = fmt.tprintf(
				"A computer that was lost had marked %d contacts as verified. Compare the " +
				"numbers again.",
				len(marks),
			)
		}
		notice.text = DEVICES_LOST_MARKS_TEXT
	}
	return
}

// ── The strip above the room ─────────────────────────────────────

RoomLostAction :: enum u8 {
	None,
	Stay, // place may stay
	Undo, // place is undone
	Show, // the page with all of them
	Tell, // Write to the members…
}

ROOM_LOST_BUTTONS_MAX :: 3

RoomLostStrip :: struct {
	text:    string, // "" without one
	// The question that Stay and Undo are about.
	place:   RoomLostPlace,
	buttons: [dynamic; ROOM_LOST_BUTTONS_MAX]RoomLostButton,
}

RoomLostButton :: struct {
	action: RoomLostAction,
	text:   string,
}

// Texts are temporary or static.
buildRoomLostStrip :: proc(state: ^State, serverID, roomID: int) -> (strip: RoomLostStrip) {
	strip.text = State_roomLostNote(state, serverID, roomID)
	lost := State_roomLost(state, serverID, roomID)
	if len(strip.text) == 0 || lost == nil {
		return
	}
	// About those that the text is about: first what has no answer, then what is to be undone.
	count := 0
	for wanted in ([2]RoomLostStatus{.Open, .Undo}) {
		for question in lost.questions {
			if question.status == wanted && RoomLostQuestion_holds(question) {
				if count == 0 {
					strip.place = {serverID, roomID, question}
				}
				count += 1
			}
		}
		if count > 0 {
			break
		}
	}
	stay, undo := lostAnswerWords(strip.place.deeds)
	switch {
	case count > 1:
		append(&strip.buttons, RoomLostButton{.Show, "Show them…"})
	case strip.place.status == .Open:
		append(&strip.buttons, RoomLostButton{.Stay, stay})
		append(&strip.buttons, RoomLostButton{.Undo, undo})
	case strip.place.userID != 0 && .LetIn in strip.place.deeds:
		who := common.nameInText(State_roomLogUserName(state, serverID, strip.place.userID))
		append(&strip.buttons, RoomLostButton{.Stay, fmt.tprintf("Let %s stay", who)})
	case:
		append(&strip.buttons, RoomLostButton{.Stay, stay})
	}
	if State_roomTellIsDue(state, serverID, roomID) {
		members := State_roomMembersToTell(state, serverID, roomID)
		if text := tellMembersText(len(members)); len(text) > 0 {
			append(&strip.buttons, RoomLostButton{.Tell, text})
		}
	}
	return
}

// "Write to the 6 members…", or "" for nobody. Static or temporary.
tellMembersText :: proc(count: int) -> string {
	switch count {
	case 0:
		return ""
	case 1:
		return "Write to the other member…"
	}
	return fmt.tprintf("Write to the %d members…", count)
}

// Does what a button of the strip or of a question says.
State_runRoomLost :: proc(state: ^State, action: RoomLostAction, place: RoomLostPlace) {
	switch action {
	case .None:
	case .Stay, .Undo:
		State_answerRoomLost(
			state,
			place.serverID,
			place.roomID,
			place.deviceKey,
			place.userID,
			action == .Stay,
		)
		State_roomLogsTick(state) // at once
	case .Show:
		State_openLost(state)
	case .Tell:
		State_askTellMembers(state, place.serverID, place.roomID)
	}
}

// More than one direct message can hold is not taken.
TELL_TEXT_MAX_BYTES :: common.CHAT_MESSAGE_MAX_BYTES

// "alice, bob and carol", or how many there are when that would be a list to scroll. Temporary.
State_membersInText :: proc(state: ^State, serverID: int, members: []int) -> string {
	names := make([dynamic]string, 0, len(members), context.temp_allocator)
	for userID in members {
		append(&names, State_roomLogUserName(state, serverID, userID))
	}
	return len(names) == 0 ? "There is nobody left to write to." : namesInShortText(names[:])
}

// common.namesInText, but of a long list only the first ones and how many more there are.
// Temporary.
namesInShortText :: proc(names: []string) -> string {
	NAMED_MAX :: 12
	if len(names) <= NAMED_MAX {
		return common.namesInText(names)
	}
	shown := common.namesInText(names[:NAMED_MAX])
	return fmt.tprintf("%s, and %d more", shown, len(names) - NAMED_MAX)
}
