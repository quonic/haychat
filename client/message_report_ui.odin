package client

// The GUI for message reports (#267, message_reports.odin): the State behind the Report message…
// dialog and the Reports page, and the pure view models view_message_reports.odin draws.
//
// - The dialog (MessageReportDialog) opens from a message's menu with a copy of everything a
//   report sends, says in plain words who will read it and what an encrypted message's reader
//   hands over, takes an optional reason, and shows the server's answer. For an edited message it
//   offers each version this client verified, the one on screen first. Nothing it does is visible
//   to the sender.
// - The page (Server settings → Admin → Reports) lists the open or the closed reports. A
//   message's words appear only under a verified finding, drawn by themselves the way the
//   transcript draws a message. Next to them stand the controls this account has anyway: close
//   the report with a note, delete the message, save or remove its files, kick, ban.

import "../common"
import "core:fmt"
import "core:strings"

MESSAGE_REPORT_TITLE :: "Report message"
MESSAGE_REPORT_WAITING_TEXT :: "Waiting for the server…"
MESSAGE_REPORT_CONNECTION_LOST_TEXT ::
	"The connection was lost before the server answered. Try again."
MESSAGE_REPORT_GONE_TEXT ::
	"The message was deleted meanwhile. You can still report the copy you saw."
// In the confirmation of what a handler does about a report without a verified finding.
MESSAGE_REPORT_UNVERIFIED_TEXT ::
	"This report could not be checked: the message may not say what the report claims."
MESSAGE_REPORTS_PAGE_NOTE ::
	"Verified means this client checked the sender's signature itself. It does not prove when " +
	"the message was sent, who else got it, or what was said around it. The times and who " +
	"reported it are the server's word."
// Under a report whose message was deleted while its files are on the server still (#316), and
// under one whose sender, an admin, removed a file and left the message.
MESSAGE_REPORT_FILES_KEPT_NOTE ::
	"The sender deleted this message. Its files stay here while a report about it is open, for " +
	"at most 30 days."
MESSAGE_REPORT_REMOVED_FILE_KEPT_NOTE ::
	"The sender removed a file of this message. It stays here while a report about it is open, " +
	"for at most 30 days."

// ── The dialog ───────────────────────────────────────────────────

// The open Report message… dialog. source, senderName, reason and error are owned; the text and
// keys in source are wiped with it.
MessageReportDialog :: struct {
	open:       bool,
	source:     MessageReportSource,
	selected:   common.ClientMessageID,
	senderName: string,
	encrypted:  bool,
	reason:     [dynamic]u8,
	// The view put the keyboard in the reason field once (the dialog's first frame).
	focused:    bool,
	sent:       bool,
	filed:      bool,
	noHandler:  bool,
	error:      string,
}

MessageReportDialog_deinit :: proc(dialog: ^MessageReportDialog) {
	MessageReportSource_deinit(&dialog.source)
	delete(dialog.senderName)
	wipeBuffer(&dialog.reason)
	delete(dialog.reason)
	delete(dialog.error)
	dialog^ = {}
}

@(private = "file")
MessageReportDialog_setError :: proc(dialog: ^MessageReportDialog, message: string) {
	delete(dialog.error)
	dialog.error = strings.clone(message)
	dialog.sent = false
}

// Opens the dialog for a message somebody else sent and this client verified. "" when it opened,
// else why not (static).
State_openMessageReportDialog :: proc(
	state: ^State,
	serverID: int,
	kind: common.ReadMarkerKind,
	conversationID, messageID: int,
) -> string {
	source, errorMessage := State_messageReportSource(
		state,
		serverID,
		kind,
		conversationID,
		messageID,
	)
	if len(errorMessage) > 0 {
		return errorMessage
	}
	MessageReportDialog_deinit(&state.messageReportDialog)
	dialog := &state.messageReportDialog
	dialog.open = true
	dialog.source = source
	dialog.selected = source.shown
	dialog.senderName = strings.clone(State_e2eeUserName(state, serverID, source.senderID))
	for version in source.versions {
		dialog.encrypted ||= len(version.sealed) > 0
	}
	if !source.complete {
		_ = State_fetchMessageEdits(
			state,
			serverID,
			messageEditsKindOf(kind),
			conversationID,
			messageID,
		)
	}
	return ""
}

