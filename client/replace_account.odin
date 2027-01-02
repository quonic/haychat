package client

import "../common"
import "core:encoding/cbor"
import "core:fmt"
import "core:slice"
import "core:strings"

// Somebody's new account in the place of their old one (protocol 62, #467,
// common/replace_account.odin). Most people who lose a computer make a new account and call the
// admin, who is a friend: "Has a new account…" in the old account's row of Server settings →
// Admin → Members opens a panel (ServerSettingsForm.newAccount, view_replace_account.odin) with
//
// 1. the accounts of the server, newest first, to choose the new one from;
// 2. what would change, which the server works out (ClientAdminReplaceAccount, confirmed false);
// 3. after "Replace account" what was done, and the encrypted rooms, which the server lets nobody
//    into: who can, and "Add" where this admin can.
//
// The request goes through State.adminRequest like every admin action, so a refusal is shown, here
// in the panel. Its answer is ServerAdminReplacedAccount and no ServerAdminActionResult.

REPLACE_ACCOUNT_CHOICES_PAGE_SIZE :: 8

ReplaceAccountForm :: struct {
	oldUserID: int, // Under whose row the panel is open, 0 when it is closed
	// Edited in place by the search box.
	search:    [dynamic]u8,
	page:      int,
	newUserID: int, // The account chosen, 0 while it is not
	// The server's answer about these two, the question's and then the change's.
	answered:  bool,
	answer:    common.ServerAdminReplacedAccountPayload,
	// When the newest accounts were made.
	made:      [dynamic]common.AdminNewAccount,
	// The rooms that "Add" was clicked for, and why the last one failed (owned).
	adding:    [dynamic]int,
	addError:  string,
	// Set when the panel changes what it shows: the view brings all of it on screen.
	scrollTo:  bool,
}

ReplaceAccountForm_deinit :: proc(form: ^ReplaceAccountForm) {
	common.ServerAdminReplacedAccountPayload_deinit(&form.answer)
	common.AdminNewAccounts_deinit(&form.made)
	delete(form.search)
	delete(form.adding)
	delete(form.addError)
	form^ = {}
}

// ── Transport (network worker) ───────────────────────────────────

ClientServerTransport_translateReplacedAccountPacket :: proc(
	transport: ^ClientServerTransport,
	innerPacket: common.Packet,
) -> (
	ClientTransportRuntimeEvent,
	bool,
) {
	#partial switch innerPacket.messageType {
	case .ServerAdminNewAccounts:
		payload: common.ServerAdminNewAccountsPayload
		valid :=
			cbor.unmarshal(innerPacket.payload, &payload) == nil &&
			len(payload.accounts) <= common.ADMIN_NEW_ACCOUNTS_MAX
		for account in payload.accounts {
			valid = valid && account.userId > 0 && len(account.createdAt) <= 64
		}
		if !valid {
			common.AdminNewAccounts_deinit(&payload.accounts)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid new accounts payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .NewAccountsReceived,
				serverID = transport.serverID,
				newAccounts = payload.accounts,
			},
			true
	case .ServerAdminReplacedAccount:
		payload: common.ServerAdminReplacedAccountPayload
		valid :=
			cbor.unmarshal(innerPacket.payload, &payload) == nil &&
			payload.oldUserId > 0 &&
			payload.newUserId > 0 &&
			payload.oldUserId != payload.newUserId &&
			payload.roomsAdded >= 0 &&
			payload.inviteCodes >= 0
		for room in payload.encryptedRooms {
			valid = valid && room.roomId > 0
		}
		if !valid {
			common.ServerAdminReplacedAccountPayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid replaced account payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .ReplacedAccount,
				serverID = transport.serverID,
				replacedAccount = payload,
			},
			true
	}
	return {}, false
}

// ── State (UI thread) ────────────────────────────────────────────

