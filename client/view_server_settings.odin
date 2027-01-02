package client

import "../common"
import "core:fmt"
import "core:strings"
import SDL "vendor:sdl3"
import "ui"

// The Server settings screen (server_settings.odin), drawn in the main pane in place of the
// room. A scrolling centred column like the settings screen: Profile and Server share one
// Save button; the Voice section, the key and Remove server (last, below Voice) act at once.
//
// Widget IDs for GUI automation (all take the server ID; the voice ones also the user ID):
// server-settings (the sidebar header's gear), server-settings-name, -label, -short, -host,
// -port, -save, -close, -forget-key, -remove, server-voice-volume, server-voice-mute.
//
// The Admin section (admins and holders of a permission used there, who see only the parts it
// opens, admin_ui.odin), all with the server ID and then the user or room ID:
// admin-members-search (server ID only), admin-members-clear (server ID only),
// admin-members-role (role ID, 0 any), admin-members-state (AdminMemberStateFilter: 0 any, 1
// only banned, 2 not banned), admin-members-previous and admin-members-next (0 above the table,
// 1 below); admin-member-rename, admin-member-role (Make admin / Remove admin),
// admin-member-kick, admin-member-ban (Ban… / Unban); the open confirmation's
// admin-confirm-text, admin-confirm-lock (Rename only), admin-confirm, admin-confirm-cancel;
// admin-room-members, admin-room-permissions (rooms this account may edit), admin-room-edit,
// admin-room-delete, and admin-room-create (server ID only).
//
// Roles (protocol 23, roles.odin; ManageRoles): admin-member-roles (the member's Roles… button,
// server and user ID), admin-member-role-toggle (server, user and role ID),
// admin-member-roles-close (server, user ID); a new account for an old one (protocol 62): see
// view_replace_account.odin; admin-role-new (server ID), and per role
// admin-role-select (its name: picks it for the keyboard), admin-role-up, admin-role-down and
// admin-role-edit (server, role ID); admin-role-list (server ID) has the keyboard once a role
// was picked. In the open role form admin-role-name, admin-role-permission (server, role ID,
// then the ServerPermission value), admin-role-save, admin-role-delete and admin-role-cancel
// (server, role ID; 0 for a new role).
//
// Storage (attachments plan F4; admins), after the Admin section: admin-storage-refresh
// (server ID). Removed files (protocol 29; admins), after Storage: admin-removals-refresh and
// admin-removals-more (server ID). Moderation log (protocol 47; admins), after Removed files:
// admin-moderation-refresh and admin-moderation-more (server ID), in view_moderation.odin.
// Member logs (protocol 35, #196; admins), after the Moderation log: admin-room-logs-check
// (server ID), and per damaged room admin-room-log-truncate,
// then in its confirmation admin-room-log-truncate-confirm and admin-room-log-truncate-cancel
// (server and room ID). Video (#208; admins), after Member logs: admin-video-camera,
// admin-video-screen, admin-video-field (server ID, then the VideoAdminField value),
// admin-video-save and admin-video-revert (server ID), in view_video.odin.

SERVER_SETTINGS_COLUMN_WIDTH :: 520
SERVER_SETTINGS_SHORT_WIDTH :: 96
SERVER_SETTINGS_BUTTON_WIDTH :: 120
SERVER_SETTINGS_MUTE_WIDTH :: 132
SERVER_SETTINGS_VOLUME_TEXT_WIDTH :: 56
// Percent steps of the volume sliders.
SERVER_SETTINGS_VOLUME_STEP :: f32(0.05)

serverSettingsLabel :: proc(ctx: ^ui.Context, column: ^ui.Rect, text: string) {
	ui.label(ctx, ui.cutTop(column, ui.lineHeight(ctx)), text, ctx.theme.fgMuted, .Bold)
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
}

serverSettingsHeading :: proc(ctx: ^ui.Context, column: ^ui.Rect, text: string) {
	ui.label(ctx, ui.cutTop(column, ui.lineHeight(ctx, .Bold) * 1.4), text, ctx.theme.fg, .Bold)
	ui.divider(ctx, ui.cutTop(column, max(1, ui.dp(ctx, 1))))
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP * 2))
}

serverSettingsWrapped :: proc(
	ctx: ^ui.Context,
	column: ^ui.Rect,
	text: string,
	color: ui.Color,
	kind := ui.TextKind.Sentence,
) {
	if len(text) == 0 {
		return
	}
	height := ui.wrappedTextHeight(ctx, text, column.w, kind = kind)
	ui.wrappedLabel(ctx, ui.cutTop(column, height), text, color, kind = kind)
}

// A single-line field in r. Returns true when Enter was pressed in it.
serverSettingsField :: proc(
	ctx: ^ui.Context,
	r: ui.Rect,
	id: ui.ID,
	buffer: ^[dynamic]u8,
	placeholder: string,
	maxBytes: int,
) -> bool {
	return serverSettingsInput(ctx, r, id, buffer, placeholder, maxBytes).submitted
}

// serverSettingsField, for a caller that also needs to know about each change.
serverSettingsInput :: proc(
	ctx: ^ui.Context,
	r: ui.Rect,
	id: ui.ID,
	buffer: ^[dynamic]u8,
	placeholder: string,
	maxBytes: int,
) -> ui.TextInputResult {
	result := ui.textInput(ctx, id, r, buffer, placeholder, maxBytes)
	// One line; Shift+Enter would otherwise insert a newline.
	for index := len(buffer) - 1; index >= 0; index -= 1 {
		if buffer[index] == '\n' || buffer[index] == '\r' {
			ordered_remove(buffer, index)
		}
	}
	return result
}

ServerSettingsButtonStyle :: enum u8 {
	Primary,
	Plain,
	Inactive, // like Plain, for a button that does nothing yet
	Danger,
	DangerArmed,
}

serverSettingsButton :: proc(
	ctx: ^ui.Context,
	row: ^ui.Rect,
	id: ui.ID,
	text: string,
	style: ServerSettingsButtonStyle,
	disabledReason := "",
) -> bool {
	width := max(
		ui.dp(ctx, SERVER_SETTINGS_BUTTON_WIDTH),
		ui.textSize(ui.textGet(ctx, 0, .Bold, text)).x + ui.dp(ctx, ctx.theme.padding * 4),
	)
	rect := ui.cutLeft(row, width)
	_ = ui.cutLeft(row, ui.dp(ctx, PANEL_PADDING))
	if len(disabledReason) > 0 {
		ui.fillRoundedRect(ctx, rect, ui.dp(ctx, ctx.theme.cornerRadius), ctx.theme.surface)
		ui.label(ctx, rect, text, ctx.theme.fgMuted, align = .Center)
		ui.tooltip(ctx, id, rect, disabledReason)
		return false
	}
	options := ui.ButtonOptions {
		align = .Center,
	}
	switch style {
	case .Primary:
		options.font = .Bold
		options.color = ctx.theme.onPrimary
		options.background = ctx.theme.primary
	case .Plain:
		options.background = ctx.theme.hover
	case .Inactive:
		options.color = ctx.theme.fgMuted
		options.background = ctx.theme.hover
	case .Danger:
		options.color = ctx.theme.danger
		options.background = ctx.theme.hover
	case .DangerArmed:
		options.font = .Bold
		options.color = ctx.theme.onPrimary
		options.background = ctx.theme.danger
	}
	return ui.button(ctx, id, rect, text, options)
}

// What the Voice section asks for this frame.
@(private = "file")
ServerVoiceRowAction :: struct {
	userID:      int,
	setVolume:   bool,
	volume:      f32,
	persist:     bool,
	toggleMute:  bool,
	muted:       bool,
}