State_closeMessageReportDialog :: proc(state: ^State) {
	MessageReportDialog_deinit(&state.messageReportDialog)
}

// Every frame the dialog is drawn: takes in the edits once they are loaded. The copy from when it
// opened stays when the message is gone by then.
State_messageReportDialogPoll :: proc(state: ^State) {
	dialog := &state.messageReportDialog
	if !dialog.open || dialog.source.complete || dialog.sent || dialog.filed {
		return
	}
	held := &dialog.source
	kind := messageEditsKindOf(held.kind)
	_, _, _, loaded := State_messageEdits(
		state,
		held.serverID,
		kind,
		held.conversationID,
		held.messageID,
	)
	facts, found := State_messageChangeFacts(
		state,
		held.serverID,
		held.kind,
		held.conversationID,
		held.messageID,
	)
	if !loaded && found && !facts.deleted {
		return
	}
	source, errorMessage := State_messageReportSource(
		state,
		held.serverID,
		held.kind,
		held.conversationID,
		held.messageID,
	)
	if len(errorMessage) == 0 {
		MessageReportSource_deinit(held)
		held^ = source
	}
	// Whatever is missing now will not come.
	held.complete = true
}

// Shows the version step places newer (or older when negative).
State_messageReportDialogStep :: proc(state: ^State, step: int) {
	dialog := &state.messageReportDialog
	for version, index in dialog.source.versions {
		if version.clientMessageID != dialog.selected {
			continue
		}
		wanted := index + step
		if wanted >= 0 && wanted < len(dialog.source.versions) && !dialog.sent {
			dialog.selected = dialog.source.versions[wanted].clientMessageID
		}
		return
	}
	if len(dialog.source.versions) > 0 && !dialog.sent {
		dialog.selected = dialog.source.versions[len(dialog.source.versions) - 1].clientMessageID
	}
}

// Report: sends the version shown with the reason. The dialog stays open for the answer.
State_submitMessageReportDialog :: proc(state: ^State) {
	dialog := &state.messageReportDialog
	if !dialog.open || dialog.sent || dialog.filed {
		return
	}
	delete(dialog.error)
	dialog.error = ""
	errorMessage := State_reportMessage(
		state,
		&dialog.source,
		dialog.selected,
		string(dialog.reason[:]),
	)
	if len(errorMessage) > 0 {
		MessageReportDialog_setError(dialog, errorMessage)
		return
	}
	dialog.sent = true
}

// The answer to a report of this session, for the open dialog. One that was closed meanwhile
// needs none; one that a refusal of something else ended (State_messageReportsProtocolError)
// still takes it.
State_messageReportResult :: proc(
	state: ^State,
	serverID: int,
	result: common.ServerMessageReportResultPayload,
) {
	dialog := &state.messageReportDialog
	source := dialog.source
	if !dialog.open ||
	   dialog.filed ||
	   source.serverID != serverID ||
	   messageEditsKindOf(source.kind) != result.kind ||
	   source.conversationID != result.conversationId ||
	   source.messageID != result.messageId ||
	   dialog.selected != result.clientMessageId {
		return
	}
	if result.status != .Filed {
		MessageReportDialog_setError(dialog, messageReportStatusText(result.status))
		return
	}
	dialog.sent = false
	dialog.filed = true
	dialog.noHandler = result.noHandler
}

State_messageReportDialogConnectionLost :: proc(state: ^State, serverID: int) {
	dialog := &state.messageReportDialog
	if dialog.open && dialog.sent && dialog.source.serverID == serverID {
		MessageReportDialog_setError(dialog, MESSAGE_REPORT_CONNECTION_LOST_TEXT)
	}
}