// Asks what would happen (confirmed false) or does it. Answered by ReplacedAccount.
State_sendAdminReplaceAccount :: proc(
	state: ^State,
	serverID, oldUserID, newUserID: int,
	confirmed: bool,
) -> string {
	return State_sendAdminRequest(
		state,
		serverID,
		AdminRequest {
			action = .ReplaceAccount,
			userID = oldUserID,
			newUserID = newUserID,
			flag = confirmed,
		},
	)
}

// Opens the panel under userID's row, in Server settings that are shown already. Admins only, and
// not for the account they use.
State_openReplaceAccount :: proc(state: ^State, serverID, userID: int) -> bool {
	controls, known := buildAdminUserControls(state, serverID, userID)
	if !known || !controls.newAccount.enabled || state.serverSettings.serverID != serverID {
		return false
	}
	State_closeReplaceAccount(state)
	state.serverSettings.newAccount.oldUserID = userID
	state.serverSettings.newAccount.scrollTo = true
	State_clearAdminRequestStatus(state)
	State_noteAdminMemberActed(state, serverID, userID)
	// Without it the list only lacks the days.
	_ = State_requestNewAccounts(state, serverID)
	return true
}

State_closeReplaceAccount :: proc(state: ^State) {
	ReplaceAccountForm_deinit(&state.serverSettings.newAccount)
}

// Back to the list of accounts, as it was.
State_forgetReplaceAccountChoice :: proc(state: ^State) {
	form := &state.serverSettings.newAccount
	form.newUserID = 0
	form.answered = false
	common.ServerAdminReplacedAccountPayload_deinit(&form.answer)
	State_clearAdminRequestStatus(state)
}

// The search box's text changed (it edits form.search in place).
State_replaceAccountSearchChanged :: proc(state: ^State) {
	state.serverSettings.newAccount.page = 0
}

// Chooses userID as the new account, and asks the server what would change.
State_chooseReplaceAccount :: proc(state: ^State, userID: int) -> bool {
	form := &state.serverSettings.newAccount
	if form.oldUserID == 0 || userID <= 0 {
		return false
	}
	State_forgetReplaceAccountChoice(state)
	form.newUserID = userID
	return State_askReplaceAccount(state, false)
}

// "Replace account": after the server said what would change.
State_confirmReplaceAccount :: proc(state: ^State) -> bool {
	form := &state.serverSettings.newAccount
	if !form.answered || form.answer.confirmed || State_replaceAccountIsPending(state) {
		return false
	}
	return State_askReplaceAccount(state, true)
}

@(private = "file")
State_askReplaceAccount :: proc(state: ^State, confirmed: bool) -> bool {
	serverID := state.serverSettings.serverID
	form := &state.serverSettings.newAccount
	errorMessage := State_sendAdminReplaceAccount(
		state,
		serverID,
		form.oldUserID,
		form.newUserID,
		confirmed,
	)
	if len(errorMessage) > 0 {
		State_adminRequestFailed(state, serverID, .ReplaceAccount, form.oldUserID, errorMessage)
	}
	return len(errorMessage) == 0
}

// Whether the server was asked about the open panel's accounts and has not answered.
State_replaceAccountIsPending :: proc(state: ^State) -> bool {
	return state.adminRequest.pending && State_replaceAccountShowsRequest(state)
}

// Whether the last admin request is the open panel's, which then shows what became of it.
State_replaceAccountShowsRequest :: proc(state: ^State) -> bool {
	form, request := &state.serverSettings, &state.adminRequest
	return(
		form.open &&
		form.newAccount.oldUserID > 0 &&
		request.action == .ReplaceAccount &&
		request.serverID == form.serverID &&
		request.userID == form.newAccount.oldUserID \
	)
}

