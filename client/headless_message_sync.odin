package client

import "../common"

// Message sync in the harness (#85; docs/testing-harness.md "Message Sync"): sync-status says how
// far this client is in each encrypted conversation of the selected server.

HeadlessSyncStatusJSON :: struct {
	ok:              bool,
	cmd:             string,
	serverID:        int,
	// false: not signed in, or without a message cache, a key store or a server that names its
	// history.
	on:              bool,
	// Everything the server said it has is on the disk, or was given up on.
	complete:        bool,
	historyID:       string,
	signedInSeconds: i64,
	directCursor:    int,
	pages:           int, // Answers with items
	items:           int,
	fullPages:       int, // History pages that had to be asked for again with their sealed bytes
	refused:         int, // Cursors that were not written, because something before them was not
	restarts:        int,
	marksSent:       int, // Messages with marks
	conversations:   []HeadlessSyncConversationJSON,
}

HeadlessSyncConversationJSON :: struct {
	kind:       string, // "room" or "dm"
	id:         int,
	latest:     int, // The newest item, as far as this client was told
	cursor:     int, // On the disk
	mark:       int, // On the disk
	toldMark:   int, // What the server was told in this session, -1 for nothing yet
	waiting:    int, // Items that wait for a key, a member log, a sender or a device
	leftBehind: int, // Items that this client gave up on
}

headlessCommandSyncStatus :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	context.allocator = context.temp_allocator
	state := &harness.state
	status := HeadlessSyncStatusJSON {
		ok       = true,
		cmd      = command.name,
		serverID = state.selected_server_id,
	}
	serverSync := State_messageSync(state, state.selected_server_id)
	if serverSync == nil {
		headlessWriteJSON(harness, status)
		return
	}
	status.on = serverSync.isOn
	status.complete = ServerMessageSync_isComplete(serverSync)
	status.historyID = common.encodeBytesToHex(serverSync.historyID[:])
	status.pages = serverSync.stats.pages
	status.items = serverSync.stats.items
	status.fullPages = serverSync.stats.fullPages
	status.refused = serverSync.stats.refused
	status.restarts = serverSync.stats.restarts
	status.marksSent = serverSync.stats.marksSent
	if index := State_e2eeServerIndex(state^, serverSync.serverID); index >= 0 {
		status.signedInSeconds = state.e2ee[index].store.sync.signedInSeconds
		status.directCursor = state.e2ee[index].store.sync.directCursor
	}
	conversations := make([]HeadlessSyncConversationJSON, len(serverSync.conversations))
	for conversation, index in serverSync.conversations {
		line := &conversations[index]
		line^ = {
			kind     = conversation.kind == .Room ? "room" : "dm",
			id       = conversation.id,
			latest   = conversation.latest,
			cursor   = conversation.flushed,
			mark     = conversation.flushedMark,
			toldMark = conversation.toldMark,
		}
		for open in conversation.open {
			line.waiting += open.leftBehind ? 0 : 1
		}
		for entry in conversation.leftBehind {
			line.leftBehind += entry.count
		}
	}
	status.conversations = conversations
	headlessWriteJSON(harness, status)
}
