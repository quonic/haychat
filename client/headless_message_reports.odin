package client

import "../common"
import "core:strings"

// The harness side of message reports (protocol 48, #267, message_reports.odin): msg-report files
// one, reports, report-close, report-delete and report-download are a handler's. Every event is
// printed after State applied it, so a report's check and content are what this client found out
// by itself, never the server's word.

HEADLESS_REPORT_STATUS_NAMES := [common.MessageReportStatus]string {
	.Unknown         = "unknown",
	.Filed           = "filed",
	.Invalid         = "invalid",
	.NotFound        = "not_found",
	.OwnMessage      = "own_message",
	.AlreadyReported = "already_reported",
	.TooMany         = "too_many",
	.TooManyOpen     = "too_many_open",
	.NoEvidence      = "no_evidence",
}

HEADLESS_REPORT_CHECK_NAMES := [MessageReportCheck]string {
	.Pending     = "pending",
	.Verified    = "verified",
	.NotVerified = "not_verified",
	.CannotCheck = "cannot_check",
}

HEADLESS_REPORT_VERDICT_NAMES := [common.MessageReportVerdict]string {
	.None            = "none",
	.Verified        = "verified",
	.WaitingForLists = "waiting_for_lists",
	.NotSigned       = "not_signed",
	.WrongKey        = "wrong_key",
	.WrongVersion    = "wrong_version",
}

HeadlessReportRequestJSON :: struct {
	ok:             bool,
	cmd:            string,
	serverID:       int,
	kind:           string,
	conversationID: int,
	messageID:      int,
	// The number of the edit reported, 0 for the original, and whether a key went with it.
	edit:           int,
	encrypted:      bool,
	reportID:       int,
	// report-download: the transfer, for attachment_done.
	id:             int,
}

// message_report_result: the server's answer to msg-report. noHandler: filed, but nobody can read
// it as things are.
HeadlessReportResultJSON :: struct {
	event:          string,
	serverID:       int,
	kind:           string,
	conversationID: int,
	messageID:      int,
	status:         string,
	noHandler:      bool,
}

HeadlessReportFileJSON :: struct {
	index:     int,
	name:      string,
	mediaType: string,
	size:      u64,
	removed:   bool,
}

// One report. content and files are empty unless check is "verified"; verdict says why a report
// is "not_verified".
HeadlessReportJSON :: struct {
	id:             int,
	kind:           string,
	roomID:         int,
	roomName:       string,
	senderID:       int,
	recipientID:    int,
	messageID:      int,
	edited:         bool,
	encrypted:      bool,
	messageDeleted: bool,
	check:          string,
	verdict:        string,
	device:         string `json:"device,omitempty"`, // Protocol 54: headlessDeviceName
	content:        string,
	files:          []HeadlessReportFileJSON,
	filesChanged:   bool,
	reporterID:     int,
	reason:         string,
	reportedAt:     string,
	closedByID:     int,
	closedAt:       string,
	note:           string,
}

// message_reports: every report of the open or the closed list this client holds after a page
// arrived, newest first.
HeadlessReportsJSON :: struct {
	event:     string,
	serverID:  int,
	closed:    bool,
	beforeID:  int,
	hasMore:   bool,
	openCount: int,
	reports:   []HeadlessReportJSON,
}

// message_report_count: how many open reports this account handles, asked for when it signs in
// and whenever what it handles changes.
HeadlessReportCountJSON :: struct {
	event:     string,
	serverID:  int,
	openCount: int,
}

// message_report_checked: a report that was "pending" once its sender's key arrived.
HeadlessReportCheckedJSON :: struct {
	event:    string,
	serverID: int,
	report:   HeadlessReportJSON,
}

// message_report_changed: a report this account handles was filed (closed false) or closed. Its
// note comes with the closed list.
HeadlessReportChangedJSON :: struct {
	event:      string,
	serverID:   int,
	reportID:   int,
	closed:     bool,
	closedByID: int,
	openCount:  int,
}

@(private = "file")
headlessReportKindName :: proc(kind: common.MessageEditsKind) -> string {
	return kind == .Room ? "room" : "dm"
}

// A held report, borrowed from State or the temporary allocator.
@(private = "file")
headlessReport :: proc(row: ^MessageReportRow) -> HeadlessReportJSON {
	entry := &row.entry
	files := make([]HeadlessReportFileJSON, len(row.files), context.temp_allocator)
	for file, index in row.files {
		files[index] = {index, file.name, file.mediaType, file.fileSize, file.removed}
	}
	return HeadlessReportJSON {
		id = entry.id,
		kind = headlessReportKindName(entry.kind),
		roomID = entry.roomId,
		roomName = entry.roomName,
		senderID = entry.senderId,
		recipientID = entry.recipientId,
		messageID = entry.messageId,
		edited = entry.clientMessageId != entry.originalClientMessageId,
		encrypted = len(entry.sealed) > 0,
		messageDeleted = entry.messageDeleted,
		check = HEADLESS_REPORT_CHECK_NAMES[row.check],
		verdict = HEADLESS_REPORT_VERDICT_NAMES[row.verdict],
		device = headlessDeviceName(row.device),
		content = row.text,
		files = files,
		filesChanged = row.filesChanged,
		reporterID = entry.reporterId,
		reason = entry.reason,
		reportedAt = entry.reportedAt,
		closedByID = entry.closedById,
		closedAt = entry.closedAt,
		note = entry.note,
	}
}