// Lets the new account into an encrypted room that this admin manages, as its Members page does.
State_addReplaceAccountToRoom :: proc(state: ^State, roomID: int) {
	form := &state.serverSettings.newAccount
	if !form.answer.confirmed || slice.contains(form.adding[:], roomID) {
		return
	}
	delete(form.addError)
	form.addError = ""
	serverID := state.serverSettings.serverID
	if errorMessage := State_addRoomMember(state, serverID, roomID, form.newUserID);
	   len(errorMessage) > 0 {
		form.addError = strings.clone(errorMessage)
		return
	}
	append(&form.adding, roomID)
}

// NewAccountsReceived: for the open panel. Takes the accounts.
State_newAccountsReceived :: proc(
	state: ^State,
	serverID: int,
	accounts: ^[dynamic]common.AdminNewAccount,
) {
	defer common.AdminNewAccounts_deinit(accounts)
	form := &state.serverSettings
	if !form.open || form.serverID != serverID || form.newAccount.oldUserID == 0 {
		return
	}
	common.AdminNewAccounts_deinit(&form.newAccount.made)
	form.newAccount.made = accounts^
	accounts^ = nil
}

// ReplacedAccount: the answer to this admin's question or change. Takes it. The one to a change is
// shown by the panel, or in a sentence when it is closed or about others by now.
State_replacedAccount :: proc(
	state: ^State,
	serverID: int,
	answer: ^common.ServerAdminReplacedAccountPayload,
) {
	defer common.ServerAdminReplacedAccountPayload_deinit(answer)
	form := &state.serverSettings
	shown :=
		form.open &&
		form.serverID == serverID &&
		form.newAccount.oldUserID == answer.oldUserId &&
		form.newAccount.newUserID == answer.newUserId
	request := &state.adminRequest
	if request.action == .ReplaceAccount &&
	   request.userID == answer.oldUserId &&
	   request.newUserID == answer.newUserId {
		result := ""
		if answer.confirmed && !shown {
			result = fmt.tprintf(
				"The new account of %s is in place",
				common.nameInText(answer.name),
			)
		}
		State_adminActionResult(
			state,
			serverID,
			.ReplaceAccount,
			answer.oldUserId,
			result,
			failedRoomIDs = answer.failedRoomIds[:],
		)
	}
	if answer.confirmed {
		State_moderationActionApplied(state, serverID)
	}
	if !shown {
		return
	}
	common.ServerAdminReplacedAccountPayload_deinit(&form.newAccount.answer)
	form.newAccount.answer = answer^
	form.newAccount.answered = true
	form.newAccount.scrollTo = true
	answer^ = {}
	if form.newAccount.answer.confirmed {
		for room in form.newAccount.answer.encryptedRooms {
			if room.youCanAdd {
				_ = State_requestRoomLog(state, serverID, room.roomId)
			}
		}
	}
}

// A protocol error on serverID may be the refusal of a click on "Add", which can then be tried
// again.
State_replaceAccountProtocolError :: proc(state: ^State, serverID: int, message: string) {
	form := &state.serverSettings
	if form.serverID != serverID || len(form.newAccount.adding) == 0 {
		return
	}
	clear(&form.newAccount.adding)
	delete(form.newAccount.addError)
	form.newAccount.addError = strings.clone(message)
}

// ── View model ────────────────────────────────────────────────────

REPLACE_ACCOUNT_CARE_TEXT ::
	"Only do this if you have seen or heard that it is them, for example in a call."
REPLACE_ACCOUNT_ROOMS_TEXT ::
	"Still to do: only somebody who is in an encrypted room can let the new account in."
REPLACE_ACCOUNT_WAS_BANNED_TEXT ::
	"The old account was banned before, so HayChat does not know its encrypted rooms any more. " +
	"Ask them which they were in."
REPLACE_ACCOUNT_LOOKING_TEXT :: "Looking at what would change…"

ReplaceAccountStage :: enum u8 {
	Choose,
	Check,
	Done,
}

ReplaceAccountChoice :: struct {
	userID: int,
	label:  string,
	detail: string, // "online now · made 2027-01-02 10:00 UTC", or ""
}