// Why a report was not filed, for the person who tried (static or temp).
messageReportStatusText :: proc(status: common.MessageReportStatus) -> string {
	switch status {
	case .Filed:
		return "Reported."
	case .Invalid, .Unknown:
		return "The server did not take the report."
	case .NotFound:
		return "The server no longer has this message, or you can no longer read it."
	case .OwnMessage:
		return "You cannot report your own message."
	case .AlreadyReported:
		return "You already reported this, and that report is still open."
	case .TooMany:
		return fmt.tprintf(
			"You can report %d messages in an hour. Try again later.",
			common.MESSAGE_REPORTS_PER_HOUR,
		)
	case .TooManyOpen:
		return fmt.tprintf(
			"You have %d open reports, which is the most at a time. Try again once some of " +
			"them are closed.",
			common.MESSAGE_REPORTS_OPEN_MAX,
		)
	case .NoEvidence:
		return "The message was deleted, and the server could not verify your copy of it."
	}
	return "The server did not take the report."
}

// The confirmation in plain words: who will read what, and what nobody is told.
messageReportDialogText :: proc(
	kind: common.ReadMarkerKind,
	encrypted, hasFiles: bool,
	senderName: string,
	allocator := context.temp_allocator,
) -> string {
	builder := strings.builder_make(allocator)
	readers := "the server's admins"
	if kind == .Room {
		readers = "the server's admins and this room's moderators"
	}
	what := hasFiles ? "this message with its files" : "this message"
	fmt.sbprintf(
		&builder,
		"This sends %s, your name and your reason to %s. Nothing around the message is sent, " +
		"and %s is not told.",
		what,
		readers,
		common.nameInText(senderName),
	)
	if encrypted {
		strings.write_string(
			&builder,
			"\n\nThe message is encrypted. Your report hands over the key to this one message, " +
			"so from then on the server and everyone who handles reports can read it. All " +
			"other messages stay encrypted.",
		)
	}
	return strings.to_string(builder)
}

MessageReportDialogView :: struct {
	visible:      bool,
	serverID:     int,
	title:        string,
	text:         string,
	// Which version is shown, for a message that was edited: "Edit 2 · 2026-12-24 10:00 UTC".
	versionLabel: string,
	versionNote:  string,
	preview:      string, // Borrowed
	hasOlder:     bool,
	hasNewer:     bool,
	canReport:    bool,
	busy:         bool,
	filed:        bool, // Only Close is left
	status:       string,
	statusTone:   AdminStatusTone,
}

