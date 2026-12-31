package client

import "../common"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"

// View models for registration (protocol 25, #43 G2): the sign-up screen and the Admin
// section's Registration, Invites and Sign-up requests parts. Pure reads of State; strings
// borrow from State or the view allocator, so a view is valid only until State next changes.

// ── Sign-up screen ────────────────────────────────────────────────

SignUpView :: struct {
	visible:        bool,
	serverID:       int,
	phase:          SignUpPhase,
	title:          string,
	// What the server said (or what this phase means), and the name the account will get.
	text:           string,
	nameNote:       string,
	// Required, Submitting, Refused and Ended: the code field, and the reason in approval mode.
	showForm:       bool,
	showReason:     bool,
	codeOptional:   bool,
	submitLabel:    string,
	submitEnabled:  bool,
	// A refusal (the server's) or a local check; drawn in the danger colour.
	error:          string,
	// Pending: Check again. Declined: Start again.
	showCheckAgain: bool,
	showStartAgain: bool,
	// Check again or Start again is connecting.
	reconnecting:   bool,
}

SIGN_UP_PENDING_TEXT ::
	"Your sign-up request is waiting for approval. Someone who approves sign-ups on this " +
	"server has to accept it; you can close HayChat meanwhile. Check again connects and asks " +
	"the server, without sending your code again."
SIGN_UP_ENDED_TEXT :: "The sign-up ended before your account was made"
SIGN_UP_FORM_KEPT_TEXT :: "What you typed is still here: Sign up connects again and sends it"
SIGN_UP_FORM_EMPTY_TEXT :: "Sign up connects again and sends the form"

registrationModeText :: proc(mode: common.RegistrationMode) -> string {
	switch mode {
	case .Open:
		return "Anyone may sign up on this server; an invite code can give you roles or a room."
	case .InviteOnly:
		return common.REGISTRATION_REQUIRED_MESSAGE
	case .InviteApproval:
		return common.REGISTRATION_APPROVAL_REQUIRED_MESSAGE
	}
	return ""
}

registrationModeLabel :: proc(mode: common.RegistrationMode) -> string {
	switch mode {
	case .Open:
		return "Open"
	case .InviteOnly:
		return "Invite only"
	case .InviteApproval:
		return "Invite + approval"
	}
	return "Unknown"
}

REGISTRATION_MODES := [?]common.RegistrationMode{.Open, .InviteOnly, .InviteApproval}

