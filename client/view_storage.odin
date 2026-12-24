package client

import "../common"
import "core:fmt"
import "core:strings"
import "ui"

// Settings → Storage (#85, design 4.7): how much the message cache keeps of each server, also of
// servers that are no longer in the list, and deleting it.
//
// Widget IDs, for the UI script: storage-delete, storage-delete-confirm and storage-delete-cancel,
// each with the row's number.

STORAGE_INTRO ::
	"HayChat keeps the encrypted messages you have seen on this device. Conversations open " +
	"without verifying them again, and nobody can change afterwards what you have read."
STORAGE_DISK_NOTE ::
	"The files are encrypted, but their key is on this device too: whoever gets the whole disk " +
	"can read them. Encrypt the disk if that worries you."
STORAGE_OFF_NOTE :: "Messages are not kept on this device."
STORAGE_EMPTY_NOTE :: "No messages are kept on this device yet."
STORAGE_DELETE_LABEL :: "Delete messages from this device…"
STORAGE_CONFIRM_TEXT ::
	"Their messages stay on the server, and come back here when you open the conversations again."

StorageForm :: struct {
	confirming: string, // The fingerprint whose deletion waits for its confirmation; owned
	contentH:   f32,
}

StorageForm_deinit :: proc(form: ^StorageForm) {
	delete(form.confirming)
	form^ = {}
}

// Asks for the sizes on the disk again; the last ones stay on screen until they are there.
State_messageCacheRequestUsage :: proc(state: ^State) {
	if worker := State_messageCacheWorker(state); worker != nil {
		MessageCacheWorker_requestUsage(worker)
	}
}

// A file was written: the sizes on screen are out of date.
State_storageFilesChanged :: proc(state: ^State) {
	if state.settingsOpen && (state.settings.tab == .Storage || state.settings.tab == .Keys) {
		State_messageCacheRequestUsage(state)
	}
}

// Delete messages from this device…, for one server's fingerprint.
State_storageAskDelete :: proc(state: ^State, fingerprint: string) {
	form := &state.storage
	delete(form.confirming)
	form.confirming = strings.clone(fingerprint)
}

State_storageCancelDelete :: proc(state: ^State) {
	delete(state.storage.confirming)
	state.storage.confirming = ""
}

State_storageConfirmDelete :: proc(state: ^State) {
	form := &state.storage
	if len(form.confirming) == 0 {
		return
	}
	State_messageCacheDeleteServer(state, form.confirming)
	State_storageCancelDelete(state)
}

// The names of the listed servers with fingerprint (temp-allocated), or what an unlisted one is
// called, for a sentence.
@(private = "file")
storageServerName :: proc(state: ^State, fingerprint: string) -> string {
	names := make([dynamic]string, context.temp_allocator)
	for server in state.config.servers {
		if server.pinned_server_fingerprint == fingerprint {
			append(&names, server.name)
		}
	}
	if len(names) == 0 {
		return fmt.tprintf("A server that is not in your list (%s…)", fingerprint[:8])
	}
	return common.namesInText(names[:])
}

// What removing serverID from the list deletes with it, for its confirmation: "" when nothing is
// kept, or when another server in the list has the same key and with it the same files.
// Temp-allocated.
State_messageCacheRemovalSize :: proc(state: ^State, serverID: int) -> string {
	server, ok := State_serverConfig(state, serverID)
	if !ok || !State_messageCacheGoesWithServer(state, serverID) {
		return ""
	}
	for usage in state.messageCache.usage {
		if usage.fingerprint == server.pinned_server_fingerprint {
			return attachmentSizeText(u64(usage.bytes))
		}
	}
	return ""
}

// Whether the messages of serverID are deleted when it is removed from the list.
State_messageCacheGoesWithServer :: proc(state: ^State, serverID: int) -> bool {
	server, ok := State_serverConfig(state, serverID)
	if !ok || len(state.messageCacheDir) == 0 || len(server.pinned_server_fingerprint) == 0 {
		return false
	}
	for other in state.config.servers {
		if other.id != serverID &&
		   other.pinned_server_fingerprint == server.pinned_server_fingerprint {
			return false
		}
	}
	return true
}