buildMessageReportDialogView :: proc(
	state: ^State,
	allocator := context.temp_allocator,
) -> (
	view: MessageReportDialogView,
) {
	dialog := &state.messageReportDialog
	if !dialog.open {
		return
	}
	source := &dialog.source
	view.visible = true
	view.serverID = source.serverID
	view.title = MESSAGE_REPORT_TITLE
	if dialog.filed {
		view.filed = true
		view.statusTone = .Success
		view.text = "Thank you. The report was filed. You are not told what becomes of it."
		if dialog.noHandler {
			view.statusTone = .Warning
			view.text = fmt.aprintf(
				"The report was filed, but for now nobody on this server can read it: %s is " +
				"its only admin. It is kept for an admin made later.",
				common.nameInText(dialog.senderName),
				allocator = allocator,
			)
		}
		return
	}
	messageFiles := 0
	selected := -1
	for version, index in source.versions {
		messageFiles = max(messageFiles, version.fileCount)
		if version.clientMessageID == dialog.selected {
			selected = index
		}
	}
	reportsFiles := selected >= 0 && source.versions[selected].fileCount > 0
	view.text = messageReportDialogText(
		source.kind,
		dialog.encrypted,
		reportsFiles,
		dialog.senderName,
		allocator,
	)
	if selected >= 0 {
		version := source.versions[selected]
		view.preview = version.text
		if len(version.text) == 0 && version.fileCount > 0 {
			view.preview = version.fileCount == 1 ? "(a file)" : "(files)"
		}
		view.hasOlder = selected > 0
		view.hasNewer = selected < len(source.versions) - 1
		view.canReport = true
		if len(source.versions) > 1 || version.editNumber > 0 || !source.complete {
			name := "Original"
			if version.editNumber > 0 {
				name = fmt.aprintf("Edit %d", version.editNumber, allocator = allocator)
			}
			view.versionLabel = fmt.aprintf(
				"%s · %s%s",
				name,
				attachmentRemovalTimeText(version.at, allocator),
				version.clientMessageID == source.shown ? " · what you see now" : "",
				allocator = allocator,
			)
			view.versionNote = "A report is about one version. Choose the one it should show."
			if messageFiles > 0 && !reportsFiles {
				view.versionNote =
					"A report is about one version. The message's files belong to the " +
					"original: choose that to report them."
			}
		}
	}
	facts, found := State_messageChangeFacts(
		state,
		source.serverID,
		source.kind,
		source.conversationID,
		source.messageID,
	)
	switch {
	case len(dialog.error) > 0:
		view.status = dialog.error
		view.statusTone = .Error
	case dialog.sent:
		view.status = MESSAGE_REPORT_WAITING_TEXT
		view.statusTone = .Pending
		view.busy = true
	case selected < 0 && !source.complete:
		view.status = MESSAGE_REPORT_EDIT_NOT_LOADED_TEXT
		view.statusTone = .Pending
	case selected < 0:
		view.status = MESSAGE_REPORT_NO_VERSION_TEXT
		view.statusTone = .Error
		view.hasOlder = len(source.versions) > 0
	case !found || facts.deleted:
		view.status = MESSAGE_REPORT_GONE_TEXT
		view.statusTone = .Warning
	}
	return
}

// ── The Reports page ─────────────────────────────────────────────

// What the page has open. note, closeError and error are owned.
MessageReportsPage :: struct {
	showClosed:      bool,
	// The open report whose Close report… form is shown, 0 for none.
	closing:         int,
	note:            [dynamic]u8,
	noteFocused:     bool,
	// The view scrolls the report and the form into view on its next frame.
	scrollTo:        bool,
	closeSent:       bool,
	closeError:      string,
	// Delete message… was clicked once on this report; the next click deletes.
	armedDelete:     int,
	// The message whose delete was sent last, for a refusal that names it, and its report.
	deletedMessage:  int,
	errorReport:     int,
	error:           string,
}

MessageReportsPage_deinit :: proc(page: ^MessageReportsPage) {
	wipeBuffer(&page.note)
	delete(page.note)
	delete(page.closeError)
	delete(page.error)
	page^ = {}
}

@(private = "file")
MessageReportsPage_clearForm :: proc(page: ^MessageReportsPage) {
	page.closing = 0
	wipeBuffer(&page.note)
	page.noteFocused = false
	page.closeSent = false
	delete(page.closeError)
	page.closeError = ""
}

// A report was closed, by this account or another: its form has nothing left to do.
MessageReportsPage_closed :: proc(page: ^MessageReportsPage, reportID: int) {
	if page.closing == reportID {
		MessageReportsPage_clearForm(page)
	}
	if page.armedDelete == reportID {
		page.armedDelete = 0
	}
}

@(private = "file")
MessageReportsPage_setError :: proc(page: ^MessageReportsPage, reportID: int, message: string) {
	delete(page.error)
	page.error = strings.clone(message)
	page.errorReport = reportID
}

// Open or Closed: shows that list, asking for it the first time.
State_showMessageReports :: proc(state: ^State, serverID: int, closed: bool) -> string {
	reports := State_messageReports(state, serverID)
	if reports == nil {
		return NOT_CONNECTED_MESSAGE
	}
	MessageReportsPage_clearForm(&reports.page)
	reports.page.armedDelete = 0
	reports.page.showClosed = closed
	if reports.lists[closed ? 1 : 0].loaded {
		return ""
	}
	return State_requestMessageReports(state, serverID, closed)
}