// An encrypted room that is left to do.
ReplaceAccountRoomRow :: struct {
	roomID: int,
	text:   string, // "# vault: alice or bob can add them"
	add:    AdminControl,
}

// The open panel, under the old account's row. Strings are in the view allocator, static or
// borrowed from State.
ReplaceAccountView :: struct {
	stage:     ReplaceAccountStage,
	title:     string,
	// Choose.
	note:      string,
	choices:   []ReplaceAccountChoice,
	pager:     AdminPagerView,
	emptyNote: string,
	// Check and Done: the account, that it is an admin then, or "", and what else changes, a
	// sentence each.
	account:   string,
	adminText: string,
	lines:     []string,
	// Done.
	roomsNote: string,
	rooms:     []ReplaceAccountRoomRow,
	warning:   string, // Encrypted rooms that still list the old account
	// Waiting for the server, or why it refused.
	pending:   bool,
	canConfirm: bool,
	status:    string,
	isError:   bool,
}

// What the panel under userID's row shows; ok is false when it is not open there.
buildReplaceAccountView :: proc(
	state: ^State,
	serverID, userID: int,
	allocator := context.temp_allocator,
) -> (
	view: ReplaceAccountView,
	ok: bool,
) {
	settings := &state.serverSettings
	form := &settings.newAccount
	if !settings.open || settings.serverID != serverID || form.oldUserID != userID {
		return
	}
	old, known := State_directoryUser(state, serverID, form.oldUserID)
	if !known {
		return
	}
	name := common.nameInText(userLabel(old.nickname, old.id, allocator), allocator)
	if form.answered {
		// After the change the old account has another name.
		name = common.nameInText(userLabel(form.answer.name, old.id, allocator), allocator)
	}
	view.title = fmt.aprintf("New account of %s", name, allocator = allocator)
	view.pending = State_replaceAccountIsPending(state)
	if State_replaceAccountShowsRequest(state) && len(state.adminRequest.error) > 0 {
		view.status, view.isError = state.adminRequest.error, true
	}
	if form.newUserID == 0 {
		buildReplaceAccountChoices(state, serverID, old, &view, allocator)
		return view, true
	}

	view.stage = .Check
	user, _ := State_directoryUser(state, serverID, form.newUserID)
	chosen := common.nameInText(userLabel(user.nickname, form.newUserID, allocator), allocator)
	view.account = chosen
	if detail := replaceAccountDetail(state, user, form.newUserID, allocator); len(detail) > 0 {
		view.account = fmt.aprintf("%s · %s", chosen, detail, allocator = allocator)
	}
	if form.answered {
		buildReplaceAccountChanges(state, serverID, user, &view, allocator)
		view.canConfirm = view.stage == .Check && !view.pending
	}
	if len(form.addError) > 0 {
		view.status, view.isError = form.addError, true
	}
	if view.pending {
		view.status = form.answered ? "Waiting for the server…" : REPLACE_ACCOUNT_LOOKING_TEXT
	}
	return view, true
}

// "online now · made 2027-01-02 10:00 UTC", what is known of it.
@(private = "file")
replaceAccountDetail :: proc(
	state: ^State,
	user: common.UserSummary,
	userID: int,
	allocator := context.temp_allocator,
) -> string {
	parts := make([dynamic]string, 0, 2, allocator)
	if user.isOnline {
		append(&parts, "online now")
	}
	for account in state.serverSettings.newAccount.made {
		if account.userId == userID {
			made := attachmentRemovalTimeText(account.createdAt, allocator)
			append(&parts, fmt.aprintf("made %s", made, allocator = allocator))
			break
		}
	}
	return strings.join(parts[:], " · ", allocator)
}