@(private = "file")
StorageAction :: enum u8 {
	None,
	Ask,
	Confirm,
	Cancel,
}

viewStorage :: proc(state: ^State, ctx: ^ui.Context, area: ui.Rect) {
	form := &state.storage
	cache := &state.messageCache
	scrollID := ui.idOf("settings-storage")
	offset := ui.scrollBegin(ctx, scrollID, area, form.contentH)
	column := ui.Rect{area.x, area.y - offset, area.w - ui.dp(ctx, 12), max(f32(1e6), area.h)}
	top := column.y
	labelGap := ui.dp(ctx, SETTINGS_LABEL_GAP)
	sectionGap := ui.dp(ctx, SETTINGS_SECTION_GAP)
	_ = ui.cutTop(&column, labelGap)
	serverSettingsLabel(ctx, &column, "Messages on this device")
	action := StorageAction.None
	actionFingerprint := ""
	if len(state.messageCacheDir) == 0 {
		serverSettingsWrapped(ctx, &column, STORAGE_OFF_NOTE, ctx.theme.fgMuted)
	} else {
		serverSettingsWrapped(ctx, &column, STORAGE_INTRO, ctx.theme.fgMuted)
		_ = ui.cutTop(&column, labelGap)
		serverSettingsWrapped(ctx, &column, STORAGE_DISK_NOTE, ctx.theme.fgMuted)
		_ = ui.cutTop(&column, sectionGap)
		if cache.usageLoaded && len(cache.usage) == 0 {
			serverSettingsWrapped(ctx, &column, STORAGE_EMPTY_NOTE, ctx.theme.fgMuted)
		}
		for usage, index in cache.usage {
			rowAction := viewStorageServer(state, ctx, &column, usage, index)
			if rowAction != .None {
				action, actionFingerprint = rowAction, usage.fingerprint
			}
			_ = ui.cutTop(&column, sectionGap)
		}
	}
	contentH := column.y + sectionGap - top
	ui.scrollEnd(ctx, scrollID, area)
	if contentH != form.contentH {
		form.contentH = contentH
		ui.requestFrame(ctx)
	}

	switch action {
	case .None:
		return
	case .Ask:
		State_storageAskDelete(state, actionFingerprint)
	case .Confirm:
		State_storageConfirmDelete(state)
	case .Cancel:
		State_storageCancelDelete(state)
	}
	ui.requestFrame(ctx)
}

@(private = "file")
viewStorageServer :: proc(
	state: ^State,
	ctx: ^ui.Context,
	column: ^ui.Rect,
	usage: MessageCacheUsage,
	index: int,
) -> (
	action: StorageAction,
) {
	buttonH := ui.dp(ctx, ROW_HEIGHT + 4)
	size := attachmentSizeText(u64(usage.bytes))
	title := fmt.tprintf("%s: %s", storageServerName(state, usage.fingerprint), size)
	serverSettingsWrapped(ctx, column, title, ctx.theme.fg)
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	if state.storage.confirming != usage.fingerprint {
		row := ui.cutTop(column, buttonH)
		id := ui.idOf("storage-delete", index)
		if serverSettingsButton(ctx, &row, id, STORAGE_DELETE_LABEL, .Danger) {
			action = .Ask
		}
		return
	}
	serverSettingsWrapped(ctx, column, STORAGE_CONFIRM_TEXT, ctx.theme.warning)
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	row := ui.cutTop(column, buttonH)
	confirmID := ui.idOf("storage-delete-confirm", index)
	confirmText := fmt.tprintf("Delete %s", size)
	if serverSettingsButton(ctx, &row, confirmID, confirmText, .DangerArmed) {
		action = .Confirm
	}
	if serverSettingsButton(ctx, &row, ui.idOf("storage-delete-cancel", index), "Cancel", .Plain) {
		action = .Cancel
	}
	return
}