// Prints the event State just applied.
headlessWriteMessageReportEvent :: proc(
	harness: ^HeadlessHarness,
	event: ^ClientTransportRuntimeEvent,
) {
	state := &harness.state
	reports := State_messageReports(state, event.serverID)
	openCount := reports != nil ? reports.openCount : 0
	#partial switch event.kind {
	case .MessageReportResult:
		result := event.messageReportResult
		headlessWriteJSON(
			harness,
			HeadlessReportResultJSON {
				event = HEADLESS_EVENT_NAMES[.MessageReportResult],
				serverID = event.serverID,
				kind = headlessReportKindName(result.kind),
				conversationID = result.conversationId,
				messageID = result.messageId,
				status = HEADLESS_REPORT_STATUS_NAMES[result.status],
				noHandler = result.noHandler,
			},
		)
		headlessRecordEvent(harness, .MessageReportResult)
	case .MessageReportsReceived:
		page := event.messageReports
		if page.countOnly {
			headlessWriteJSON(
				harness,
				HeadlessReportCountJSON {
					event = HEADLESS_EVENT_NAMES[.MessageReportCount],
					serverID = event.serverID,
					openCount = openCount,
				},
			)
			headlessRecordEvent(harness, .MessageReportCount)
			return
		}
		rows: []HeadlessReportJSON
		hasMore := false
		if reports != nil {
			list := &reports.lists[page.closed ? 1 : 0]
			hasMore = list.hasMore
			rows = make([]HeadlessReportJSON, len(list.rows), context.temp_allocator)
			for &row, index in list.rows {
				rows[index] = headlessReport(&row)
			}
		}
		headlessWriteJSON(
			harness,
			HeadlessReportsJSON {
				event = HEADLESS_EVENT_NAMES[.MessageReports],
				serverID = event.serverID,
				closed = page.closed,
				beforeID = page.beforeId,
				hasMore = hasMore,
				openCount = openCount,
				reports = rows,
			},
		)
		headlessRecordEvent(harness, .MessageReports)
	case .MessageReportChanged:
		change := event.messageReportChanged
		headlessWriteJSON(
			harness,
			HeadlessReportChangedJSON {
				event = HEADLESS_EVENT_NAMES[.MessageReportChanged],
				serverID = event.serverID,
				reportID = change.reportId,
				closed = change.closed,
				closedByID = change.closedById,
				openCount = openCount,
			},
		)
		headlessRecordEvent(harness, .MessageReportChanged)
	}
}

// After every event: the reports whose check it settled.
headlessWriteSettledReports :: proc(harness: ^HeadlessHarness, serverID: int) {
	reports := State_messageReports(&harness.state, serverID)
	if reports == nil {
		return
	}
	for &list in reports.lists {
		for &row in list.rows {
			if !row.settledLate {
				continue
			}
			row.settledLate = false
			headlessWriteJSON(
				harness,
				HeadlessReportCheckedJSON {
					event = HEADLESS_EVENT_NAMES[.MessageReportChecked],
					serverID = serverID,
					report = headlessReport(&row),
				},
			)
			headlessRecordEvent(harness, .MessageReportChecked)
		}
	}
}

// The options in front of msg-report's reason: --original or --edit N (the version shown without
// one), and --forge-key.
@(private = "file")
headlessReportOptions :: proc(
	text: string,
) -> (
	edit: int, // -1 for the version shown, 0 for the original
	forgeKey: bool,
	reason: string,
	ok: bool,
) {
	edit = -1
	reason = strings.trim_space(text)
	for strings.has_prefix(reason, "--") {
		end := strings.index_byte(reason, ' ')
		option := end < 0 ? reason : reason[:end]
		reason = end < 0 ? "" : strings.trim_left_space(reason[end:])
		switch option {
		case "--original":
			edit = 0
		case "--forge-key":
			forgeKey = true
		case "--edit":
			numberEnd := strings.index_byte(reason, ' ')
			number := numberEnd < 0 ? reason : reason[:numberEnd]
			reason = numberEnd < 0 ? "" : strings.trim_left_space(reason[numberEnd:])
			value, valueOK := headlessParseNumber(number)
			if !valueOK || value <= 0 {
				return edit, forgeKey, reason, false
			}
			edit = value
		case:
			return edit, forgeKey, reason, false
		}
	}
	return edit, forgeKey, reason, true
}