buildSignUpView :: proc(state: ^State, allocator := context.temp_allocator) -> (view: SignUpView) {
	if !State_signUpVisible(state) {
		return
	}
	serverID := state.selected_server_id
	server, ok := State_serverConfig(state, serverID)
	index := State_serverConnectionIndex(state^, serverID)
	if !ok || index < 0 {
		return
	}
	connection := state.serverConnections[index]
	view.visible = true
	view.serverID = serverID
	view.phase = connection.signUp
	view.reconnecting =
		connection.status == .Connecting ||
		connection.status == .Handshaking ||
		connection.status == .Disconnected
	form := &state.signUpForm
	formError := form.serverID == serverID ? form.error : ""
	switch connection.signUp {
	case .None:
		view.visible = false
	case .Required, .Submitting, .Refused, .Ended:
		view.title = fmt.aprintf(
			"Sign up on %s",
			common.nameInText(server.name),
			allocator = allocator,
		)
		view.text = connection.signUpMessage
		if len(view.text) == 0 || connection.signUp == .Refused {
			view.text = registrationModeText(connection.registrationMode)
		}
		// Without a session, but the form is not lost with it (#419).
		detached := connection.signUp == .Ended || connection.signUpWaits
		if detached {
			reason := strings.trim_prefix(
				connection.signUpMessage,
				CLIENT_REGISTRATION_ENDED_MESSAGE,
			)
			reason = strings.trim_prefix(reason, ": ")
			// Another server's screen may have wiped it meanwhile.
			isFilledIn :=
				form.serverID == serverID && (len(form.code) > 0 || len(form.reason) > 0)
			view.text = fmt.aprintf(
				"%s: %s. %s.",
				SIGN_UP_ENDED_TEXT,
				len(reason) > 0 ? reason : CLIENT_REGISTRATION_CLOSED_REASON,
				isFilledIn ? SIGN_UP_FORM_KEPT_TEXT : SIGN_UP_FORM_EMPTY_TEXT,
				allocator = allocator,
			)
		}
		view.showForm = connection.status == .Registering || detached
		view.showReason = connection.registrationMode == .InviteApproval
		view.codeOptional = connection.registrationMode == .Open
		view.submitLabel = connection.signUp == .Submitting ? "Signing up…" : "Sign up"
		view.submitEnabled =
			connection.signUp != .Submitting &&
			(connection.status == .Registering ||
					connection.signUp == .Ended && connection.status == .Failed)
		view.error = formError
		if connection.signUp == .Refused {
			view.error = connection.signUpMessage
		}
		view.nameNote = fmt.aprintf(
			"You will sign up as %s. Change the name in Server settings before signing up if " +
			"you want another one here.",
			common.nameInText(Server_displayName(server^, state.config)),
			allocator = allocator,
		)
		if detached {
			if connection.lastAttemptFailed && connection.failureKind != .RegistrationRequired {
				view.error = describeConnectFailure(
					connection.failureKind,
					connection.detail,
					Server_displayName(server^, state.config),
					"",
					allocator,
				)
			}
		} else if connection.status != .Registering {
			// The session went away under the form (the connection dropped).
			view.showStartAgain = true
			view.error = connection.detail
		}
	case .Pending:
		view.title = strings.clone("Waiting for approval", allocator)
		view.text = SIGN_UP_PENDING_TEXT
		view.showCheckAgain = connection.status != .Registering
	case .Declined:
		view.title = strings.clone("Sign-up declined", allocator)
		view.text = connection.signUpMessage
		if len(view.text) == 0 {
			view.text = common.REGISTRATION_DECLINED_MESSAGE
		}
		view.showStartAgain = true
	}
	// Check again or Start again could not reach the server: say why under the buttons.
	#partial switch connection.signUp {
	case .Pending, .Declined:
		#partial switch connection.failureKind {
		case .RegistrationPending, .RegistrationDeclined, .RegistrationRequired, .None:
		case:
			if connection.lastAttemptFailed && len(connection.detail) > 0 {
				view.error = describeConnectFailure(
					connection.failureKind,
					connection.detail,
					Server_displayName(server^, state.config),
					"",
					allocator,
				)
			}
		}
	}
	return
}

// ── Link confirmation ─────────────────────────────────────────────

LinkConfirmView :: struct {
	visible:      bool,
	title:        string,
	text:         string,
	fingerprint:  string,
	confirmLabel: string,
	// Refused links offer only Close.
	canConfirm:   bool,
}

buildLinkConfirmView :: proc(
	state: ^State,
	allocator := context.temp_allocator,
) -> (
	view: LinkConfirmView,
) {
	pending := &state.pendingLink
	if !pending.open {
		return
	}
	view.visible = true
	if len(pending.error) > 0 {
		view.title = strings.clone("This link cannot be used", allocator)
		view.text = pending.error
		return
	}
	link := pending.link
	address := serverLabel(link.host, link.port, allocator)
	if link.hasKey {
		fingerprint := common.fingerprintToHex(common.fingerprintIdentityPublicKey(link.key))
		view.fingerprint = fmt.aprintf(
			"Server key fingerprint: %s",
			fingerprint,
			allocator = allocator,
		)
		delete(fingerprint)
	}
	view.canConfirm = true
	known := pending.match != .NewServer
	serverName := common.nameInText(pending.serverName)
	switch link.kind {
	case .Join:
		view.title = fmt.aprintf("Join %s?", serverName, allocator = allocator)
		view.confirmLabel = "Join"
		if known {
			view.text = fmt.aprintf(
				"%s (%s) is already in your list. HayChat connects to it.",
				serverName,
				address,
				allocator = allocator,
			)
		} else {
			view.text = fmt.aprintf(
				"HayChat adds %s to your servers and connects to it.",
				address,
				allocator = allocator,
			)
		}
	case .Invite:
		view.title = fmt.aprintf(
			"Sign up on %s with an invite?",
			serverName,
			allocator = allocator,
		)
		view.confirmLabel = "Continue"
		lead := known ? "HayChat connects to" : "HayChat adds"
		view.text = fmt.aprintf(
			"%s %s and fills in the invite code. Nothing is sent until you press Sign up. Open " +
			"links only from people you trust: the code is for this server only.",
			lead,
			address,
			allocator = allocator,
		)
	}
	return
}

// ── Admin section ─────────────────────────────────────────────────

