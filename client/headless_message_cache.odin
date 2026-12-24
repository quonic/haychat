package client

// The message cache in the harness (#85; docs/testing-harness.md "Message Cache"): cache-stats
// asks for what a conversation's file holds, and message_cache events say when a file was read,
// with what was wrong with it, and when one could not be written.

import "../common"
import "core:strings"

HeadlessMessageCacheJSON :: struct {
	event:          string,
	// "loaded", "stats" or "write-failed".
	action:         string,
	serverID:       int,
	kind:           string, // "room" or "dm"
	conversationID: int,
	// What was wrong with the file when it was read, joined with commas: short, other-file,
	// records, unreadable, missing.
	damage:         string,
	reason:         string, // write-failed
	stats:          Maybe(HeadlessMessageCacheStatsJSON),
}

HeadlessMessageCacheStatsJSON :: struct {
	usable:   bool, // false: a newer client's file, or no storage key
	messages: int,
	edits:    int,
	hidden:   int, // gone from the server; erased a week after that was noticed
	erased:   int,
	records:  int,
	bytes:    int,
	fileID:   string, // "" without a file
}

HeadlessCacheStatsJSON :: struct {
	ok:             bool,
	cmd:            string,
	serverID:       int,
	kind:           string,
	conversationID: int,
}

@(private = "file", rodata)
DAMAGE_NAMES := [MessageCacheDamageKind]string {
	.Short      = "short",
	.OtherFile  = "other-file",
	.Records    = "records",
	.Unreadable = "unreadable",
	.Missing    = "missing",
}

@(private = "file")
headlessCacheKindName :: proc(kind: MessageCacheConversationKind) -> string {
	return "room" if kind == .Room else "dm"
}

@(private = "file")
headlessTempHex :: proc(data: []u8) -> string {
	context.allocator = context.temp_allocator
	return common.encodeBytesToHex(data)
}

// Reads the conversation's file when that did not happen yet; the answer is a message_cache
// event with action "stats", once everything cached before is on the disk.
headlessCommandCacheStats :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	usage :: "usage: cache-stats room|dm ID"
	kind: MessageCacheConversationKind
	switch command.args[0] {
	case "room":
		kind = .Room
	case "dm":
		kind = .Direct
	case:
		headlessWriteError(harness, command.name, usage)
		return
	}
	id, idOK := headlessParseNumber(command.args[1])
	if !idOK || id <= 0 {
		headlessWriteError(harness, command.name, usage)
		return
	}
	state := &harness.state
	serverID := state.selected_server_id
	conversation := State_messageCacheConversation(state, serverID, kind, id)
	if conversation == nil {
		headlessWriteError(harness, command.name, "nothing is cached for this profile and server")
		return
	}
	MessageCacheWorker_requestStats(state.messageCache.worker, conversation)
	headlessWriteJSON(
		harness,
		HeadlessCacheStatsJSON {
			ok = true,
			cmd = command.name,
			serverID = serverID,
			kind = headlessCacheKindName(kind),
			conversationID = id,
		},
	)
}

headlessWriteMessageCacheNotes :: proc(harness: ^HeadlessHarness) {
	state := &harness.state
	for note in state.messageCache.notes {
		names := make([dynamic]string, context.temp_allocator)
		damage := note.kind == .Stats ? note.stats.damage : note.damage
		for kind in damage {
			append(&names, DAMAGE_NAMES[kind])
		}
		line := HeadlessMessageCacheJSON {
			event          = HEADLESS_EVENT_NAMES[.MessageCache],
			kind           = headlessCacheKindName(note.key.kind),
			conversationID = note.key.id,
			damage         = strings.join(names[:], ",", context.temp_allocator),
			reason         = note.reason,
		}
		for server in state.e2ee {
			if server.store.loaded && server.store.serverPublicKey == note.key.serverKey {
				line.serverID = server.serverID
				break
			}
		}
		#partial switch note.kind {
		case .Loaded:
			line.action = "loaded"
		case .WriteFailed:
			line.action = "write-failed"
		case .Stats:
			line.action = "stats"
			stats := HeadlessMessageCacheStatsJSON {
				usable   = note.stats.state == .Ready,
				messages = note.stats.counts.messages,
				edits    = note.stats.counts.edits,
				hidden   = note.stats.counts.hidden,
				erased   = note.stats.counts.erased,
				records  = int(note.stats.records),
				bytes    = int(note.stats.bytes),
			}
			if fileID := note.stats.fileID; fileID != {} {
				stats.fileID = headlessTempHex(fileID[:])
			}
			line.stats = stats
		}
		headlessWriteJSON(harness, line)
		headlessRecordEvent(harness, .MessageCache)
	}
	clear(&state.messageCache.notes)
}