// msg-report room|dm ID MESSAGE_ID [--original|--edit N] [--forge-key] [REASON...]
headlessCommandMessageReport :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	usage :=
		"usage: msg-report room|dm ID MESSAGE_ID [--original|--edit N] [--forge-key] [REASON...]"
	kind := common.ReadMarkerKind.Room
	kindOK := command.args[0] == "room" || command.args[0] == "dm"
	if command.args[0] == "dm" {
		kind = .Direct
	}
	conversationID, conversationOK := headlessParseNumber(command.args[1])
	messageID, messageOK := headlessParseNumber(command.args[2])
	edit, forgeKey, reason, optionsOK := headlessReportOptions(
		command.argCount > 3 ? command.args[3] : "",
	)
	if !kindOK ||
	   !conversationOK ||
	   !messageOK ||
	   !optionsOK ||
	   conversationID <= 0 ||
	   messageID <= 0 {
		headlessWriteError(harness, command.name, usage)
		return
	}
	state := &harness.state
	serverID := state.selected_server_id
	source, errorMessage := State_messageReportSource(
		state,
		serverID,
		kind,
		conversationID,
		messageID,
	)
	defer MessageReportSource_deinit(&source)
	if len(errorMessage) > 0 {
		headlessWriteError(harness, command.name, errorMessage)
		return
	}
	selected := source.shown
	if edit >= 0 {
		selected = {}
		for version in source.versions {
			if version.editNumber == edit {
				selected = version.clientMessageID
			}
		}
	}
	version := MessageReportSource_version(&source, selected)
	errorMessage = State_reportMessage(state, &source, selected, reason, forgeKey)
	if len(errorMessage) > 0 {
		headlessWriteError(harness, command.name, errorMessage)
		return
	}
	headlessWriteJSON(
		harness,
		HeadlessReportRequestJSON {
			ok = true,
			cmd = command.name,
			serverID = serverID,
			kind = headlessReportKindName(messageEditsKindOf(kind)),
			conversationID = conversationID,
			messageID = messageID,
			edit = version.editNumber,
			encrypted = len(version.sealed) > 0,
		},
	)
}

@(private = "file")
headlessWriteReportRequest :: proc(
	harness: ^HeadlessHarness,
	command: ^HeadlessParsedCommand,
	errorMessage: string,
	reportID := 0,
	transferID := 0,
) {
	if len(errorMessage) > 0 {
		headlessWriteError(harness, command.name, errorMessage)
		return
	}
	headlessWriteJSON(
		harness,
		HeadlessReportRequestJSON {
			ok = true,
			cmd = command.name,
			serverID = harness.state.selected_server_id,
			reportID = reportID,
			id = transferID,
		},
	)
}

// reports [open|closed] [BEFORE_ID]
headlessCommandReports :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	closed := command.argCount > 0 && command.args[0] == "closed"
	beforeID, beforeOK := 0, true
	if command.argCount > 1 {
		beforeID, beforeOK = headlessParseNumber(command.args[1])
	}
	if !beforeOK || (command.argCount > 0 && !closed && command.args[0] != "open") {
		headlessWriteError(harness, command.name, "usage: reports [open|closed] [BEFORE_ID]")
		return
	}
	state := &harness.state
	headlessWriteReportRequest(
		harness,
		command,
		State_requestMessageReports(state, state.selected_server_id, closed, beforeID),
	)
}

// report-close REPORT_ID [NOTE...]
headlessCommandReportClose :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	reportID, ok := headlessParseNumber(command.args[0])
	if !ok || reportID <= 0 {
		headlessWriteError(harness, command.name, "usage: report-close REPORT_ID [NOTE...]")
		return
	}
	note := command.argCount > 1 ? command.args[1] : ""
	state := &harness.state
	headlessWriteReportRequest(
		harness,
		command,
		State_closeMessageReport(state, state.selected_server_id, reportID, note),
		reportID,
	)
}

// report-delete REPORT_ID
headlessCommandReportDelete :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	reportID, ok := headlessParseNumber(command.args[0])
	if !ok || reportID <= 0 {
		headlessWriteError(harness, command.name, "usage: report-delete REPORT_ID")
		return
	}
	state := &harness.state
	headlessWriteReportRequest(
		harness,
		command,
		State_deleteReportedMessage(state, state.selected_server_id, reportID),
		reportID,
	)
}

// report-download REPORT_ID INDEX OUT...
headlessCommandReportDownload :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	reportID, reportOK := headlessParseNumber(command.args[0])
	index, indexOK := headlessParseNumber(command.args[1])
	path := strings.trim_space(command.args[2])
	if !reportOK || !indexOK || reportID <= 0 || len(path) == 0 {
		headlessWriteError(
			harness,
			command.name,
			"usage: report-download REPORT_ID INDEX OUT...",
		)
		return
	}
	if headlessTransferWorker(harness, command) == nil {
		return
	}
	state := &harness.state
	transferID, errorMessage := State_downloadMessageReportFile(
		state,
		state.selected_server_id,
		reportID,
		index,
		path,
	)
	headlessWriteReportRequest(harness, command, errorMessage, reportID, transferID)
}