viewServerSettings :: proc(
	state: ^State,
	ctx: ^ui.Context,
	r: ui.Rect,
	banner: ^ConnectionBanner,
) {
	view := buildServerSettingsView(state)
	if !view.visible {
		return
	}
	form := &state.serverSettings
	serverID := view.serverID
	area := r
	closeID := ui.idOf("server-settings-close", serverID)
	closeClicked := viewHeader(ctx, &area, view.title, "", "Close", closeID)
	viewConnectionBanner(state, ctx, &area, banner)

	padding := ui.dp(ctx, 24)
	width := min(area.w - padding * 2, ui.dp(ctx, SERVER_SETTINGS_COLUMN_WIDTH))
	scrollID := ui.idOf("server-settings-scroll", serverID)
	if form.scrollToTop {
		ui.scrollState(ctx, scrollID)^ = {}
		form.scrollToTop = false
	}
	offset := ui.scrollBegin(ctx, scrollID, area, form.contentH)
	column := ui.Rect {
		area.x + (area.w - width) / 2,
		area.y + padding - offset,
		width,
		max(f32(1e6), area.h),
	}
	top := column.y
	sectionGap := ui.dp(ctx, SETTINGS_SECTION_GAP)
	gap := ui.dp(ctx, PANEL_PADDING)
	rowH := ui.dp(ctx, ROW_HEIGHT)
	submitted := false
	useNameClicked := false

	// ── Profile ──
	serverSettingsHeading(ctx, &column, "Profile")
	if view.nameLocked {
		// An admin renamed this account and locked the name (D3): the server keeps it
		// whatever name this client signs in with, so there is nothing to edit here.
		serverSettingsLabel(ctx, &column, "Name on this server")
		lockedRect := ui.cutTop(&column, ui.lineHeight(ctx, .Bold))
		ui.label(ctx, lockedRect, view.lockedName, ctx.theme.fg, .Bold)
		_ = ui.cutTop(&column, ui.dp(ctx, SETTINGS_LABEL_GAP))
		serverSettingsWrapped(ctx, &column, SERVER_SETTINGS_LOCKED_NAME_NOTE, ctx.theme.fgMuted)
	} else {
		serverSettingsLabel(ctx, &column, "Display name on this server")
		nameID := ui.idOf("server-settings-name", serverID)
		nameRect := ui.cutTop(
			&column,
			ui.textInputHeight(ctx, nameID, form.displayName[:], width),
		)
		namePlaceholder := fmt.tprintf(
			"Your name everywhere else: %s",
			common.nameInText(view.globalName),
		)
		if serverSettingsField(
			ctx,
			nameRect,
			nameID,
			&form.displayName,
			namePlaceholder,
			DISPLAY_NAME_MAX_BYTES,
		) {
			submitted = true
		}
		_ = ui.cutTop(&column, ui.dp(ctx, SETTINGS_LABEL_GAP))
		serverSettingsWrapped(
			ctx,
			&column,
			"Leave it empty to use your name from Settings. Changing it renames you on this " +
			"server only and reconnects to it.",
			ctx.theme.fgMuted,
		)
		if len(view.otherNameNote) > 0 {
			_ = ui.cutTop(&column, ui.dp(ctx, SETTINGS_LABEL_GAP * 2))
			serverSettingsWrapped(ctx, &column, view.otherNameNote, ctx.theme.fg)
			_ = ui.cutTop(&column, ui.dp(ctx, SETTINGS_LABEL_GAP))
			nameRow := ui.cutTop(&column, ui.dp(ctx, ROW_HEIGHT + 4))
			useNameID := ui.idOf("server-settings-use-name", serverID)
			useNameClicked = serverSettingsButton(
				ctx,
				&nameRow,
				useNameID,
				view.useNameLabel,
				.Plain,
			)
		}
	}
	_ = ui.cutTop(&column, sectionGap)

	// ── Server ──
	serverSettingsHeading(ctx, &column, "Server")
	{
		labels := ui.cutTop(&column, ui.lineHeight(ctx))
		shortW := ui.dp(ctx, SERVER_SETTINGS_SHORT_WIDTH)
		shortLabelRect := ui.cutRight(&labels, shortW)
		_ = ui.cutRight(&labels, gap)
		ui.label(ctx, labels, "Label", ctx.theme.fgMuted, .Bold)
		ui.label(ctx, shortLabelRect, "Short label", ctx.theme.fgMuted, .Bold)
		_ = ui.cutTop(&column, ui.dp(ctx, SETTINGS_LABEL_GAP))
		labelID := ui.idOf("server-settings-label", serverID)
		shortID := ui.idOf("server-settings-short", serverID)
		fieldH := ui.textInputHeight(ctx, labelID, form.label[:], width - shortW - gap)
		fields := ui.cutTop(&column, fieldH)
		shortRect := ui.cutRight(&fields, shortW)
		_ = ui.cutRight(&fields, gap)
		if serverSettingsField(
			ctx,
			fields,
			labelID,
			&form.label,
			"The server's address",
			SERVER_LABEL_MAX_BYTES,
		) {
			submitted = true
		}
		if serverSettingsField(
			ctx,
			shortRect,
			shortID,
			&form.shortLabel,
			"Auto",
			SERVER_SHORT_LABEL_MAX_BYTES,
		) {
			submitted = true
		}
		_ = ui.cutTop(&column, ui.dp(ctx, SETTINGS_LABEL_GAP))
		serverSettingsWrapped(
			ctx,
			&column,
			"The label names the server in headers; the short label (up to 3 characters) is " +
			"its rail button. Empty fields are filled in from the address.",
			ctx.theme.fgMuted,
		)
		_ = ui.cutTop(&column, sectionGap)
	}
	{
		serverSettingsLabel(ctx, &column, "Address")
		hostID := ui.idOf("server-settings-host", serverID)
		portID := ui.idOf("server-settings-port", serverID)
		portW := ui.dp(ctx, SETTINGS_PORT_WIDTH)
		fieldH := ui.textInputHeight(ctx, hostID, form.host[:], width - portW - gap)
		fields := ui.cutTop(&column, fieldH)
		portRect := ui.cutRight(&fields, portW)
		_ = ui.cutRight(&fields, gap)
		if serverSettingsField(
			ctx,
			fields,
			hostID,
			&form.host,
			"Host name or IP address",
			SERVER_HOST_MAX_BYTES,
		) {
			submitted = true
		}
		if serverSettingsField(ctx, portRect, portID, &form.port, "Port", SERVER_PORT_MAX_BYTES) {
			submitted = true
		}
		_ = ui.cutTop(&column, ui.dp(ctx, SETTINGS_LABEL_GAP))
		serverSettingsWrapped(
			ctx,
			&column,
			"A new address is a new server to HayChat: it reconnects, and the key is pinned " +
			"again on the first connection.",
			ctx.theme.fgMuted,
		)
	}
	if len(view.error) > 0 {
		_ = ui.cutTop(&column, ui.dp(ctx, PANEL_PADDING))
		serverSettingsWrapped(ctx, &column, view.error, ctx.theme.danger)
	} else if len(view.notice) > 0 {
		_ = ui.cutTop(&column, ui.dp(ctx, PANEL_PADDING))
		serverSettingsWrapped(ctx, &column, view.notice, ctx.theme.success)
	}
	_ = ui.cutTop(&column, sectionGap)
	saveRow := ui.cutTop(&column, ui.dp(ctx, ROW_HEIGHT + 4))
	saveID := ui.idOf("server-settings-save", serverID)
	if serverSettingsButton(ctx, &saveRow, saveID, "Save", .Primary) {
		submitted = true
	}
	_ = ui.cutTop(&column, sectionGap)


	// ── Voice ──
	serverSettingsHeading(ctx, &column, "Voice")
	serverSettingsWrapped(ctx, &column, view.voiceNote, ctx.theme.fgMuted)
	_ = ui.cutTop(&column, ui.dp(ctx, SETTINGS_LABEL_GAP * 2))
	voiceAction: ServerVoiceRowAction
	for row in view.voiceUsers {
		line := ui.cutTop(&column, rowH)
		muteW := ui.dp(ctx, SERVER_SETTINGS_MUTE_WIDTH)
		muteRect := ui.cutRight(&line, muteW)
		_ = ui.cutRight(&line, gap)
		valueRect := ui.cutRight(&line, ui.dp(ctx, SERVER_SETTINGS_VOLUME_TEXT_WIDTH))
		_ = ui.cutRight(&line, gap)
		nameW := min(line.w * 0.4, ui.dp(ctx, 160))
		nameRect := ui.cutLeft(&line, nameW)
		_ = ui.cutLeft(&line, gap)
		{
			ui.pushClip(ctx, nameRect)
			defer ui.popClip(ctx)
			nameText := row.label
			if row.inVoice {
				nameText = fmt.tprintf("%s %s", VOICE_SPEAKER_ICON, common.nameInText(row.label))
			}
			nameColor := row.isOnline || row.inVoice ? ctx.theme.fg : ctx.theme.fgMuted
			ui.label(ctx, nameRect, nameText, nameColor)
		}
		trackH := ui.dp(ctx, VOICE_SLIDER_HEIGHT)
		track := ui.Rect{line.x, line.y + (line.h - trackH) / 2, line.w, trackH}
		slider := ui.slider(
			ctx,
			ui.idOf("server-voice-volume", serverID, row.userID),
			track,
			row.volume,
			0,
			SERVER_USER_VOICE_VOLUME_MAX,
			SERVER_SETTINGS_VOLUME_STEP,
		)
		percent := int(slider.value * 100 + 0.5)
		valueColor := row.muted ? ctx.theme.fgMuted : ctx.theme.fg
		ui.label(ctx, valueRect, fmt.tprintf("%d %%", percent), valueColor, align = .Center)
		muteOptions := ui.ButtonOptions {
			align      = .Center,
			selected   = row.muted,
			color      = row.muted ? ctx.theme.danger : ctx.theme.fgMuted,
			background = ctx.theme.hover,
		}
		muteText := row.muted ? "Muted for me" : "Mute for me"
		muteID := ui.idOf("server-voice-mute", serverID, row.userID)
		if ui.button(ctx, muteID, muteRect, muteText, muteOptions) {
			voiceAction = {userID = row.userID, toggleMute = true, muted = !row.muted}
		}
		if slider.changed || slider.released {
			voiceAction = {
				userID    = row.userID,
				setVolume = true,
				volume    = slider.value,
				// Saved once, when the slider is let go, not on every frame of a drag.
				persist   = slider.released,
			}
		}
		_ = ui.cutTop(&column, ui.dp(ctx, ROW_SPACING * 2))
	}

	_ = ui.cutTop(&column, sectionGap)

	// ── Sign-up (protocol 25): acts at once; after Voice, which keeps its place ──
	inviteCodeClicked := false
	{
		serverSettingsLabel(ctx, &column, "Signing up")
		inviteCodeClicked = adminCheckbox(
			ctx,
			&column,
			ui.idOf("server-settings-invite-code", serverID),
			"Use an invite code",
			view.useInviteCode,
			true,
		)
		_ = ui.cutTop(&column, ui.dp(ctx, SETTINGS_LABEL_GAP))
		serverSettingsWrapped(
			ctx,
			&column,
			"On a server where anyone may sign up, ask for the sign-up screen instead, to " +
			"enter a code that gives you roles or a room. It changes nothing once you have an " +
			"account here.",
			ctx.theme.fgMuted,
		)
		_ = ui.cutTop(&column, sectionGap)
	}

	// ── Admin (admins, and holders of a permission used there) ──
	adminAction: AdminSectionAction
	storageRefresh := false
	removalsAction := AttachmentRemovalsAction.None
	moderationAction: ModerationLogAction
	roomLogAction: RoomLogRepairAction
	videoAdminAction := VideoAdminAction.None
	if view.admin.visible {
		adminAction = viewAdminSection(state, ctx, &column, view.admin, serverID, area, scrollID)
		_ = ui.cutTop(&column, sectionGap)
		// Admin → Storage (attachments plan F4, D22) and what follows: admins only.
		if view.admin.isAdmin {
			storageRefresh = viewAdminStorage(state, ctx, &column, serverID)
			_ = ui.cutTop(&column, sectionGap)
			// Removed files (protocol 29, #138): the removal log, next to Storage.
			removalsAction = viewAttachmentRemovals(state, ctx, &column, serverID)
			_ = ui.cutTop(&column, sectionGap)
			// Moderation log (protocol 47, #113): who did what to accounts and roles.
			moderationAction = viewModerationLog(state, ctx, &column, serverID)
			_ = ui.cutTop(&column, sectionGap)
			// Member logs (protocol 35, #196): damaged encrypted rooms and their repair.
			roomLogAction = viewRoomLogRepair(state, ctx, &column, serverID)
			_ = ui.cutTop(&column, sectionGap)
			// Video (#208, design 4.1): the switches and limits of camera and screen sharing.
			videoAdminAction = viewAdminVideo(state, ctx, &column, serverID)
			_ = ui.cutTop(&column, sectionGap)
		}
	}

	// ── Key and removal, last: rarely needed and not undone by Close ──
	serverSettingsLabel(ctx, &column, "Server key")
	fingerprintText := "No key pinned yet. The next connection pins the key the server presents."
	if view.hasPinnedKey {
		fingerprintText = fmt.tprintf(
			"Fingerprint: %s",
			len(view.fingerprint) > 0 ? view.fingerprint : "unknown",
		)
	}
	serverSettingsWrapped(ctx, &column, fingerprintText, ctx.theme.fg)
	forgetClicked := false
	if view.hasPinnedKey {
		_ = ui.cutTop(&column, ui.dp(ctx, SETTINGS_LABEL_GAP))
		serverSettingsWrapped(
			ctx,
			&column,
			"Forget the key only when the server was reinstalled on purpose. A key that " +
			"changed unexpectedly can mean someone is impersonating the server.",
			ctx.theme.fgMuted,
		)
		_ = ui.cutTop(&column, ui.dp(ctx, SETTINGS_LABEL_GAP))
		keyRow := ui.cutTop(&column, ui.dp(ctx, ROW_HEIGHT + 4))
		forgetClicked = serverSettingsButton(
			ctx,
			&keyRow,
			ui.idOf("server-settings-forget-key", serverID),
			view.forgetKeyLabel,
			form.confirmForgetKey ? .DangerArmed : .Danger,
		)
	}
	_ = ui.cutTop(&column, sectionGap)
	serverSettingsLabel(ctx, &column, "Remove")
	removeText := "Removes the server from this device. Your account stays on the server."
	if State_messageCacheGoesWithServer(state, serverID) {
		size := State_messageCacheRemovalSize(state, serverID)
		removeText = fmt.tprintf(
			"%s The messages kept on this device%s are deleted.",
			removeText,
			len(size) > 0 ? fmt.tprintf(" (%s)", size) : "",
		)
	}
	serverSettingsWrapped(ctx, &column, removeText, ctx.theme.fgMuted)
	_ = ui.cutTop(&column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	removeRow := ui.cutTop(&column, ui.dp(ctx, ROW_HEIGHT + 4))
	removeClicked := serverSettingsButton(
		ctx,
		&removeRow,
		ui.idOf("server-settings-remove", serverID),
		view.removeLabel,
		form.confirmRemove ? .DangerArmed : .Danger,
	)
	_ = ui.cutTop(&column, sectionGap)

	contentH := column.y + sectionGap - top
	ui.scrollEnd(ctx, scrollID, area)
	if contentH != form.contentH {
		form.contentH = contentH
		ui.requestFrame(ctx)
	}

	// Actions run last: they can replace the config strings and the lists drawn above.
	switch {
	case voiceAction.setVolume:
		State_setUserVoiceVolume(
			state,
			serverID,
			voiceAction.userID,
			voiceAction.volume,
			voiceAction.persist,
		)
	case voiceAction.toggleMute:
		State_setUserVoiceMuted(state, serverID, voiceAction.userID, voiceAction.muted)
	}
	if inviteCodeClicked {
		State_setUseInviteCode(state, serverID, !view.useInviteCode)
	}
	if storageRefresh {
		if errorMessage := State_requestAttachmentUsage(state, serverID); len(errorMessage) > 0 {
			delete(state.serverSettings.error)
			state.serverSettings.error = strings.clone(errorMessage)
		}
	}
	removalsError := ""
	switch removalsAction {
	case .None:
	case .Refresh:
		removalsError = State_requestAttachmentRemovals(state, serverID)
	case .LoadMore:
		removalsError = State_requestMoreAttachmentRemovals(state, serverID)
	}
	if len(removalsError) > 0 {
		delete(state.serverSettings.error)
		state.serverSettings.error = strings.clone(removalsError)
	}
	if moderationError := runModerationLogAction(state, serverID, moderationAction);
	   len(moderationError) > 0 {
		delete(state.serverSettings.error)
		state.serverSettings.error = strings.clone(moderationError)
	}
	if roomLogError := runRoomLogRepairAction(state, serverID, roomLogAction);
	   len(roomLogError) > 0 {
		delete(state.serverSettings.error)
		state.serverSettings.error = strings.clone(roomLogError)
	}
	runVideoAdminAction(state, videoAdminAction)
	if reportsError := runMessageReportsAction(state, ctx, serverID, adminAction.reports);
	   len(reportsError) > 0 {
		delete(state.serverSettings.error)
		state.serverSettings.error = strings.clone(reportsError)
	}
	if adminAction.registration.kind != .None {
		runRegistrationAdminAction(
			state,
			serverID,
			adminAction.registration,
			view.admin.registration,
		)
	}
	runReplaceAccountAction(state, serverID, adminAction.newAccount)
	switch adminAction.kind {
	case .None:
	case .Unrestrict:
		State_noteAdminMemberActed(state, serverID, adminAction.userID)
		State_setRestricted(state, serverID, adminAction.userID, false)
	case .OpenConfirm:
		State_openAdminConfirm(state, serverID, adminAction.confirmKind, adminAction.userID)
	case .CancelConfirm:
		State_cancelAdminConfirm(state)
	case .SubmitConfirm:
		State_submitAdminConfirm(state)
	case .ToggleLock:
		State_toggleAdminConfirmLock(state)
	case .SetRole:
		State_adminSetRole(state, serverID, adminAction.userID, adminAction.grant)
	case .Unban:
		State_adminUnban(state, serverID, adminAction.userID)
	case .EditRoom:
		State_openRoomEditor(state, adminAction.roomID)
		return
	case .DeleteRoom:
		State_openRoomEditorForDelete(state, adminAction.roomID)
		return
	case .CreateRoom:
		State_openRoomCreator(state)
		return
	case .RoomMembers:
		State_openRoomMembers(state, serverID, adminAction.roomID)
		return
	case .RoomPermissions:
		State_openRoomPermissions(state, serverID, adminAction.roomID)
		return
	case .FilterRole:
		State_setAdminMemberRoleFilter(state, adminAction.roleID)
	case .FilterState:
		State_setAdminMemberStateFilter(state, adminAction.memberState)
	case .ClearFilter:
		State_clearAdminMemberFilter(state)
	case .MemberPage:
		State_setAdminMemberPage(state, adminAction.page)
	case .OpenMemberRoles:
		if state.serverSettings.memberRolesUserID == adminAction.userID {
			State_closeMemberRoles(state)
		} else {
			State_openMemberRoles(state, serverID, adminAction.userID)
		}
	case .CloseMemberRoles:
		State_closeMemberRoles(state)
	case .ToggleMemberRole:
		State_toggleMemberRole(state, serverID, adminAction.userID, adminAction.roleID)
	case .OpenRoleEditor:
		State_openRoleEditor(state, serverID, adminAction.roleID)
	case .MoveRoleUp, .MoveRoleDown:
		State_moveRole(state, serverID, adminAction.roleID, adminAction.kind == .MoveRoleUp)
	case .CloseRoleEditor:
		State_closeRoleEditor(state)
	case .SubmitRoleEditor:
		State_submitRoleEditor(state)
	case .DeleteRole:
		State_deleteRoleEditorRole(state)
	case .ToggleRolePermission:
		State_toggleRoleEditorPermission(state, adminAction.permission)
	}
	switch {
	case closeClicked:
		State_closeServerSettings(state)
	case removeClicked:
		State_serverSettingsRemoveServer(state)
	case useNameClicked:
		State_serverSettingsUseName(state)
	case forgetClicked:
		State_serverSettingsForgetKey(state)
	case submitted:
		State_applyServerSettings(state)
	}
}

SERVER_SETTINGS_LOCKED_NAME_NOTE ::
	"Set by this server. It stays this way whatever name you choose in Settings."

// What the Admin section asks for this frame; viewServerSettings runs it after drawing.
@(private = "file")
AdminSectionActionKind :: enum u8 {
	None,
	OpenConfirm,
	CancelConfirm,
	SubmitConfirm,
	ToggleLock,
	SetRole,
	Unban,
	EditRoom,
	DeleteRoom,
	CreateRoom,
	RoomMembers,
	RoomPermissions,
	// The Members table's filter and pages (#70, admin_members.odin).
	FilterRole,
	FilterState,
	ClearFilter,
	MemberPage,
	// Protocol 23 (roles.odin).
	OpenMemberRoles,
	CloseMemberRoles,
	ToggleMemberRole,
	OpenRoleEditor,
	// Protocol 47.
	MoveRoleUp,
	MoveRoleDown,
	CloseRoleEditor,
	SubmitRoleEditor,
	DeleteRole,
	ToggleRolePermission,
	// Protocol 25 (view_registration.odin).
	Unrestrict,
}

@(private = "file")
AdminSectionAction :: struct {
	registration: RegistrationAdminAction,
	reports:      MessageReportsAction,
	newAccount:   ReplaceAccountAction,
	kind:        AdminSectionActionKind,
	confirmKind: AdminConfirmKind,
	userID:      int,
	roomID:      int,
	grant:       bool,
	roleID:      int,
	permission:  common.ServerPermission,
	memberState: AdminMemberStateFilter,
	page:        int,
}

// A small button laid out from the left of row. A disabled control is drawn muted, never
// clicks, and says why in its tooltip; a hidden one takes no room.
adminButton :: proc(
	ctx: ^ui.Context,
	row: ^ui.Rect,
	id: ui.ID,
	control: AdminControl,
	danger := false,
) -> bool {
	if control.hidden {
		return false
	}
	width := ui.textSize(ui.textGet(ctx, 0, .Regular, control.label)).x
	width += ui.dp(ctx, ctx.theme.padding * 3)
	rect := ui.cutLeft(row, width)
	_ = ui.cutLeft(row, ui.dp(ctx, PANEL_PADDING / 2))
	if !control.enabled {
		ui.fillRoundedRect(ctx, rect, ui.dp(ctx, ctx.theme.cornerRadius), ctx.theme.surface)
		ui.label(ctx, rect, control.label, ctx.theme.fgMuted, align = .Center)
		if len(control.reason) > 0 {
			ui.tooltip(ctx, id, rect, control.reason)
		}
		return false
	}
	options := ui.ButtonOptions {
		align      = .Center,
		color      = danger ? ctx.theme.danger : ctx.theme.fg,
		background = ctx.theme.hover,
	}
	return ui.button(ctx, id, rect, control.label, options)
}

// A small pill after a member's name ("Admin", "Banned"), laid out from the left of row.
adminBadge :: proc(ctx: ^ui.Context, row: ^ui.Rect, text: string, color: ui.Color) {
	badgeH := ui.dp(ctx, 18)
	badgeW := ui.textSize(ui.textGet(ctx, 0, .Bold, text)).x + ui.dp(ctx, 12)
	slot := ui.cutLeft(row, badgeW)
	_ = ui.cutLeft(row, ui.dp(ctx, 6))
	badge := ui.Rect{slot.x, slot.y + (slot.h - badgeH) / 2, badgeW, badgeH}
	ui.fillRoundedRect(ctx, badge, badgeH / 2, color)
	ui.label(ctx, badge, text, ctx.theme.onPrimary, .Bold, .Center)
}

// Draws the Admin section into column and returns what was clicked. scrollID and area are the
// screen's scroll area, which it scrolls to an open confirmation that a menu asked for.
@(private = "file")
viewAdminSection :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
	view: AdminSectionView,
	serverID: int,
	area: ui.Rect,
	scrollID: ui.ID,
) -> (
	action: AdminSectionAction,
) {
	form := &state.serverSettings
	gap := ui.dp(ctx, PANEL_PADDING)
	rowH := ui.dp(ctx, ROW_HEIGHT)
	serverSettingsHeading(ctx, column, "Admin")
	// The approver badge (D18): a count, no pop-up.
	if view.pendingCount > 0 {
		line := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT))
		adminBadge(ctx, &line, pendingBadgeText(view.pendingCount), ctx.theme.danger)
		ui.label(ctx, line, "Sign-up requests are waiting below.", ctx.theme.fgMuted)
	}
	// #267: drawn at every count, so a report that comes in moves no control under the pointer.
	if view.reportsLine {
		line := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT))
		text := "No reports are waiting."
		if view.openReports > 0 {
			adminBadge(
				ctx,
				&line,
				messageReportsBadgeText(view.openReports),
				ctx.theme.danger,
			)
			text = "Reported messages are waiting below."
		}
		ui.label(ctx, line, text, ctx.theme.fgMuted)
	}
	serverSettingsWrapped(ctx, column, view.note, ctx.theme.fgMuted)
	statusOnRow := view.statusOnRoles
	for member in view.members {
		statusOnRow ||= member.userID == view.statusUserID
	}
	if !statusOnRow {
		viewAdminStatus(ctx, column, view)
	}
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP * 2))

	if view.showMembers {
		serverSettingsLabel(ctx, column, "Members")
		filterAction := viewAdminMembersFilter(
			state,
			ctx,
			column,
			view.membersView,
			serverID,
			area,
			scrollID,
		)
		if filterAction.kind != .None {
			action = filterAction
		}
	}
	for member in view.members {
		rowTop := column.y
		// Line 1: online dot, name, badges.
		{
			line := ui.cutTop(column, rowH)
			dotSize := ui.dp(ctx, 8)
			if clicked := viewReplaceAccountButton(ctx, &line, member, serverID);
			   clicked.kind != .None {
				action = {newAccount = clicked}
			}
			dot := ui.Rect{line.x, line.y + (line.h - dotSize) / 2, dotSize, dotSize}
			dotColor := member.isOnline ? ctx.theme.success : ctx.theme.border
			ui.fillRoundedRect(ctx, dot, dotSize / 2, dotColor)
			_ = ui.cutLeft(&line, dotSize + gap)
			badgesW: f32 = 0
			if member.isAdmin {
				badgesW += ui.textSize(ui.textGet(ctx, 0, .Bold, "Admin")).x + ui.dp(ctx, 18)
			}
			if member.isBanned {
				badgesW += ui.textSize(ui.textGet(ctx, 0, .Bold, "Banned")).x + ui.dp(ctx, 18)
			}
			if member.isRestricted {
				badgesW += ui.textSize(ui.textGet(ctx, 0, .Bold, "Restricted")).x + ui.dp(ctx, 18)
			}
			nameW := min(ui.textSize(ui.textGet(ctx, 0, .Bold, member.label)).x, line.w - badgesW)
			nameRect := ui.cutLeft(&line, max(0, nameW))
			_ = ui.cutLeft(&line, gap)
			{
				ui.pushClip(ctx, nameRect)
				defer ui.popClip(ctx)
				nameColor := member.isOnline ? ctx.theme.fg : ctx.theme.fgMuted
				ui.label(ctx, nameRect, member.label, nameColor, .Bold)
			}
			if member.isAdmin {
				adminBadge(ctx, &line, "Admin", ctx.theme.primary)
			}
			if member.isBanned {
				adminBadge(ctx, &line, "Banned", ctx.theme.danger)
			}
			if member.isRestricted {
				adminBadge(ctx, &line, "Restricted", ctx.theme.warning)
			}
		}
		// Protocol 23: its roles other than admin, under the name.
		if len(member.roleNames) > 0 {
			line := ui.cutTop(column, ui.lineHeight(ctx))
			_ = ui.cutLeft(&line, ui.dp(ctx, 8) + gap)
			text := fmt.tprintf("Roles: %s", common.namesInText(member.roleNames))
			ui.pushClip(ctx, line)
			ui.label(ctx, line, text, ctx.theme.fgMuted)
			ui.popClip(ctx)
		}
		// Protocol 47: a ban's date, who set it and the reason, for those who may lift it.
		if len(member.banNote) > 0 {
			inset := ui.dp(ctx, 8) + gap
			height := ui.wrappedTextHeight(ctx, member.banNote, column.w - inset)
			line := ui.cutTop(column, height)
			_ = ui.cutLeft(&line, inset)
			ui.wrappedLabel(ctx, line, member.banNote, ctx.theme.fgMuted)
		}
		// Line 2: the controls.
		{
			line := ui.cutTop(column, rowH)
			_ = ui.cutLeft(&line, ui.dp(ctx, 8) + gap)
			userID := member.userID
			if adminButton(
				ctx,
				&line,
				ui.idOf("admin-member-rename", serverID, userID),
				member.rename,
			) {
				action = {kind = .OpenConfirm, confirmKind = .Rename, userID = userID}
			}
			roleID := ui.idOf("admin-member-role", serverID, userID)
			if adminButton(ctx, &line, roleID, member.role) {
				action = {kind = .SetRole, userID = userID, grant = member.grant}
			}
			if adminButton(
				ctx,
				&line,
				ui.idOf("admin-member-kick", serverID, userID),
				member.kick,
				danger = true,
			) {
				action = {kind = .OpenConfirm, confirmKind = .Kick, userID = userID}
			}
			if adminButton(
				ctx,
				&line,
				ui.idOf("admin-member-ban", serverID, userID),
				member.ban,
				danger = member.banning,
			) {
				if member.banning {
					action = {kind = .OpenConfirm, confirmKind = .Ban, userID = userID}
				} else {
					action = {kind = .Unban, userID = userID}
				}
			}
			if adminButton(
				ctx,
				&line,
				ui.idOf("admin-member-roles", serverID, userID),
				member.controls.roles,
			) {
				action = {kind = .OpenMemberRoles, userID = userID}
			}
			// Protocol 25: lifting a restriction (D11) joins the account to every Public room.
			if adminButton(
				ctx,
				&line,
				ui.idOf("admin-member-unrestrict", serverID, userID),
				member.restriction,
			) {
				action = {kind = .Unrestrict, userID = userID}
			}
		}
		if member.rolesOpen {
			_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
			if rolesAction := viewAdminMemberRoles(ctx, column, member, serverID);
			   rolesAction.kind != .None {
				action = rolesAction
			}
			if form.adminConfirm.scrollTo {
				adminScrollIntoView(
					ctx,
					form.contentH,
					scrollID,
					area,
					rowTop,
					column.y,
					&form.adminConfirm.scrollTo,
				)
			}
		}
		if member.newAccountOpen {
			_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
			if clicked := viewReplaceAccountPanel(state, ctx, column, member, serverID);
			   clicked.kind != .None {
				action = {newAccount = clicked}
			}
			if form.newAccount.scrollTo {
				adminScrollIntoView(
					ctx,
					form.contentH,
					scrollID,
					area,
					rowTop,
					column.y,
					&form.newAccount.scrollTo,
				)
			}
		}
		if statusOnRow && member.userID == view.statusUserID {
			_ = ui.cutTop(column, ui.dp(ctx, ROW_SPACING))
			viewAdminStatus(ctx, column, view, ui.dp(ctx, 8) + gap)
		}
		if view.confirm.kind != .None && view.confirm.userID == member.userID {
			_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
			if confirmAction := viewAdminConfirm(state, ctx, column, view.confirm, serverID);
			   confirmAction.kind != .None {
				action = confirmAction
			}
			// Opened from a menu: bring the member and the confirmation into view.
			if form.adminConfirm.scrollTo {
				adminScrollIntoView(
					ctx,
					form.contentH,
					scrollID,
					area,
					rowTop,
					column.y,
					&form.adminConfirm.scrollTo,
				)
			}
		}
		_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP * 2))
	}
	if view.showMembers {
		serverSettingsWrapped(ctx, column, view.membersView.emptyNote, ctx.theme.fgMuted)
		if view.membersView.pageCount > 1 {
			line := ui.cutTop(column, rowH)
			if pageAction := viewAdminMembersPager(ctx, &line, view.membersView, serverID, 1);
			   pageAction.kind != .None {
				action = pageAction
			}
		}
	}

	if view.showRoles {
		_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_SECTION_GAP))
		if rolesAction := viewAdminRoles(state, ctx, column, view, serverID, area, scrollID);
		   rolesAction.kind != .None {
			action = rolesAction
		}
	}

	// Protocol 25: Registration, Invites and Sign-up requests (view_registration.odin), after
	// Members and Roles and before Rooms, which stays last above the server key.
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_SECTION_GAP))
	if registrationAction := viewRegistrationAdmin(
		state,
		ctx,
		column,
		view.registration,
		serverID,
	); registrationAction.kind != .None {
		action = {registration = registrationAction}
	}

	// #267: the list grows and shrinks while it is on screen, so it comes after the members,
	// whose controls act at the first click and must not move because of it.
	if view.reportsLine {
		_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_SECTION_GAP))
	}
	reportsAction := viewMessageReports(state, ctx, column, serverID, area, scrollID)

	if !view.showRooms {
		action.reports = reportsAction
		return
	}
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_SECTION_GAP))
	{
		header := ui.cutTop(column, rowH)
		createControl := AdminControl{label = "Create room…", enabled = view.canManageRooms}
		if !view.canManageRooms {
			createControl.reason = ADMIN_ROOMS_MANAGE_REASON
		}
		createW := ui.textSize(ui.textGet(ctx, 0, .Regular, createControl.label)).x
		createW += ui.dp(ctx, ctx.theme.padding * 3)
		createRect := header
		_ = ui.cutLeft(&createRect, header.w - createW)
		if adminButton(ctx, &createRect, ui.idOf("admin-room-create", serverID), createControl) {
			action = {kind = .CreateRoom}
		}
		ui.label(ctx, header, "Rooms", ctx.theme.fgMuted, .Bold)
		_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	}
	for room in view.rooms {
		line := ui.cutTop(column, rowH)
		membersControl := AdminControl{label = "Members…", enabled = view.canManageRoomMembers}
		permissionsControl := AdminControl{label = "Permissions…", enabled = true}
		editControl := AdminControl{label = "Edit…", enabled = view.canManageRooms}
		deleteControl := AdminControl{label = "Delete…", enabled = view.canManageRooms}
		if !view.canManageRoomMembers {
			membersControl.reason = ADMIN_ROOMS_MEMBERS_REASON
		}
		if !view.canManageRooms {
			editControl.reason = ADMIN_ROOMS_MANAGE_REASON
			deleteControl.reason = ADMIN_ROOMS_MANAGE_REASON
		}
		buttonsW :=
			ui.textSize(ui.textGet(ctx, 0, .Regular, membersControl.label)).x +
			ui.textSize(ui.textGet(ctx, 0, .Regular, editControl.label)).x +
			ui.textSize(ui.textGet(ctx, 0, .Regular, deleteControl.label)).x +
			ui.dp(ctx, ctx.theme.padding * 9 + PANEL_PADDING * 1.5)
		if room.canEditPermissions {
			buttonsW +=
				ui.textSize(ui.textGet(ctx, 0, .Regular, permissionsControl.label)).x +
				ui.dp(ctx, ctx.theme.padding * 3 + PANEL_PADDING / 2)
		}
		buttons := ui.cutRight(&line, buttonsW)
		membersID := ui.idOf("admin-room-members", serverID, room.roomID)
		if adminButton(ctx, &buttons, membersID, membersControl) {
			action = {kind = .RoomMembers, roomID = room.roomID}
		}
		if room.canEditPermissions {
			permissionsID := ui.idOf("admin-room-permissions", serverID, room.roomID)
			if adminButton(ctx, &buttons, permissionsID, permissionsControl) {
				action = {kind = .RoomPermissions, roomID = room.roomID}
			}
		}
		editID := ui.idOf("admin-room-edit", serverID, room.roomID)
		if adminButton(ctx, &buttons, editID, editControl) {
			action = {kind = .EditRoom, roomID = room.roomID}
		}
		if adminButton(
			ctx,
			&buttons,
			ui.idOf("admin-room-delete", serverID, room.roomID),
			deleteControl,
			danger = true,
		) {
			action = {kind = .DeleteRoom, roomID = room.roomID}
		}
		_ = ui.cutRight(&line, gap)
		{
			ui.pushClip(ctx, line)
			defer ui.popClip(ctx)
			ui.label(ctx, line, room.label, room.isMember ? ctx.theme.fg : ctx.theme.fgMuted)
			// The buttons leave a long name too little room.
			if ui.textSize(ui.textGet(ctx, 0, .Regular, room.label)).x > line.w {
				nameID := ui.idOf("admin-room-name", serverID, room.roomID)
				ui.tooltip(ctx, nameID, line, room.label)
			}
		}
		// The type goes under the name with the access mode: four buttons leave no room beside it.
		detail := room.typeLabel
		if len(room.accessLabel) > 0 {
			detail = fmt.tprintf("%s · %s", room.typeLabel, room.accessLabel)
		}
		detailLine := ui.cutTop(column, ui.lineHeight(ctx))
		_ = ui.cutLeft(&detailLine, ui.dp(ctx, 12))
		ui.label(ctx, detailLine, detail, ctx.theme.fgMuted)
		_ = ui.cutTop(column, ui.dp(ctx, ROW_SPACING * 2))
	}
	if len(view.rooms) == 0 {
		serverSettingsWrapped(ctx, column, "No rooms yet.", ctx.theme.fgMuted)
	}
	action.reports = reportsAction
	return
}