State_openMessageReportClose :: proc(state: ^State, serverID, reportID: int) {
	if reports := State_messageReports(state, serverID); reports != nil {
		MessageReportsPage_clearForm(&reports.page)
		reports.page.closing = reportID
		reports.page.scrollTo = true
	}
}

State_cancelMessageReportClose :: proc(state: ^State, serverID: int) {
	if reports := State_messageReports(state, serverID); reports != nil {
		MessageReportsPage_clearForm(&reports.page)
	}
}

State_submitMessageReportClose :: proc(state: ^State, serverID: int) {
	reports := State_messageReports(state, serverID)
	if reports == nil || reports.page.closing == 0 || reports.page.closeSent {
		return
	}
	page := &reports.page
	delete(page.closeError)
	page.closeError = ""
	errorMessage := State_closeMessageReport(
		state,
		serverID,
		page.closing,
		string(page.note[:]),
	)
	if len(errorMessage) > 0 {
		page.closeError = strings.clone(errorMessage)
		return
	}
	page.closeSent = true
}

// Delete message… and then Delete for everyone.
State_pressDeleteReportedMessage :: proc(state: ^State, serverID, reportID: int) {
	reports := State_messageReports(state, serverID)
	row, _ := State_messageReportRow(state, serverID, reportID)
	if reports == nil || row == nil {
		return
	}
	page := &reports.page
	if page.armedDelete != reportID {
		page.armedDelete = reportID
		MessageReportsPage_setError(page, 0, "")
		return
	}
	page.armedDelete = 0
	page.deletedMessage = row.entry.messageId
	errorMessage := State_deleteReportedMessage(state, serverID, reportID)
	MessageReportsPage_setError(page, reportID, errorMessage)
}

// A ServerProtocolError on serverID: a refused close stays in its form, a refused delete under
// its report. Any other one does not say what it refused, and may be the database being away
// (#276), so everything the reports wait for ends with it and can be tried again; an answer
// that comes after all is still taken.
State_messageReportsProtocolError :: proc(state: ^State, serverID: int, message: string) {
	reports := State_messageReports(state, serverID)
	if reports == nil {
		return
	}
	page := &reports.page
	switch message {
	case common.MESSAGE_REPORT_NOT_FOUND_MESSAGE,
	     common.MESSAGE_REPORT_CLOSED_MESSAGE,
	     common.MESSAGE_REPORT_NOTE_INVALID_MESSAGE:
		if page.closeSent {
			page.closeSent = false
			delete(page.closeError)
			page.closeError = strings.clone(message)
		}
	case:
		if page.deletedMessage > 0 && messageRefusalNames(message, page.deletedMessage) {
			page.deletedMessage = 0
			MessageReportsPage_setError(page, page.errorReport, message)
			return
		}
		dialog := &state.messageReportDialog
		if dialog.open && dialog.sent && dialog.source.serverID == serverID {
			MessageReportDialog_setError(dialog, message)
		}
		if page.closeSent {
			page.closeSent = false
			delete(page.closeError)
			page.closeError = strings.clone(message)
		}
		State_messageReportsFetchRefused(state, serverID, message)
	}
}

// One report as the page draws it. Strings are borrowed from State or in the view allocator.
MessageReportRowView :: struct {
	reportID:      int,
	place:         string, // "#general", "Direct message", "A deleted room"
	time:          string,
	people:        string, // "From bob · reported by carol"
	verdict:       string,
	verdictTone:   AdminStatusTone,
	showText:      bool, // Only for a verified report
	text:          string,
	version:       string, // "Sent 2026-12-24 10:00 UTC · deleted since"
	files:         []FileCardView,
	filesNote:     string,
	keptNote:      string, // Why files that the sender deleted or removed are still there
	reason:        string,
	closedText:    string, // "Closed by alice · 2026-12-24 11:00 UTC"
	note:          string,
	// Controls. An empty label is not drawn.
	close:         AdminControl,
	deleteMessage: AdminControl,
	deleteArmed:   bool,
	deleteWarning: string, // While armed, for a report that is not verified
	kick:          AdminControl,
	ban:           AdminControl,
	unban:         bool,
	removeFiles:   bool, // Admins: Remove… beside each file
	senderID:      int,
	closing:       bool,
	closeBusy:     bool,
	closeError:    string,
	error:         string,
}