AdminInviteRow :: struct {
	inviteID:  int,
	label:     string, // The note, or "No note"
	detail:    string, // Who made it, uses, expiry, grants (view allocator)
	revoked:   bool,
	canRevoke: bool,
}

AdminRequestRow :: struct {
	requestID:    int,
	label:        string, // The name it asked for
	reason:       string,
	detail:       string, // Code, when (view allocator)
	// Who decided, when, and the reason given (view allocator), "" while pending.
	decision:     string,
	pending:      bool,
	statusLabel:  string,
	decisionOpen: bool,
}

AdminInviteChoice :: struct {
	id:      int,
	label:   string,
	checked: bool,
	enabled: bool,
}

InviteFormView :: struct {
	open:         bool,
	isAdmin:      bool,
	expiry:       []AdminInviteChoice, // id is the index into INVITE_EXPIRY_CHOICES
	uses:         []AdminInviteChoice, // id is the index into INVITE_USES_CHOICES
	roles:        []AdminInviteChoice, // id is the role ID (admins)
	rooms:        []AdminInviteChoice, // id is the room ID (admins)
	skipApproval: bool,
	error:        string,
	pending:      bool,
}

RegistrationAdminView :: struct {
	// Admins: the mode picker.
	showMode:      bool,
	mode:          common.RegistrationMode,
	// CreateInvites holders.
	showInvites:   bool,
	invitesLoaded: bool,
	invites:       []AdminInviteRow,
	form:          InviteFormView,
	// The code shown once (D9), with its link (D19).
	createdCode:   string,
	createdLink:   string,
	createdDetail: string,
	createError:   string,
	// ApproveRegistrations holders.
	showRequests:  bool,
	requestsLoaded: bool,
	requests:      []AdminRequestRow,
	pendingCount:  int,
	// Pending or All (#107); id is 1 for All.
	showDecided:    bool,
	requestChoices: []AdminInviteChoice,
	// Instead of rows, and what the list leaves out, under it (view allocator).
	requestsEmpty:  string,
	requestNotes:   []string,
}

// Under All: what the server's list cannot show. It deletes an approved request with the
// account it became, so its list ends with the approvals nobody has used yet.
REGISTRATION_APPROVED_DROPPED_NOTE ::
	"The server drops an approved request once the account exists. The ones approved while " +
	"HayChat was running stay listed here."

@(private = "file")
inviteDetail :: proc(
	state: ^State,
	serverID: int,
	invite: common.InviteSummary,
	allocator := context.temp_allocator,
) -> string {
	builder := strings.builder_make(allocator)
	creator := invite.createdByNickname
	if invite.createdBy == 0 {
		creator = "an operator"
	} else if len(creator) == 0 {
		creator = fmt.tprintf("User %d", invite.createdBy)
	}
	fmt.sbprintf(&builder, "By %s · ", common.nameInText(creator))
	if invite.maxUses > 0 {
		fmt.sbprintf(&builder, "%d of %d uses", invite.uses, invite.maxUses)
	} else {
		fmt.sbprintf(&builder, "%d uses, no limit", invite.uses)
	}
	if len(invite.expiresAt) > 0 {
		fmt.sbprintf(&builder, " · expires %s", invite.expiresAt)
	} else {
		strings.write_string(&builder, " · never expires")
	}
	if len(invite.roleIds) > 0 {
		names := make([dynamic]string, 0, context.temp_allocator)
		for roleID in invite.roleIds {
			if role := State_findRole(state, serverID, roleID); role != nil {
				append(&names, role.name)
			}
		}
		if len(names) > 0 {
			fmt.sbprintf(&builder, " · roles: %s", common.namesInText(names[:]))
		}
	}
	if invite.restricted {
		roomName := "a deleted room"
		room := State_knownRoom(state, serverID, invite.roomId)
		if room != nil && invite.roomId > 0 {
			roomName = fmt.tprintf("#%s", common.nameInText(room.name))
		}
		fmt.sbprintf(&builder, " · restricted to %s", roomName)
	}
	if invite.skipApproval {
		strings.write_string(&builder, " · skips approval")
	}
	if invite.revoked {
		strings.write_string(&builder, " · revoked")
	}
	return strings.to_string(builder)
}