// What stands above the Members table: the search box, the role and state choices, and the count
// beside the pager. After another page was asked for it scrolls the table's top into view.
@(private = "file")
viewAdminMembersFilter :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
	view: AdminMembersView,
	serverID: int,
	area: ui.Rect,
	scrollID: ui.ID,
) -> (
	action: AdminSectionAction,
) {
	filter := &state.serverSettings.memberFilter
	labelGap := ui.dp(ctx, SETTINGS_LABEL_GAP)
	searchID := ui.idOf("admin-members-search", serverID)
	{
		row := ui.cutTop(column, ui.textInputHeight(ctx, searchID, filter.search[:], column.w))
		if view.filtered {
			clearControl := AdminControl{label = "Clear filter", enabled = true}
			clearW := ui.textSize(ui.textGet(ctx, 0, .Regular, clearControl.label)).x
			clearW += ui.dp(ctx, ctx.theme.padding * 3)
			clearRect := ui.cutRight(&row, clearW)
			_ = ui.cutRight(&row, ui.dp(ctx, PANEL_PADDING))
			clearID := ui.idOf("admin-members-clear", serverID)
			if adminButton(ctx, &clearRect, clearID, clearControl) {
				action = {kind = .ClearFilter}
			}
		}
		input := serverSettingsInput(
			ctx,
			row,
			searchID,
			&filter.search,
			"Search by name",
			ADMIN_MEMBERS_SEARCH_MAX_BYTES,
		)
		if input.changed {
			// The rows of this frame were built from the text before the change.
			State_adminMemberSearchChanged(state)
			ui.requestFrame(ctx)
		}
	}
	_ = ui.cutTop(column, labelGap)
	if picked := viewChoiceRow(ctx, column, "admin-members-role", serverID, view.roleChoices);
	   picked >= 0 {
		action = {kind = .FilterRole, roleID = picked}
	}
	_ = ui.cutTop(column, labelGap)
	if picked := viewChoiceRow(ctx, column, "admin-members-state", serverID, view.stateChoices);
	   picked >= 0 {
		action = {kind = .FilterState, memberState = AdminMemberStateFilter(picked)}
	}
	_ = ui.cutTop(column, labelGap)
	if filter.scrollToTop {
		filter.scrollToTop = false
		tableTop := column.y - labelGap
		if tableTop < area.y {
			ui.scrollState(ctx, scrollID).pendingDelta = tableTop - area.y
			ui.requestFrame(ctx)
		}
	}
	line := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT))
	if view.pageCount > 1 {
		if pageAction := viewAdminMembersPager(ctx, &line, view, serverID, 0);
		   pageAction.kind != .None {
			action = pageAction
		}
	}
	ui.label(ctx, line, view.countLabel, ctx.theme.fgMuted)
	serverSettingsWrapped(ctx, column, view.bansCutNote, ctx.theme.fgMuted)
	return
}