MessageReportsView :: struct {
	visible:    bool,
	openCount:  int,
	showClosed: bool,
	loaded:     bool,
	pending:    bool, // A request is on its way
	waiting:    bool, // One goes out by itself soon
	error:      string, // Why the last request for this list was refused
	hasMore:    bool,
	rows:       []MessageReportRowView,
}

// The badge's text beside the page's heading. Temp.
messageReportsBadgeText :: proc(count: int) -> string {
	return fmt.tprintf("%d open", count)
}

// What this client found out, in a sentence.
messageReportVerdictText :: proc(
	row: MessageReportRow,
	senderName: string,
	pinCompared: bool,
	allocator := context.temp_allocator,
) -> (
	text: string,
	tone: AdminStatusTone,
) {
	senderName := common.nameInText(senderName)
	switch row.check {
	case .Pending:
		return fmt.aprintf("Checking: waiting for %s's key…", senderName, allocator = allocator),
			.Pending
	case .CannotCheck:
		return fmt.aprintf(
				"Cannot be checked: this client has no key of %s. The text is not shown.",
				senderName,
				allocator = allocator,
			),
			.Warning
	case .Verified:
		if row.device.state == .Removed {
			date := messageDeviceDate(row.device.removedAt)
			return fmt.aprintf(
					"Signed by a device that %s has removed%s%s. Somebody else may have used it.",
					senderName,
					len(date) > 0 ? " on " : "",
					date,
					allocator = allocator,
				),
				.Warning
		}
		if pinCompared {
			return fmt.aprintf("Verified: %s signed this.", senderName, allocator = allocator),
				.Success
		}
		return fmt.aprintf(
				"Verified: %s signed this. You have not compared keys with them.",
				senderName,
				allocator = allocator,
			),
			.Success
	case .NotVerified:
	}
	switch row.verdict {
	case .WrongKey:
		return fmt.aprintf(
				"Not verified: %s signed a message, but the key in this report does not open " +
				"it. What it says is unknown.",
				senderName,
				allocator = allocator,
			),
			.Error
	case .WrongVersion:
		return "Not verified: this is another version of the message than the report says.", .Error
	case .None, .NotSigned, .WaitingForLists, .Verified:
	}
	return fmt.aprintf(
			"Not verified: this does not carry %s's signature. It may be made up.",
			senderName,
			allocator = allocator,
		),
		.Error
}