// Rooms an admin's code may restrict accounts to: unencrypted Member and Admin invite rooms
// (D11; the server refuses others).
@(private = "file")
inviteRoomChoices :: proc(
	state: ^State,
	serverID: int,
	selected: int,
	allocator := context.temp_allocator,
) -> []AdminInviteChoice {
	choices := make([dynamic]AdminInviteChoice, 0, allocator)
	index := State_serverRoomCacheIndex(state^, serverID)
	if index < 0 {
		return choices[:]
	}
	cache := &state.server_room_caches[index]
	add :: proc(
		choices: ^[dynamic]AdminInviteChoice,
		room: common.RoomSummary,
		selected: int,
		allocator: mem.Allocator,
	) {
		if room.encrypted || (room.access != .MemberInvite && room.access != .AdminInvite) {
			return
		}
		for choice in choices {
			if choice.id == room.id {
				return
			}
		}
		append(
			choices,
			AdminInviteChoice {
				id = room.id,
				label = fmt.aprintf("#%s", common.nameInText(room.name), allocator = allocator),
				checked = room.id == selected,
				enabled = true,
			},
		)
	}
	for entry in cache.adminRooms {
		add(&choices, entry.room, selected, allocator)
	}
	for room in cache.rooms {
		add(&choices, room, selected, allocator)
	}
	return choices[:]
}

// "Approved by alice · 2026-12-24 10:05 UTC", with " · Reason: …" when one was given; "" for a
// pending request.
@(private = "file")
registrationDecisionText :: proc(
	state: ^State,
	serverID: int,
	request: common.RegistrationRequestSummary,
	allocator := context.temp_allocator,
) -> string {
	verb := ""
	switch request.status {
	case .None, .Pending:
		return ""
	case .Approved:
		verb = "Approved"
	case .Declined:
		verb = "Declined"
	}
	// Nobody: the server declined it itself, an approved request whose room was gone (#115).
	decider := "the server"
	if request.decidedBy > 0 {
		nickname := ""
		if index := State_serverDirectCacheIndex(state^, serverID); index >= 0 {
			nickname = ServerDirectCache_peerNickname(
				&state.serverDirectCaches[index],
				request.decidedBy,
			)
		}
		decider = userLabel(nickname, request.decidedBy)
		if request.decidedBy == State_selfUserID(state, serverID) {
			decider = "you"
		}
	}
	builder := strings.builder_make(allocator)
	fmt.sbprintf(&builder, "%s by %s", verb, common.nameInText(decider))
	if len(request.decidedAt) > 0 {
		fmt.sbprintf(&builder, " · %s", attachmentRemovalTimeText(request.decidedAt))
	}
	if len(request.decisionReason) > 0 {
		fmt.sbprintf(&builder, " · Reason: %s", request.decisionReason)
	}
	return strings.to_string(builder)
}

// What the list of sign-up requests does not show, one sentence each.
@(private = "file")
registrationRequestNotes :: proc(
	cache: ServerRegistrationCache,
	listedPending: int,
	allocator := context.temp_allocator,
) -> []string {
	notes := make([dynamic]string, 0, 3, allocator)
	// Today's server lists every pending request; the protocol lets it cut them.
	if cache.requestsLoaded && listedPending < cache.pendingCount {
		append(
			&notes,
			fmt.aprintf(
				"Only %d of %d pending requests are listed.",
				listedPending,
				cache.pendingCount,
				allocator = allocator,
			),
		)
	}
	if !cache.showDecided {
		return notes[:]
	}
	if !cache.decidedLoaded {
		append(&notes, "The decided requests have not arrived yet.")
		return notes[:]
	}
	if cache.decidedCut {
		append(
			&notes,
			fmt.aprintf(
				"Only the newest %d decided requests are listed.",
				common.REGISTRATION_REQUESTS_LIST_MAX,
				allocator = allocator,
			),
		)
	}
	append(&notes, REGISTRATION_APPROVED_DROPPED_NOTE)
	return notes[:]
}