// The Members table's pager. position tells the one above the table (0) from the one below (1).
@(private = "file")
viewAdminMembersPager :: proc(
	ctx: ^ui.Context,
	line: ^ui.Rect,
	view: AdminMembersView,
	serverID, position: int,
) -> (
	action: AdminSectionAction,
) {
	previousID := ui.idOf("admin-members-previous", serverID, position)
	nextID := ui.idOf("admin-members-next", serverID, position)
	if page, clicked := viewAdminPager(ctx, line, view.pager, previousID, nextID); clicked {
		action = {kind = .MemberPage, page = page}
	}
	return
}

// Previous, "Page 2 of 5" and Next, at the right end of line. page is the one asked for.
viewAdminPager :: proc(
	ctx: ^ui.Context,
	line: ^ui.Rect,
	pager: AdminPagerView,
	previousID, nextID: ui.ID,
) -> (
	page: int,
	clicked: bool,
) {
	previous := AdminControl{label = "Previous", enabled = pager.page > 0}
	next := AdminControl{label = "Next", enabled = pager.page < pager.pageCount - 1}
	buttonGap := ui.dp(ctx, PANEL_PADDING / 2)
	buttonPadding := ui.dp(ctx, ctx.theme.padding * 3)
	previousW := ui.textSize(ui.textGet(ctx, 0, .Regular, previous.label)).x + buttonPadding
	nextW := ui.textSize(ui.textGet(ctx, 0, .Regular, next.label)).x + buttonPadding
	labelW := ui.textSize(ui.textGet(ctx, 0, .Regular, pager.pageLabel)).x
	area := ui.cutRight(line, previousW + labelW + nextW + buttonGap * 4)
	if adminButton(ctx, &area, previousID, previous) {
		page, clicked = pager.page - 1, true
	}
	_ = ui.cutLeft(&area, buttonGap)
	ui.label(ctx, ui.cutLeft(&area, labelW), pager.pageLabel, ctx.theme.fgMuted)
	_ = ui.cutLeft(&area, buttonGap * 2)
	if adminButton(ctx, &area, nextID, next) {
		page, clicked = pager.page + 1, true
	}
	return
}