// The accounts that can be somebody's new one: no banned ones, and admins only where the old one
// is an admin too, whose new account an operator may have made an admin already.
@(private = "file")
buildReplaceAccountChoices :: proc(
	state: ^State,
	serverID: int,
	old: common.UserSummary,
	view: ^ReplaceAccountView,
	allocator := context.temp_allocator,
) {
	form := &state.serverSettings.newAccount
	search := strings.trim_space(string(form.search[:]))
	directory: []common.UserSummary
	if index := State_serverDirectCacheIndex(state^, serverID); index >= 0 {
		directory = state.serverDirectCaches[index].users[:]
	}
	found := make([dynamic]^common.UserSummary, 0, len(directory), allocator)
	for &user in directory {
		if user.id == old.id || user.isBanned || (user.isAdmin && !old.isAdmin) {
			continue
		}
		if len(search) > 0 && !containsFolded(userLabel(user.nickname, user.id), search) {
			continue
		}
		append(&found, &user)
	}
	// The server counts accounts up.
	slice.sort_by(found[:], proc(a, b: ^common.UserSummary) -> bool {return a.id > b.id})
	first, last: int
	view.pager, first, last = buildAdminPager(
		form.page,
		len(found),
		REPLACE_ACCOUNT_CHOICES_PAGE_SIZE,
		allocator,
	)
	view.note = "Which one is it? The newest accounts come first."
	if len(found) == 0 {
		view.emptyNote =
			len(search) > 0 \
			? "No account matches." \
			: "There is no other account yet. They have to make one first."
	}
	selfUserID := State_selfUserID(state, serverID)
	view.choices = make([]ReplaceAccountChoice, last - first, allocator)
	for user, index in found[first:last] {
		label := userLabel(user.nickname, user.id, allocator)
		if user.id == selfUserID {
			label = fmt.aprintf("%s (you)", common.nameInText(label), allocator = allocator)
		}
		view.choices[index] = {
			userID = user.id,
			label  = label,
			detail = replaceAccountDetail(state, user^, user.id, allocator),
		}
	}
}