buildMessageReportsView :: proc(
	state: ^State,
	serverID: int,
	allocator := context.temp_allocator,
) -> (
	view: MessageReportsView,
) {
	reports := State_messageReports(state, serverID)
	if reports == nil || !State_handlesMessageReports(state, serverID) {
		return
	}
	page := &reports.page
	list := &reports.lists[page.showClosed ? 1 : 0]
	fetch := reports.fetches[messageReportFetchKind(page.showClosed)]
	view.visible = true
	view.openCount = reports.openCount
	view.showClosed = page.showClosed
	view.loaded = list.loaded
	view.pending = fetch.unanswered > 0
	view.waiting = fetch.wanted
	view.error = list.error
	view.hasMore = list.hasMore
	isAdmin := State_isServerAdmin(state, serverID)
	rows := make([]MessageReportRowView, len(list.rows), allocator)
	for &held, index in list.rows {
		entry := &held.entry
		senderName := State_e2eeUserName(state, serverID, entry.senderId, allocator)
		row := MessageReportRowView {
			reportID   = entry.id,
			senderID   = entry.senderId,
			time       = attachmentRemovalTimeText(entry.reportedAt, allocator),
			reason     = entry.reason,
			note       = entry.note,
			text       = held.text,
			showText   = held.check == .Verified,
			closing    = page.closing == entry.id,
			closeBusy  = page.closing == entry.id && page.closeSent,
			closeError = page.closing == entry.id ? page.closeError : "",
			error      = page.errorReport == entry.id ? page.error : "",
		}
		switch {
		case entry.kind == .Direct:
			row.place = "Direct message"
		case len(entry.roomName) > 0:
			row.place = fmt.aprintf("#%s", common.nameInText(entry.roomName), allocator = allocator)
		case:
			row.place = "A deleted room"
		}
		reporterName := "a deleted account"
		if entry.reporterId > 0 {
			reporterName = State_e2eeUserName(state, serverID, entry.reporterId, allocator)
			if entry.reporterId == State_selfUserID(state, serverID) {
				reporterName = "you"
			}
		}
		row.people = fmt.aprintf(
			"From %s · reported by %s",
			common.nameInText(senderName),
			common.nameInText(reporterName),
			allocator = allocator,
		)
		info := State_e2eePeerKeyInfo(state, serverID, entry.senderId)
		row.verdict, row.verdictTone = messageReportVerdictText(
			held,
			senderName,
			info.verified,
			allocator,
		)
		isEdit := entry.clientMessageId != entry.originalClientMessageId
		row.version = fmt.aprintf(
			"%s %s%s",
			isEdit ? "Edited to this" : "Sent",
			attachmentRemovalTimeText(entry.versionAt, allocator),
			entry.messageDeleted ? " · deleted since" : "",
			allocator = allocator,
		)
		if held.filesChanged {
			row.filesNote = common.ATTACHMENT_LIST_CHANGED_MESSAGE
		} else {
			row.files = buildFileCardViews(
				state,
				serverID,
				entry.kind == .Direct ? .Direct : .Room,
				entry.kind == .Direct ? entry.senderId : entry.roomId,
				entry.messageId,
				held.files[:],
				allocator,
				reportID = entry.id,
			)
			row.removeFiles = isAdmin
			if kept := MessageReportRow_keptFiles(&held); !held.filesUnsure && kept != {} {
				row.keptNote =
					.MessageDeleted in kept \
					? MESSAGE_REPORT_FILES_KEPT_NOTE \
					: MESSAGE_REPORT_REMOVED_FILE_KEPT_NOTE
			}
		}
		if len(entry.closedAt) > 0 {
			closer := "a deleted account"
			if entry.closedById > 0 {
				closer = State_e2eeUserName(state, serverID, entry.closedById, allocator)
			}
			row.closedText = fmt.aprintf(
				"Closed by %s · %s",
				common.nameInText(closer),
				attachmentRemovalTimeText(entry.closedAt, allocator),
				allocator = allocator,
			)
		} else {
			row.close = {label = "Close report…", enabled = true}
		}
		if State_mayDeleteReportedMessage(state, serverID, entry^) {
			row.deleteArmed = page.armedDelete == entry.id
			row.deleteMessage = {
				label   = row.deleteArmed ? "Delete for everyone" : "Delete message…",
				enabled = true,
			}
			if row.deleteArmed && !row.showText {
				row.deleteWarning = MESSAGE_REPORT_UNVERIFIED_TEXT
			}
		}
		// As in the Members table: hidden without the permission, disabled with the reason for
		// somebody who does not rank below this account.
		if controls, known := buildAdminUserControls(state, serverID, entry.senderId); known {
			row.kick = controls.kick
			row.ban = controls.ban
			row.unban = !controls.banning
		}
		rows[index] = row
	}
	view.rows = rows
	return
}

State_messageReportUIDeinit :: proc(state: ^State) {
	MessageReportDialog_deinit(&state.messageReportDialog)
}