ADMIN_ROOMS_MANAGE_REASON :: "Needs a role that manages rooms."
ADMIN_ROOMS_MEMBERS_REASON :: "Needs a role that manages room members."

// How far in a checkbox row's label starts: the padding, the box and the gap after it.
adminCheckboxLabelInset :: proc(ctx: ^ui.Context) -> f32 {
	return ui.dp(ctx, ctx.theme.padding) + ui.dp(ctx, 16) + ui.dp(ctx, 8)
}

// A checkbox row: a box, ticked when checked, and the label, the whole row one button. A
// disabled one is drawn muted and never clicks. With isWhole a label that is too long for one line
// goes on in the next, and the row gets higher.
adminCheckbox :: proc(
	ctx: ^ui.Context,
	column: ^ui.Rect,
	id: ui.ID,
	label: string,
	checked, enabled: bool,
	isWhole := false,
) -> bool {
	firstH, lineH := ui.dp(ctx, ROW_HEIGHT), ui.lineHeight(ctx)
	labelH := lineH
	if isWhole {
		labelH = ui.wrappedTextHeight(ctx, label, column.w - adminCheckboxLabelInset(ctx))
	}
	row := ui.cutTop(column, firstH + max(labelH - lineH, 0))
	clicked := false
	if enabled {
		clicked = ui.button(ctx, id, row, "", ui.ButtonOptions{align = .Left})
	}
	// Like a button, it looks disabled while it is held back (ui/guard.odin).
	enabled := enabled && !ui.guardHolds(ctx)
	size := ui.dp(ctx, 16)
	pad := ui.dp(ctx, ctx.theme.padding)
	box := ui.Rect{row.x + pad, row.y + (firstH - size) / 2, size, size}
	radius := ui.dp(ctx, 3)
	ui.fillRoundedRect(ctx, box, radius, enabled ? ctx.theme.fgMuted : ctx.theme.border)
	inner := ui.shrink(box, max(1, ui.dp(ctx, 2)))
	ui.fillRoundedRect(ctx, inner, radius, checked ? ctx.theme.primary : ctx.theme.elevated)
	text := row
	_ = ui.cutLeft(&text, adminCheckboxLabelInset(ctx))
	color := enabled ? ctx.theme.fg : ctx.theme.fgMuted
	if labelH > lineH {
		_ = ui.cutTop(&text, (firstH - lineH) / 2)
		ui.wrappedLabel(ctx, text, label, color)
	} else {
		ui.label(ctx, text, label, color)
	}
	return clicked
}