// What the server answered, in sentences: what would change, or what has.
@(private = "file")
buildReplaceAccountChanges :: proc(
	state: ^State,
	serverID: int,
	new: common.UserSummary,
	view: ^ReplaceAccountView,
	allocator := context.temp_allocator,
) {
	form := &state.serverSettings.newAccount
	answer := &form.answer
	done := answer.confirmed
	lines := make([dynamic]string, 0, 8, allocator)
	line :: proc(lines: ^[dynamic]string, format: string, args: ..any) {
		append(lines, fmt.aprintf(format, ..args, allocator = lines.allocator))
	}
	name := common.nameInText(answer.name, allocator)
	oldName := common.nameInText(answer.oldName, allocator)

	if answer.becomesAdmin {
		view.adminText =
			done \
			? "The new account is an admin now." \
			: "The new account will be an admin of this server."
	}
	if done {
		view.stage = .Done
		line(&lines, "Done. The new account is called %s.", name)
	} else if new.nickname != answer.name {
		line(&lines, "It will be called %s.", name)
	}
	if len(answer.roleIds) > 0 {
		names := make([dynamic]string, 0, len(answer.roleIds), allocator)
		for roleID in answer.roleIds {
			if role := State_findRole(state, serverID, roleID); role != nil {
				append(&names, role.name)
			}
		}
		line(
			&lines,
			"It %s the %s %s.",
			done ? "got" : "gets",
			len(answer.roleIds) == 1 ? "role" : "roles",
			common.namesInText(names[:], allocator),
		)
	}
	if answer.roomsAdded > 0 {
		line(
			&lines,
			"It %s into %d %s.",
			done ? "came" : "comes",
			answer.roomsAdded,
			answer.roomsAdded == 1 ? "room" : "rooms",
		)
	}
	if answer.restrictedChanged {
		switch {
		case answer.isRestricted && done:
			line(&lines, "It is restricted, as the old account was.")
		case answer.isRestricted:
			line(&lines, "It will be restricted, as the old account is.")
		case done:
			line(&lines, "It is not restricted any more.")
		case:
			line(&lines, "It will not be restricted any more.")
		}
	}
	if done {
		line(
			&lines,
			"The old account is called %s and is banned. What it wrote is still there.",
			oldName,
		)
	} else {
		line(
			&lines,
			"The old account %s banned and is called %s from then on. What it wrote stays.",
			answer.wasBanned ? "stays" : "will be",
			oldName,
		)
	}
	if answer.wasBanned {
		append(&lines, REPLACE_ACCOUNT_WAS_BANNED_TEXT)
	}
	if answer.inviteCodes > 0 {
		one := answer.inviteCodes == 1
		line(
			&lines,
			"The old account made %d invite %s that still %s. If somebody else had this account, " +
			"revoke %s under Invites.",
			answer.inviteCodes,
			one ? "code" : "codes",
			one ? "works" : "work",
			one ? "it" : "them",
		)
	}
	if !done && len(answer.encryptedRooms) > 0 {
		names := make([]string, len(answer.encryptedRooms), allocator)
		for room, index in answer.encryptedRooms {
			names[index] = room.name
		}
		line(
			&lines,
			"Somebody has to add it to the encrypted %s %s afterwards. You will see who can.",
			len(names) == 1 ? "room" : "rooms",
			common.namesInText(names, allocator),
		)
	}
	view.lines = lines[:]
	if !done {
		return
	}

	if len(answer.encryptedRooms) > 0 {
		view.roomsNote = REPLACE_ACCOUNT_ROOMS_TEXT
	}
	view.rooms = make([]ReplaceAccountRoomRow, len(answer.encryptedRooms), allocator)
	for room, index in answer.encryptedRooms {
		view.rooms[index] = replaceAccountRoomRow(state, serverID, room, form, allocator)
	}
	if len(answer.failedRoomIds) > 0 {
		view.warning = adminBanFailedRoomsStatus(
			state,
			serverID,
			"The old account is out",
			answer.failedRoomIds[:],
			allocator,
		)
	}
}

// Who can let the new account into an encrypted room, and "Add" for this admin. Once it is in,
// that.
@(private = "file")
replaceAccountRoomRow :: proc(
	state: ^State,
	serverID: int,
	room: common.AdminReplacedAccountRoom,
	form: ^ReplaceAccountForm,
	allocator := context.temp_allocator,
) -> (
	row: ReplaceAccountRoomRow,
) {
	row.roomID = room.roomId
	row.add = {label = "Add", hidden = true}
	name := common.nameInText(room.name, allocator)
	log := State_findRoomLog(state, serverID, room.roomId)
	if log != nil &&
	   log.status == .Verified &&
	   common.RoomLogState_isMember(log.state, form.newUserID) {
		row.text = fmt.aprintf("# %s: done", name, allocator = allocator)
		return
	}
	if room.youCanAdd {
		row.text = fmt.aprintf("# %s: you can add them", name, allocator = allocator)
		adding := slice.contains(form.adding[:], room.roomId)
		row.add = {
			label   = adding ? "Adding…" : "Add",
			enabled = !adding,
		}
		return
	}
	if room.membersCanAdd {
		row.text = fmt.aprintf("# %s: everybody in it can add them", name, allocator = allocator)
		return
	}
	if len(room.managerIds) == 0 {
		row.text = fmt.aprintf("# %s: nobody is left who can add them", name, allocator = allocator)
		return
	}
	managers := make([]string, len(room.managerIds), allocator)
	for userID, index in room.managerIds {
		user, _ := State_directoryUser(state, serverID, userID)
		managers[index] = common.nameInText(userLabel(user.nickname, userID, allocator), allocator)
	}
	row.text = fmt.aprintf(
		"# %s: %s can add them",
		name,
		strings.join(managers, " or ", allocator),
		allocator = allocator,
	)
	return
}