buildRegistrationAdminView :: proc(
	state: ^State,
	serverID: int,
	allocator := context.temp_allocator,
) -> (
	view: RegistrationAdminView,
) {
	isAdmin := State_isServerAdmin(state, serverID)
	view.showMode = isAdmin
	view.mode = State_registrationMode(state, serverID)
	view.showInvites = State_hasPermission(state, serverID, .CreateInvites)
	view.showRequests = State_hasPermission(state, serverID, .ApproveRegistrations)
	view.pendingCount = State_pendingRegistrationCount(state, serverID)
	cacheIndex := State_serverRegistrationCacheIndex(state, serverID)
	if cacheIndex < 0 {
		return
	}
	cache := &state.serverRegistrations[cacheIndex]
	selfUserID := State_selfUserID(state, serverID)
	if view.showInvites {
		view.invitesLoaded = cache.invitesLoaded
		rows := make([dynamic]AdminInviteRow, 0, allocator)
		for invite in cache.invites {
			label := invite.note
			if len(label) == 0 {
				label = "No note"
			}
			append(
				&rows,
				AdminInviteRow {
					inviteID = invite.id,
					label = label,
					detail = inviteDetail(state, serverID, invite, allocator),
					revoked = invite.revoked,
					canRevoke = !invite.revoked && (isAdmin || invite.createdBy == selfUserID),
				},
			)
		}
		view.invites = rows[:]
		view.createdCode = cache.created.code
		view.createdLink = cache.created.link
		if len(cache.created.code) > 0 {
			view.createdDetail = inviteDetail(state, serverID, cache.created.invite, allocator)
		}
		view.createError = cache.createError
		form := &state.inviteForm
		if form.open && form.serverID == serverID {
			view.form = InviteFormView {
				open         = true,
				isAdmin      = isAdmin,
				skipApproval = form.skipApproval,
				error        = form.error,
				pending      = cache.createPending,
			}
			expiry := make([]AdminInviteChoice, len(INVITE_EXPIRY_CHOICES), allocator)
			for label, index in INVITE_EXPIRY_LABELS {
				expiry[index] = {
					id      = index,
					label   = label,
					checked = form.expiryIndex == index,
					enabled = inviteExpiryAllowed(index, isAdmin),
				}
			}
			view.form.expiry = expiry
			uses := make([]AdminInviteChoice, len(INVITE_USES_CHOICES), allocator)
			for label, index in INVITE_USES_LABELS {
				uses[index] = {
					id      = index,
					label   = label,
					checked = form.usesIndex == index,
					enabled = true,
				}
			}
			view.form.uses = uses
			if isAdmin {
				roles := make([dynamic]AdminInviteChoice, 0, allocator)
				for role in State_roles(state, serverID) {
					if role.builtin {
						continue
					}
					append(
						&roles,
						AdminInviteChoice {
							id = role.id,
							label = role.name,
							checked = inviteFormHasRole(form^, role.id),
							enabled = true,
						},
					)
				}
				view.form.roles = roles[:]
				view.form.rooms = inviteRoomChoices(state, serverID, form.roomID, allocator)
			}
		}
	}
	if view.showRequests {
		view.requestsLoaded = cache.requestsLoaded
		view.showDecided = cache.showDecided
		choices := make([]AdminInviteChoice, 2, allocator)
		choices[0] = {id = 0, label = "Pending", checked = !cache.showDecided, enabled = true}
		choices[1] = {id = 1, label = "All", checked = cache.showDecided, enabled = true}
		view.requestChoices = choices
		rows := make([dynamic]AdminRequestRow, 0, allocator)
		listedPending := 0
		for request in cache.requests {
			pending := request.status == .Pending
			if pending {
				listedPending += 1
			} else if !cache.showDecided &&
			   !slice.contains(cache.decidedInView[:], request.id) {
				continue
			}
			builder := strings.builder_make(allocator)
			if len(request.inviteNote) > 0 {
				fmt.sbprintf(&builder, "Code: %s · ", request.inviteNote)
			}
			fmt.sbprintf(&builder, "asked %s", attachmentRemovalTimeText(request.createdAt))
			statusLabel := ""
			switch request.status {
			case .None, .Pending:
				statusLabel = "Pending"
			case .Approved:
				statusLabel = "Approved"
			case .Declined:
				statusLabel = "Declined"
			}
			append(
				&rows,
				AdminRequestRow {
					requestID = request.id,
					label = len(request.nickname) > 0 ? request.nickname : "(no name)",
					reason = request.reason,
					detail = strings.to_string(builder),
					decision = registrationDecisionText(state, serverID, request, allocator),
					pending = pending,
					statusLabel = statusLabel,
					decisionOpen = pending && State_decisionFormIsFor(state, serverID, request.id),
				},
			)
		}
		view.requests = rows[:]
		switch {
		case !cache.requestsLoaded:
			view.requestsEmpty = "The request list has not arrived yet."
		case cache.showDecided:
			view.requestsEmpty = "No sign-up requests."
		case:
			view.requestsEmpty = "No pending sign-up requests."
		}
		view.requestNotes = registrationRequestNotes(cache^, listedPending, allocator)
	}
	return
}