// A bordered box of height boxH cut from column, returning its padded inside.
adminBox :: proc(ctx: ^ui.Context, column: ^ui.Rect, boxH: f32) -> ui.Rect {
	padding := ui.dp(ctx, PANEL_PADDING * 1.5)
	box := ui.cutTop(column, boxH)
	ui.fillRoundedRect(ctx, box, ui.dp(ctx, ctx.theme.cornerRadius), ctx.theme.border)
	ui.fillRoundedRect(
		ctx,
		ui.shrink(box, max(1, ui.dp(ctx, 1))),
		ui.dp(ctx, ctx.theme.cornerRadius),
		ctx.theme.elevated,
	)
	return ui.shrink(box, padding)
}

// The role picker under a member: one checkbox per role other than admin, those this account
// cannot give disabled with the reason, and Done.
@(private = "file")
viewAdminMemberRoles :: proc(
	ctx: ^ui.Context,
	column: ^ui.Rect,
	member: AdminMemberRow,
	serverID: int,
) -> (
	action: AdminSectionAction,
) {
	padding := ui.dp(ctx, PANEL_PADDING * 1.5)
	labelGap := ui.dp(ctx, SETTINGS_LABEL_GAP)
	rowH := ui.dp(ctx, ROW_HEIGHT)
	boxH := padding * 2 + ui.lineHeight(ctx, .Bold) + labelGap
	boxH += f32(len(member.roleRows)) * rowH + labelGap * 2 + rowH
	inner := adminBox(ctx, column, boxH)
	title := fmt.tprintf("Roles of %s", common.nameInText(member.label))
	ui.label(ctx, ui.cutTop(&inner, ui.lineHeight(ctx, .Bold)), title, ctx.theme.fg, .Bold)
	_ = ui.cutTop(&inner, labelGap)
	userID := member.userID
	for role in member.roleRows {
		toggleID := ui.idOf("admin-member-role-toggle", serverID, userID, role.roleID)
		row := ui.Rect{inner.x, inner.y, inner.w, rowH}
		if adminCheckbox(ctx, &inner, toggleID, role.name, role.held, len(role.reason) == 0) {
			action = {kind = .ToggleMemberRole, userID = userID, roleID = role.roleID}
		}
		if len(role.reason) > 0 {
			ui.tooltip(ctx, toggleID, row, role.reason)
		}
	}
	_ = ui.cutTop(&inner, labelGap * 2)
	buttons := ui.cutTop(&inner, rowH)
	if serverSettingsButton(
		ctx,
		&buttons,
		ui.idOf("admin-member-roles-close", serverID, userID),
		"Done",
		.Plain,
	) {
		action = {kind = .CloseMemberRoles, userID = userID}
	}
	return
}

// Roles: every role, highest rank first, with what it allows and how many accounts hold it, Up
// and Down, New role…, and the open role form under its role (or under the header for a new
// one). A click on a role's name picks it and gives the list the keyboard: the arrow keys pick
// another, Alt with them moves it, and Enter opens its form.
@(private = "file")
viewAdminRoles :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
	view: AdminSectionView,
	serverID: int,
	area: ui.Rect,
	scrollID: ui.ID,
) -> (
	action: AdminSectionAction,
) {
	rowH := ui.dp(ctx, ROW_HEIGHT)
	gap := ui.dp(ctx, PANEL_PADDING)
	form := &state.serverSettings
	listID := ui.idOf("admin-role-list", serverID)
	// Next to what the answer is about: the list may be longer than the window.
	statusPlace: enum {
		None,
		List,
		Row,
		Form,
	}
	if view.statusOnRoles {
		statusPlace = view.roleEditor.open ? .Form : .List
		for role in view.roles {
			if statusPlace == .List && role.roleID == view.statusRoleID {
				statusPlace = .Row
			}
		}
	}
	{
		header := ui.cutTop(column, rowH)
		newControl := AdminControl{label = "New role…", enabled = true}
		newW := ui.textSize(ui.textGet(ctx, 0, .Regular, newControl.label)).x
		newW += ui.dp(ctx, ctx.theme.padding * 3)
		newRect := header
		_ = ui.cutLeft(&newRect, header.w - newW)
		if adminButton(ctx, &newRect, ui.idOf("admin-role-new", serverID), newControl) {
			action = {kind = .OpenRoleEditor}
		}
		ui.label(ctx, header, "Roles", ctx.theme.fgMuted, .Bold)
		_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
		serverSettingsWrapped(ctx, column, ADMIN_ROLES_ORDER_NOTE, ctx.theme.fgMuted)
		if statusPlace == .List {
			viewAdminStatus(ctx, column, view)
		}
		_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	}
	focused := ui.hasFocus(ctx, listID)
	if focused {
		if key := viewAdminRoleKeys(state, ctx, serverID); key.kind != .None {
			action = key
		}
	}
	editor := &form.roleEditor
	if view.roleEditor.open && view.roleEditor.roleID == 0 {
		formTop := column.y
		if editorAction := viewAdminRoleEditor(state, ctx, column, view.roleEditor, serverID);
		   editorAction.kind != .None {
			action = editorAction
		}
		if statusPlace == .Form {
			viewAdminStatus(ctx, column, view)
		}
		if editor.scrollTo {
			adminScrollIntoView(
				ctx,
				form.contentH,
				scrollID,
				area,
				formTop,
				column.y,
				&editor.scrollTo,
			)
		}
		_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP * 2))
	}
	for role, index in view.roles {
		rowTop := column.y
		inset := ui.dp(ctx, 12)
		detail := fmt.tprintf(
			"%d %s · %s",
			role.holders,
			role.holders == 1 ? "account" : "accounts",
			role.permissionsLabel,
		)
		detailH := ui.wrappedTextHeight(ctx, detail, column.w - inset * 2)
		if role.selected {
			row := ui.Rect{column.x, column.y, column.w, rowH + detailH}
			color := focused ? ctx.theme.selected : ctx.theme.surface
			ui.fillRoundedRect(ctx, row, ui.dp(ctx, ctx.theme.cornerRadius), color)
		}
		line := ui.cutTop(column, rowH)
		controls := [?]AdminControl{role.up, role.down, role.edit}
		buttonsW: f32 = 0
		for control in controls {
			if !control.hidden {
				buttonsW += ui.textSize(ui.textGet(ctx, 0, .Regular, control.label)).x
				buttonsW += ui.dp(ctx, ctx.theme.padding * 3 + PANEL_PADDING / 2)
			}
		}
		buttons := ui.cutRight(&line, buttonsW)
		upID := ui.idOf("admin-role-up", serverID, role.roleID)
		if adminButton(ctx, &buttons, upID, role.up) {
			action = {kind = .MoveRoleUp, roleID = role.roleID}
			ui.takeFocus(ctx, listID)
		}
		downID := ui.idOf("admin-role-down", serverID, role.roleID)
		if adminButton(ctx, &buttons, downID, role.down) {
			action = {kind = .MoveRoleDown, roleID = role.roleID}
			ui.takeFocus(ctx, listID)
		}
		editID := ui.idOf("admin-role-edit", serverID, role.roleID)
		if adminButton(ctx, &buttons, editID, role.edit) {
			action = {kind = .OpenRoleEditor, roleID = role.roleID}
		}
		_ = ui.cutRight(&line, gap)
		selectID := ui.idOf("admin-role-select", serverID, role.roleID)
		if ui.button(ctx, selectID, line, "", ui.ButtonOptions{align = .Left}) {
			State_selectRole(state, role.roleID)
			ui.takeFocus(ctx, listID)
			ui.requestFrame(ctx)
		}
		{
			ui.pushClip(ctx, line)
			defer ui.popClip(ctx)
			text := line
			_ = ui.cutLeft(&text, inset)
			nameW := ui.textSize(ui.textGet(ctx, 0, .Bold, role.name)).x
			nameColor := role.canManage ? ctx.theme.fg : ctx.theme.fgMuted
			ui.label(ctx, ui.cutLeft(&text, nameW), role.name, nameColor, .Bold)
			_ = ui.cutLeft(&text, gap)
			if role.isOwn {
				adminBadge(ctx, &text, "Your highest role", ctx.theme.primary)
			}
		}
		detailRow := ui.cutTop(column, detailH)
		_ = ui.cutLeft(&detailRow, inset)
		_ = ui.cutRight(&detailRow, inset)
		ui.wrappedLabel(ctx, detailRow, detail, ctx.theme.fgMuted)
		if statusPlace == .Row && role.roleID == view.statusRoleID {
			viewAdminStatus(ctx, column, view, inset)
		}
		// The keyboard may pick or move a role that is out of view.
		if role.selected && focused && index != form.selectedRoleIndex {
			form.selectedRoleIndex = index
			adminRowIntoView(ctx, form, scrollID, area, rowTop, column.y)
		}
		if view.roleEditor.open && view.roleEditor.roleID == role.roleID {
			_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
			if editorAction := viewAdminRoleEditor(state, ctx, column, view.roleEditor, serverID);
			   editorAction.kind != .None {
				action = editorAction
			}
			if statusPlace == .Form {
				viewAdminStatus(ctx, column, view)
			}
			if editor.scrollTo {
				adminScrollIntoView(
					ctx,
					form.contentH,
					scrollID,
					area,
					rowTop,
					column.y,
					&editor.scrollTo,
				)
			}
		}
		_ = ui.cutTop(column, ui.dp(ctx, ROW_SPACING * 2))
	}
	if len(view.roles) == 0 {
		serverSettingsWrapped(ctx, column, "The role list has not arrived yet.", ctx.theme.fgMuted)
	}
	return
}

ADMIN_ROLES_ORDER_NOTE ::
	"The highest rank comes first, and people rank by their highest role. Move a role with Up " +
	"and Down, or click it and hold Alt with the arrow keys."

// The keyboard on the role list, while it has it.
@(private = "file")
viewAdminRoleKeys :: proc(
	state: ^State,
	ctx: ^ui.Context,
	serverID: int,
) -> (
	action: AdminSectionAction,
) {
	selected := state.serverSettings.selectedRoleID
	for event in ctx.input.events {
		key, isKey := event.(ui.KeyPress)
		if !isKey {
			continue
		}
		switch key.key {
		case SDL.K_UP, SDL.K_DOWN:
			up := key.key == SDL.K_UP
			if ui.keyHasAlt(key.mod) {
				action = {kind = up ? .MoveRoleUp : .MoveRoleDown, roleID = selected}
			} else {
				State_selectNextRole(state, serverID, up)
				ui.requestFrame(ctx)
			}
		case SDL.K_RETURN, SDL.K_KP_ENTER:
			if selected > 0 {
				action = {kind = .OpenRoleEditor, roleID = selected}
			}
		}
	}
	return
}

// Scrolls the screen as far as needed to show the row between rowTop and bottom (screen y).
@(private = "file")
adminRowIntoView :: proc(
	ctx: ^ui.Context,
	form: ^ServerSettingsForm,
	scrollID: ui.ID,
	area: ui.Rect,
	rowTop, bottom: f32,
) {
	margin := ui.dp(ctx, PANEL_PADDING * 2)
	delta: f32 = 0
	if rowTop - margin < area.y {
		delta = rowTop - margin - area.y
	} else if bottom + margin > area.y + area.h {
		delta = bottom + margin - (area.y + area.h)
	}
	if delta != 0 {
		ui.scrollBy(ctx, scrollID, delta)
		ui.requestFrame(ctx)
	}
}

// The role form: the name (fixed for the built-in role), one checkbox per delegable permission
// with what it lets the role do under it, a note, and Create or Save, Delete… and Cancel.
@(private = "file")
viewAdminRoleEditor :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
	view: RoleEditorView,
	serverID: int,
) -> (
	action: AdminSectionAction,
) {
	editor := &state.serverSettings.roleEditor
	padding := ui.dp(ctx, PANEL_PADDING * 1.5)
	labelGap := ui.dp(ctx, SETTINGS_LABEL_GAP)
	rowH := ui.dp(ctx, ROW_HEIGHT)
	innerW := column.w - padding * 2
	roleID := view.roleID
	nameID := ui.idOf("admin-role-name", serverID, roleID)
	inputH := ui.textInputHeight(ctx, nameID, editor.name[:], innerW)
	noteH := ui.wrappedTextHeight(ctx, view.note, innerW)
	boxH := padding * 2 + ui.lineHeight(ctx, .Bold) + labelGap
	if !view.builtin {
		boxH += ui.lineHeight(ctx) + labelGap + inputH + labelGap
	}
	boxH += ui.lineHeight(ctx) + labelGap
	inset := adminCheckboxLabelInset(ctx)
	for row in view.permissions {
		boxH += rowH + ui.wrappedTextHeight(ctx, row.note, innerW - inset)
	}
	boxH += labelGap + noteH + labelGap * 2 + rowH
	inner := adminBox(ctx, column, boxH)
	ui.label(ctx, ui.cutTop(&inner, ui.lineHeight(ctx, .Bold)), view.title, ctx.theme.fg, .Bold)
	_ = ui.cutTop(&inner, labelGap)
	if !view.builtin {
		ui.label(ctx, ui.cutTop(&inner, ui.lineHeight(ctx)), "Name", ctx.theme.fgMuted)
		_ = ui.cutTop(&inner, labelGap)
		if serverSettingsField(
			ctx,
			ui.cutTop(&inner, inputH),
			nameID,
			&editor.name,
			"Room keepers",
			common.ROLE_NAME_MAX_BYTES,
		) {
			action = {kind = .SubmitRoleEditor, roleID = roleID}
		}
		_ = ui.cutTop(&inner, labelGap)
	}
	ui.label(ctx, ui.cutTop(&inner, ui.lineHeight(ctx)), "Permissions", ctx.theme.fgMuted)
	_ = ui.cutTop(&inner, labelGap)
	for row in view.permissions {
		if adminCheckbox(
			ctx,
			&inner,
			ui.idOf("admin-role-permission", serverID, roleID, int(row.permission)),
			row.label,
			row.checked,
			row.enabled,
		) {
			action = {kind = .ToggleRolePermission, roleID = roleID, permission = row.permission}
		}
		noteRect := ui.cutTop(&inner, ui.wrappedTextHeight(ctx, row.note, innerW - inset))
		_ = ui.cutLeft(&noteRect, inset)
		ui.wrappedLabel(ctx, noteRect, row.note, ctx.theme.fgMuted)
	}
	_ = ui.cutTop(&inner, labelGap)
	serverSettingsWrapped(ctx, &inner, view.note, ctx.theme.fgMuted)
	_ = ui.cutTop(&inner, labelGap * 2)
	buttons := ui.cutTop(&inner, rowH)
	if !view.builtin &&
	   serverSettingsButton(
		   ctx,
		   &buttons,
		   ui.idOf("admin-role-save", serverID, roleID),
		   view.saveLabel,
		   .Primary,
	   ) {
		action = {kind = .SubmitRoleEditor, roleID = roleID}
	}
	deleteID := ui.idOf("admin-role-delete", serverID, roleID)
	if view.canDelete && !view.deleteControl.enabled {
		_ = adminButton(ctx, &buttons, deleteID, view.deleteControl)
	} else if view.canDelete &&
	   serverSettingsButton(
		   ctx,
		   &buttons,
		   deleteID,
		   view.deleteControl.label,
		   view.confirmDelete ? .DangerArmed : .Danger,
	   ) {
		action = {kind = .DeleteRole, roleID = roleID}
	}
	if serverSettingsButton(
		ctx,
		&buttons,
		ui.idOf("admin-role-cancel", serverID, roleID),
		view.builtin ? "Close" : "Cancel",
		.Plain,
	) {
		action = {kind = .CloseRoleEditor, roleID = roleID}
	}
	return
}

// The answer to the last admin request, inset by indent (under a member's controls).
@(private = "file")
viewAdminStatus :: proc(
	ctx: ^ui.Context,
	column: ^ui.Rect,
	view: AdminSectionView,
	indent: f32 = 0,
) {
	if len(view.status) == 0 {
		return
	}
	color := ctx.theme.fgMuted
	#partial switch view.statusTone {
	case .Success:
		color = ctx.theme.success
	case .Error:
		color = ctx.theme.danger
	case .Warning:
		color = ctx.theme.warning
	}
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	area := column^
	_ = ui.cutLeft(&area, indent)
	height := ui.wrappedTextHeight(ctx, view.status, area.w)
	ui.wrappedLabel(ctx, ui.Rect{area.x, area.y, area.w, height}, view.status, color)
	_ = ui.cutTop(column, height)
}

// Scrolls the screen so the member row starting at rowTop (screen y) and its confirmation,
// ending at bottom, are in view, or likewise a role and its form, a report and its note or what a
// key backup came to, and clears pending once they are or the area cannot scroll further.
// contentH is the screen's height as last drawn.
adminScrollIntoView :: proc(
	ctx: ^ui.Context,
	contentH: f32,
	scrollID: ui.ID,
	area: ui.Rect,
	rowTop, bottom: f32,
	pending: ^bool,
) {
	margin := ui.dp(ctx, PANEL_PADDING * 2)
	if rowTop >= area.y && bottom <= area.y + area.h {
		pending^ = false
		return
	}
	scroll := ui.scrollState(ctx, scrollID)
	if bottom - area.y + scroll.offset > contentH {
		// What just opened made the screen longer: how far it scrolls is known a frame later.
		ui.requestFrame(ctx)
		return
	}
	target := scroll.offset + (rowTop - area.y) - margin
	if bottom - rowTop + margin * 2 < area.h {
		// It fits: show it whole, as low as possible when it is below the view.
		if bottom > area.y + area.h {
			target = scroll.offset + (bottom - (area.y + area.h)) + margin
		}
	}
	target = clamp(target, 0, ui.scrollMaxOffset(contentH, area.h))
	if abs(target - scroll.offset) < 1 {
		pending^ = false
		return
	}
	scroll.pendingDelta = target - scroll.offset
	ui.requestFrame(ctx)
}

// The inline confirmation under a member: a title, the text field (a new name or a reason),
// the lock toggle for a rename, a note, and Confirm / Cancel.
@(private = "file")
viewAdminConfirm :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
	view: AdminConfirmView,
	serverID: int,
) -> (
	action: AdminSectionAction,
) {
	confirm := &state.serverSettings.adminConfirm
	padding := ui.dp(ctx, PANEL_PADDING * 1.5)
	labelGap := ui.dp(ctx, SETTINGS_LABEL_GAP)
	rowH := ui.dp(ctx, ROW_HEIGHT)
	innerW := column.w - padding * 2
	userID := view.userID
	textID := ui.idOf("admin-confirm-text", serverID, userID)
	inputH := ui.textInputHeight(ctx, textID, confirm.text[:], innerW)
	noteH := ui.wrappedTextHeight(ctx, view.note, innerW)
	boxH := padding * 2
	boxH += ui.lineHeight(ctx, .Bold) + labelGap
	boxH += ui.lineHeight(ctx) + labelGap + inputH + labelGap
	if view.showLock {
		boxH += rowH + labelGap
	}
	boxH += noteH + labelGap * 2 + rowH
	box := ui.cutTop(column, boxH)
	ui.fillRoundedRect(ctx, box, ui.dp(ctx, ctx.theme.cornerRadius), ctx.theme.border)
	ui.fillRoundedRect(
		ctx,
		ui.shrink(box, max(1, ui.dp(ctx, 1))),
		ui.dp(ctx, ctx.theme.cornerRadius),
		ctx.theme.elevated,
	)
	inner := ui.shrink(box, padding)
	ui.label(ctx, ui.cutTop(&inner, ui.lineHeight(ctx, .Bold)), view.title, ctx.theme.fg, .Bold)
	_ = ui.cutTop(&inner, labelGap)
	ui.label(ctx, ui.cutTop(&inner, ui.lineHeight(ctx)), view.fieldLabel, ctx.theme.fgMuted)
	_ = ui.cutTop(&inner, labelGap)
	if serverSettingsField(
		ctx,
		ui.cutTop(&inner, inputH),
		textID,
		&confirm.text,
		view.placeholder,
		view.maxBytes,
	) {
		action = {kind = .SubmitConfirm, userID = userID}
	}
	_ = ui.cutTop(&inner, labelGap)
	if view.showLock {
		lockRow := ui.cutTop(&inner, rowH)
		lockW := ui.textSize(ui.textGet(ctx, 0, .Regular, view.lockLabel)).x
		lockW += ui.dp(ctx, ctx.theme.padding * 4)
		lockOptions := ui.ButtonOptions {
			align      = .Center,
			selected   = confirm.lockName,
			color      = confirm.lockName ? ctx.theme.fg : ctx.theme.fgMuted,
			background = ctx.theme.hover,
		}
		if ui.button(
			ctx,
			ui.idOf("admin-confirm-lock", serverID, userID),
			ui.cutLeft(&lockRow, lockW),
			view.lockLabel,
			lockOptions,
		) {
			action = {kind = .ToggleLock, userID = userID}
		}
		_ = ui.cutTop(&inner, labelGap)
	}
	serverSettingsWrapped(ctx, &inner, view.note, ctx.theme.fgMuted)
	_ = ui.cutTop(&inner, labelGap * 2)
	buttons := ui.cutTop(&inner, rowH)
	confirmID := ui.idOf("admin-confirm", serverID, userID)
	if serverSettingsButton(
		ctx,
		&buttons,
		confirmID,
		view.confirmLabel,
		view.danger ? .DangerArmed : .Primary,
		view.missing,
	) {
		action = {kind = .SubmitConfirm, userID = userID}
	}
	if serverSettingsButton(
		ctx,
		&buttons,
		ui.idOf("admin-confirm-cancel", serverID, userID),
		"Cancel",
		.Plain,
	) {
		action = {kind = .CancelConfirm, userID = userID}
	}
	return
}

// What Member logs asks for (protocol 35, #196).
RoomLogRepairAction :: struct {
	kind:      RoomLogRepairActionKind,
	roomID:    int,
	toVersion: int,
}

RoomLogRepairActionKind :: enum u8 {
	None,
	Check,
	OpenConfirm,
	CancelConfirm,
	Truncate,
}

// Member logs (admins, protocol 35, #196), after Removed files: Check member logs replays
// every encrypted room's member list; each damaged one shows why, with Truncate log to
// version N… behind a confirmation that says what members will see.
viewRoomLogRepair :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
	serverID: int,
) -> RoomLogRepairAction {
	view := buildRoomLogRepairView(state, serverID)
	action: RoomLogRepairAction
	if !view.visible {
		return action
	}
	rowH := ui.dp(ctx, ROW_HEIGHT)
	{
		header := ui.cutTop(column, rowH)
		checkControl := AdminControl {
			label   = view.pending ? "Checking…" : ROOM_LOG_REPAIR_CHECK_LABEL,
			enabled = !view.pending,
		}
		checkW := ui.textSize(ui.textGet(ctx, 0, .Regular, checkControl.label)).x
		checkW += ui.dp(ctx, ctx.theme.padding * 3)
		checkRect := header
		_ = ui.cutLeft(&checkRect, header.w - checkW)
		if adminButton(ctx, &checkRect, ui.idOf("admin-room-logs-check", serverID), checkControl) {
			action = {kind = .Check}
		}
		ui.label(ctx, header, "Member logs", ctx.theme.fgMuted, .Bold)
		_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	}
	serverSettingsWrapped(ctx, column, view.summary, ctx.theme.fgMuted)
	if len(view.error) > 0 {
		serverSettingsWrapped(ctx, column, view.error, ctx.theme.danger)
	}
	form := &state.serverSettings
	for row in view.rows {
		_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
		ui.label(ctx, ui.cutTop(column, ui.lineHeight(ctx)), row.roomName, ctx.theme.fg, .Bold)
		serverSettingsWrapped(ctx, column, row.detail, ctx.theme.fgMuted)
		if row.toVersion == 0 {
			continue
		}
		confirming :=
			form.roomLogConfirmRoomID == row.roomID && form.roomLogConfirmVersion == row.toVersion
		if !confirming {
			buttons := ui.cutTop(column, rowH)
			if adminButton(
				ctx,
				&buttons,
				ui.idOf("admin-room-log-truncate", serverID, row.roomID),
				AdminControl{label = row.actionLabel, enabled = true},
				danger = true,
			) {
				action = {kind = .OpenConfirm, roomID = row.roomID, toVersion = row.toVersion}
			}
			continue
		}
		serverSettingsWrapped(ctx, column, row.confirmText, ctx.theme.fg)
		_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
		buttons := ui.cutTop(column, rowH)
		if adminButton(
			ctx,
			&buttons,
			ui.idOf("admin-room-log-truncate-confirm", serverID, row.roomID),
			AdminControl{label = fmt.tprintf("Truncate to version %d", row.toVersion), enabled = true},
			danger = true,
		) {
			action = {kind = .Truncate, roomID = row.roomID, toVersion = row.toVersion}
		}
		if adminButton(
			ctx,
			&buttons,
			ui.idOf("admin-room-log-truncate-cancel", serverID, row.roomID),
			AdminControl{label = "Cancel", enabled = true},
		) {
			action = {kind = .CancelConfirm}
		}
	}
	return action
}

// Runs what Member logs asked for. Returns why it could not, or "".
runRoomLogRepairAction :: proc(
	state: ^State,
	serverID: int,
	action: RoomLogRepairAction,
) -> string {
	form := &state.serverSettings
	switch action.kind {
	case .None:
	case .Check:
		form.roomLogConfirmRoomID = 0
		return State_requestRoomLogStatus(state, serverID)
	case .OpenConfirm:
		form.roomLogConfirmRoomID = action.roomID
		form.roomLogConfirmVersion = action.toVersion
	case .CancelConfirm:
		form.roomLogConfirmRoomID = 0
	case .Truncate:
		form.roomLogConfirmRoomID = 0
		return State_truncateRoomLog(state, serverID, action.roomID, action.toVersion)
	}
	return ""
}
