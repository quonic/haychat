package client

// The attachments UI (attachments plan F4, D18, D19, D22): composer chips, the send gate, file
// cards' saves, the Remove attachment confirmation and Admin → Storage. Everything here is State
// and pure view models; the drawing is in view_attachments.odin and the native dialogs in
// file_dialog.odin.
//
// - Composer: State_composerAddFile starts an upload for the conversation on screen (refused at
//   once, as a failed chip with the reason, when it is too large or over the quota) and adds a
//   ComposerFile chip; State_pollTransfers moves the transfer worker's events onto the chips
//   (progress, done, the error), and State_composerRemoveFile cancels an upload or forgets a
//   finished one (the server sweeps the unbound blob). State_composerSend sends the draft with
//   the chips' blob IDs, refused with the gate's reason while an upload runs, failed, or was
//   made with other encryption than the conversation now has (the DM "Send without encryption"
//   switch); the chips go once the message went out or was queued, and come back
//   (State_composerReturnFiles) with a message the server refused or a queue that could not be
//   sent. A failed chip offers Retry (#140, State_composerRetryFile) where that can help
//   (attachmentUploadRetry). A photo goes without its details (#287) and its chip says so; one
//   whose details cannot be found is not sent until the user attaches it as it is. When a room
//   stops taking files, or the account leaves it, or its server is removed, the chips follow
//   (State_composerRoomsChanged, State_attachmentsForgetServer); while the composer itself is
//   replaced by a note they stay in view, without Send.
// - Pictures (#142): where they can be shown, a picture has a row of its own in a card's place
//   (FileCardView.picture, picture_show.odin), with the card's save and menu.
// - File cards: buildFileCardViews draws a message's files from State_messageFiles and the
//   save each one has (AttachmentSave): Save… asks where (State_beginAttachmentSave, then the
//   dialog's answer State_attachmentSaveChosen), the download goes through PATH.part and is
//   checked, and the card shows its progress, Cancel, "Saved as NAME" or the failure. The
//   last two go once the user has seen them and leaves the conversation
//   (State_settleAttachmentSaves).
// - Remove attachment (admins): State_openAttachmentRemoveDialog opens a confirmation with an
//   optional reason; its answer is State.adminRequest (action RemoveAttachment, blobID).
// - Admin → Storage: buildAdminStorageView from State_attachmentUsage, names from the user list.
// - Removed files (protocol 29, #138; admins): buildAttachmentRemovalsView from
//   State_attachmentRemovals, newest first, with Load more while the server has older entries.
//
// The client never runs a file and never hands one to another program (D19, as #142's P7 has it):
// there is no Open button. Pictures are decoded in a process of their own.

import "../common"
import "base:runtime"
import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"
import "core:time/datetime"
import "core:unicode/utf8"
import "picture"

ATTACHMENT_UNAVAILABLE_TEXT :: "Attachment unavailable"
ATTACHMENT_FILES_MAX_TEXT :: "A message can carry at most 4 files"
ATTACHMENT_RETURNED_GONE_TEXT :: "This file can no longer be sent; attach it again"
ATTACHMENT_RETURNED_REFUSED_TEXT :: "Could not be sent with the message"
ATTACHMENT_SAVE_CHOOSING_TEXT :: "Choose where to save it…"
// How long a failed save's reason has been on screen before leaving its conversation drops it.
ATTACHMENT_SAVE_ERROR_MIN_MS :: 10_000
ATTACHMENT_REMOVE_TITLE :: "Remove attachment"
ATTACHMENT_REMOVE_KEPT_FILE_TEXT ::
	"For everybody else it is gone already, and only those who handle a report about the message " +
	"can still save it."
// An upload this client ended because files are no longer allowed in the room.
ATTACHMENT_UPLOAD_STOPPED_TEXT :: "The upload was stopped"
// Photos without their details (#287): the chip of one whose details could not be found (short,
// to fit beside its button), the button, and what the composer and the tooltips say.
PHOTO_DETAILS_KEPT_BACK_TEXT :: "Not cleaned"
PHOTO_ATTACH_AS_IS_TEXT :: "Attach as is"
PHOTO_ATTACH_AS_IS_TOOLTIP ::
	"Upload the photo with everything it says about where, when and with what it was taken"
PHOTO_DETAILS_GATE_TEXT ::
	"Details could not be removed from a photo: attach it as it is, or remove it"
PHOTO_DETAILS_REMOVED_TOOLTIP ::
	"Sent without its location and camera details. The file on your disk is unchanged."

// ── Composer chips ───────────────────────────────────────────────

ComposerFileStatus :: enum u8 {
	Uploading,
	Ready, // uploaded; the message can name it
	Failed, // refused before the upload or failed during it (error says why)
}

// What the button on a failed file does (#140), Retry but for AsItIs. It is decided when the
// upload fails, from the reason (attachmentUploadRetry).
ComposerFileRetry :: enum u8 {
	No, // trying again would end the same way
	Again, // a new upload of the same path
	Resume, // the transfer is whole: go on where the server stopped acknowledging it (D9)
	AsItIs, // a photo whose details could not be found (#287): upload it with them
}

// One file in a conversation's draft. name, path and error are owned.
ComposerFile :: struct {
	serverID:   int,
	roomID:     int, // a room's draft, or 0
	peerUserID: int, // a direct conversation's draft, or 0
	transferID: int, // 0 for a file refused before its upload
	name:       string,
	fileSize:   u64, // the size it is sent with, 0 when it could not be read
	bytes:      u64, // stored bytes the server acknowledged
	total:      u64, // stored bytes to upload
	status:     ComposerFileStatus,
	error:      string,
	blobId:     common.AttachmentBlobID,
	hasBlobId:  bool,
	encrypted:  bool, // uploaded sealed
	path:       string, // what Retry uploads again; "" for an upload a message gave back
	diskSize:   u64, // the size of the file at path, as its upload started
	modified:   time.Time, // when that file was last changed
	retry:      ComposerFileRetry, // Failed only
	resuming:   bool, // Uploading: a resume the server has not taken up yet
	// Photos (#287): whether this upload leaves the details out, what it left out, and whether
	// the user wants the file as it is.
	removeDetails:  bool,
	detailsRemoved: picture.Details,
	asItIs:         bool,
}

ComposerFile_deinit :: proc(file: ^ComposerFile) {
	common.wipeAndDeleteString(&file.name)
	common.wipeAndDeleteString(&file.path)
	delete(file.error)
	file^ = {}
}

State_attachmentUIDeinit :: proc(state: ^State) {
	for &file in state.composerFiles {
		ComposerFile_deinit(&file)
	}
	delete(state.composerFiles)
	state.composerFiles = nil
	for &save in state.attachmentSaves {
		AttachmentSave_deinit(&save)
	}
	delete(state.attachmentSaves)
	state.attachmentSaves = nil
	AttachmentRemoveDialog_deinit(&state.attachmentRemoveDialog)
	if FileDialogQueue_destroy(state.fileDialogs) {
		state.fileDialogs = nil
	}
}

// The queue the native dialogs and automation answer into, made on first use.
State_fileDialogs :: proc(state: ^State) -> ^FileDialogQueue {
	if state.fileDialogs == nil {
		state.fileDialogs = FileDialogQueue_create()
	}
	return state.fileDialogs
}

// The chips of one conversation's draft, in the order they were added (borrowed; valid until
// the chips change).
State_composerFiles :: proc(
	state: ^State,
	serverID, roomID, peerUserID: int,
	allocator := context.temp_allocator,
) -> []^ComposerFile {
	files := make([dynamic]^ComposerFile, 0, common.ATTACHMENTS_PER_MESSAGE_MAX, allocator)
	for &file in state.composerFiles {
		if file.serverID == serverID &&
		   file.roomID == max(roomID, 0) &&
		   file.peerUserID == max(peerUserID, 0) {
			append(&files, &file)
		}
	}
	return files[:]
}

// The room or direct conversation on screen, whose composer a picked or dropped file goes to.
State_currentComposer :: proc(state: ^State) -> (serverID, roomID, peerUserID: int, ok: bool) {
	if state.settingsOpen ||
	   State_serverSettingsVisible(state) ||
	   State_roomEditorVisible(state) ||
	   State_signUpVisible(state) {
		return
	}
	serverID = state.selected_server_id
	if state.selected_dm_peer_id != 0 {
		return serverID, 0, state.selected_dm_peer_id, serverID != 0
	}
	if state.selected_channel_id == 0 {
		return
	}
	return serverID, state.selected_channel_id, 0, serverID != 0
}

// Why this conversation takes no files now (static), or "". A lost connection is no reason: it
// comes back, and the files that are attached are sent then.
State_composerFilesBlocked :: proc(state: ^State, serverID, roomID: int) -> string {
	if State_isServerConnected(state, serverID) &&
	   !State_attachmentLimits(state, serverID).enabled {
		return common.ATTACHMENTS_DISABLED_MESSAGE
	}
	if roomID > 0 {
		if !State_roomAllowsChat(state, serverID, roomID) {
			return ROOM_VOICE_ONLY_NOTE
		}
		if !State_hasRoomPermission(state, serverID, roomID, .SendMessages) {
			return ROOM_SEND_NOT_PERMITTED_NOTE
		}
		if !State_hasRoomPermission(state, serverID, roomID, .AttachFiles) {
			return common.ATTACHMENT_SEND_NOT_PERMITTED_MESSAGE
		}
	}
	return ""
}

// Why no file can be added to this conversation's draft now (static), or "".
State_composerAttachBlocked :: proc(state: ^State, serverID, roomID, peerUserID: int) -> string {
	if blocked := State_composerFilesBlocked(state, serverID, roomID); len(blocked) > 0 {
		return blocked
	}
	if !State_attachmentLimits(state, serverID).enabled {
		return NOT_CONNECTED_MESSAGE
	}
	if len(State_composerFiles(state, serverID, roomID, peerUserID)) >=
	   common.ATTACHMENTS_PER_MESSAGE_MAX {
		return ATTACHMENT_FILES_MAX_TEXT
	}
	return ""
}

// Adds path to a conversation's draft and starts its upload. A file the server's limits refuse
// (too large, over the quota) or that cannot be read becomes a failed chip with the reason; a
// file that cannot be attached here at all (no AttachFiles, already four files, attachments
// off) adds nothing, and the reason is returned (static or temp) for the status line.
State_composerAddFile :: proc(
	state: ^State,
	serverID, roomID, peerUserID: int,
	path: string,
) -> string {
	if (roomID > 0) == (peerUserID > 0) {
		return common.ATTACHMENT_INVALID_REQUEST_MESSAGE
	}
	if blocked := State_composerAttachBlocked(state, serverID, roomID, peerUserID);
	   len(blocked) > 0 {
		return blocked
	}
	append(
		&state.composerFiles,
		ComposerFile {
			serverID = serverID,
			roomID = roomID,
			peerUserID = peerUserID,
			name = strings.clone(attachmentNameFromPath(path)),
			path = strings.clone(path),
		},
	)
	State_composerStartUpload(state, &state.composerFiles[len(state.composerFiles) - 1])
	return ""
}

// Starts a new upload of file.path, or leaves the chip failed with the reason. Every check is
// made again, since the file, the limits and the conversation's encryption may have changed.
@(private = "file")
State_composerStartUpload :: proc(state: ^State, file: ^ComposerFile) {
	file.transferID = 0
	file.blobId = {}
	file.hasBlobId = false
	file.resuming = false
	file.bytes = 0
	size, modified := composerFileOnDisk(file.path)
	if size != file.diskSize || modified != file.modified {
		// Another photo than the one the user saw refused.
		file.asItIs = false
	}
	file.diskSize, file.modified = size, modified
	file.fileSize = size
	file.removeDetails = composerFileRemovesDetails(state, file)
	serverID, roomID, peerUserID := file.serverID, file.roomID, file.peerUserID
	transferID, errorMessage := State_uploadAttachment(
		state,
		serverID,
		roomID,
		peerUserID,
		file.path,
		removeDetails = file.removeDetails,
	)
	if len(errorMessage) > 0 {
		ComposerFile_fail(file, errorMessage)
		return
	}
	ComposerFile_uploading(file, transferID)
	file.encrypted = State_attachmentShouldEncrypt(state, serverID, roomID, peerUserID)
	file.total = file.fileSize
	if file.encrypted {
		if layout, ok := common.attachmentEncryptedLayout(file.fileSize); ok {
			file.total = layout.storedSize
		}
	}
}

// Whether file, were it uploaded now, would go without a photo's details.
@(private = "file")
composerFileRemovesDetails :: proc(state: ^State, file: ^ComposerFile) -> bool {
	return Config_removePhotoDetails(state.config) && !file.asItIs
}

// The size and the last change of the file at path, zero when it cannot be read.
@(private = "file")
composerFileOnDisk :: proc(path: string) -> (size: u64, modified: time.Time) {
	handle, err := os.open(path, {.Read})
	if err != nil {
		return
	}
	defer os.close(handle)
	if bytes, sizeErr := os.file_size(handle); sizeErr == nil && bytes > 0 {
		size = u64(bytes)
	}
	modified, _ = os.modification_time(handle)
	return
}

@(private = "file")
ComposerFile_uploading :: proc(file: ^ComposerFile, transferID: int) {
	file.transferID = transferID
	file.status = .Uploading
	file.retry = .No
	delete(file.error)
	file.error = ""
}

// message is the reason as the client, the transfer worker or the server gave it.
@(private = "file")
ComposerFile_fail :: proc(file: ^ComposerFile, message: string) {
	file.status = .Failed
	file.retry = attachmentUploadRetry(message)
	file.resuming = false
	delete(file.error)
	file.error = strings.clone(attachmentSaveErrorText(message))
}

// What Retry can do about an upload that failed with message (as the client, the transfer
// worker or the server gave it). A reason nobody listed gets a new upload, which at worst says
// the same again. A room permission is not listed as final: the chip has no Retry while the
// room refuses files (State_composerCanRetryFile), and gets it back with the permission.
attachmentUploadRetry :: proc(message: string) -> ComposerFileRetry {
	switch message {
	case CONNECTION_LOST_MESSAGE,
	     NOT_CONNECTED_MESSAGE,
	     common.ATTACHMENT_TOO_MANY_UPLOADS_MESSAGE,
	     common.ATTACHMENT_ALREADY_ACTIVE_MESSAGE:
		return .Resume
	case common.ATTACHMENT_TOO_LARGE_MESSAGE,
	     common.ATTACHMENT_QUOTA_MESSAGE,
	     common.ATTACHMENTS_DISABLED_MESSAGE,
	     common.ATTACHMENT_NOT_MEMBER_MESSAGE,
	     common.ATTACHMENT_UNKNOWN_RECIPIENT_MESSAGE,
	     common.ATTACHMENT_ENCRYPTION_MISMATCH_MESSAGE,
	     common.DIRECT_MESSAGE_RESTRICTED_MESSAGE,
	     ATTACHMENT_FILE_EMPTY_TEXT,
	     ATTACHMENT_RETURNED_GONE_TEXT:
		return .No
	case PHOTO_DETAILS_UNREADABLE_MESSAGE:
		return .AsItIs
	}
	return .Again
}

// Whether a failed chip offers Retry (or Attach as is) now: its reason may pass, this client
// still knows the file's path, and the conversation takes files.
State_composerCanRetryFile :: proc(state: ^State, file: ^ComposerFile) -> bool {
	if file.status != .Failed || file.retry == .No || len(file.path) == 0 {
		return false
	}
	if !State_attachmentLimits(state, file.serverID).enabled ||
	   len(State_composerFilesBlocked(state, file.serverID, file.roomID)) > 0 {
		return false
	}
	return file.peerUserID == 0 || State_directCanSend(state, file.serverID, file.peerUserID)
}

// Whether Retry goes on with the upload where it stopped: the transfer worker still has it, the
// conversation is still encrypted (or not) as it was, a photo's details still go (or stay) as they
// did, and the file is the one the upload began with. A resume would send the rest of a changed
// file after the start of the old one.
@(private = "file")
State_composerCanResumeFile :: proc(state: ^State, file: ^ComposerFile) -> bool {
	if state.transferWorker == nil || file.retry != .Resume || !file.hasBlobId {
		return false
	}
	encryptNow := State_attachmentShouldEncrypt(
		state,
		file.serverID,
		file.roomID,
		file.peerUserID,
	)
	size, modified := composerFileOnDisk(file.path)
	return(
		file.encrypted == encryptNow &&
		file.removeDetails == composerFileRemovesDetails(state, file) &&
		size == file.diskSize &&
		modified == file.modified \
	)
}

// Retry on chip index (of State_composerFiles): goes on with the upload where it stopped if it
// can (State_composerCanResumeFile), and otherwise uploads the path again. On a photo whose
// details could not be found the same button is Attach as is.
State_composerRetryFile :: proc(state: ^State, serverID, roomID, peerUserID, index: int) {
	files := State_composerFiles(state, serverID, roomID, peerUserID)
	if index < 0 || index >= len(files) || !State_composerCanRetryFile(state, files[index]) {
		return
	}
	file := files[index]
	if State_composerCanResumeFile(state, file) {
		resumedID := State_resumeUpload(state, serverID, file.transferID, file.blobId)
		ComposerFile_uploading(file, resumedID)
		file.resuming = true
		return
	}
	if file.retry == .AsItIs {
		file.asItIs = true
	}
	State_composerEndUpload(state, file)
	State_composerStartUpload(state, file)
}

// Removes chip index (of State_composerFiles) from the draft: an upload the server has not
// finished is cancelled, a finished one is forgotten (the server sweeps its unbound blob).
State_composerRemoveFile :: proc(state: ^State, serverID, roomID, peerUserID, index: int) {
	files := State_composerFiles(state, serverID, roomID, peerUserID)
	if index < 0 || index >= len(files) {
		return
	}
	for &candidate, candidateIndex in state.composerFiles {
		if &candidate == files[index] {
			State_composerDropFile(state, candidateIndex)
			break
		}
	}
}

// Drops State.composerFiles[index] with its upload.
@(private = "file")
State_composerDropFile :: proc(state: ^State, index: int) {
	file := &state.composerFiles[index]
	State_composerEndUpload(state, file)
	ComposerFile_deinit(file)
	ordered_remove(&state.composerFiles, index)
}

// Gives up a chip's upload, here and (while the session is there) on the server.
@(private = "file")
State_composerEndUpload :: proc(state: ^State, file: ^ComposerFile) {
	worker := state.transferWorker
	switch file.status {
	case .Uploading:
		if worker != nil && file.transferID != 0 {
			ClientTransferWorker_cancelTransfer(worker, file.serverID, file.transferID)
		}
	case .Failed:
		// The server keeps a stopped upload for a resume (D9) until it is told otherwise.
		if worker != nil && file.transferID != 0 && file.hasBlobId {
			ClientTransferWorker_cancel(worker, file.serverID, file.blobId)
		}
	case .Ready:
		State_forgetUploadedAttachment(state, file.serverID, file.blobId)
	}
	if file.transferID != 0 {
		State_dropPendingUpload(state, file.serverID, file.transferID)
	}
}

// The rooms of serverID, or this account's rights in them, changed. Chips of a room this
// account is no longer in go with its draft. Where a room takes no files any more, a running
// upload is stopped; the chips stay, and the composer says why they keep the message back.
State_composerRoomsChanged :: proc(state: ^State, serverID: int) {
	cache := State_serverRoomCache(state, serverID)
	if !cache.roomsLoaded {
		return
	}
	for index := len(state.composerFiles) - 1; index >= 0; index -= 1 {
		file := &state.composerFiles[index]
		if file.serverID != serverID || file.roomID == 0 {
			continue
		}
		if !ServerRoomCache_roomIsJoined(cache, file.roomID) {
			State_composerDropFile(state, index)
			continue
		}
		if file.status == .Uploading &&
		   len(State_composerFilesBlocked(state, serverID, file.roomID)) > 0 {
			State_composerEndUpload(state, file)
			file.transferID = 0
			file.hasBlobId = false
			ComposerFile_fail(file, ATTACHMENT_UPLOAD_STOPPED_TEXT)
		}
	}
}

// Forgets every file of a server that was removed, or is now another account: its chips, the
// finished uploads with their file keys, the saves on its cards and an open Remove dialog.
State_attachmentsForgetServer :: proc(state: ^State, serverID: int) {
	for index := len(state.composerFiles) - 1; index >= 0; index -= 1 {
		if state.composerFiles[index].serverID == serverID {
			State_composerDropFile(state, index)
		}
	}
	for index := len(state.attachmentUploads) - 1; index >= 0; index -= 1 {
		upload := &state.attachmentUploads[index]
		if upload.serverID == serverID {
			UploadedAttachment_deinit(upload)
			common.orderedRemoveWiping(&state.attachmentUploads, index)
		}
	}
	for index := len(state.attachmentPendingUploads) - 1; index >= 0; index -= 1 {
		pending := &state.attachmentPendingUploads[index]
		if pending.serverID == serverID {
			PendingAttachmentUpload_deinit(pending)
			ordered_remove(&state.attachmentPendingUploads, index)
		}
	}
	for index := len(state.attachmentSaves) - 1; index >= 0; index -= 1 {
		save := &state.attachmentSaves[index]
		if save.file.serverID == serverID {
			AttachmentSave_deinit(save)
			ordered_remove(&state.attachmentSaves, index)
		}
	}
	if state.attachmentRemoveDialog.open &&
	   state.attachmentRemoveDialog.file.serverID == serverID {
		AttachmentRemoveDialog_deinit(&state.attachmentRemoveDialog)
	}
}

// Drops a finished upload this client will not send.
State_forgetUploadedAttachment :: proc(
	state: ^State,
	serverID: int,
	blobId: common.AttachmentBlobID,
) {
	for index := len(state.attachmentUploads) - 1; index >= 0; index -= 1 {
		upload := &state.attachmentUploads[index]
		if upload.serverID == serverID && upload.blobId == blobId {
			UploadedAttachment_deinit(upload)
			common.orderedRemoveWiping(&state.attachmentUploads, index)
		}
	}
}

// Drops every chip of a conversation's draft without touching the uploads (a sent message
// names them; the server binds them).
@(private = "file")
State_composerClearFiles :: proc(state: ^State, serverID, roomID, peerUserID: int) {
	for index := len(state.composerFiles) - 1; index >= 0; index -= 1 {
		file := &state.composerFiles[index]
		if file.serverID == serverID &&
		   file.roomID == max(roomID, 0) &&
		   file.peerUserID == max(peerUserID, 0) {
			ComposerFile_deinit(file)
			ordered_remove(&state.composerFiles, index)
		}
	}
}

// Puts the files of a message the server refused back among the chips of its draft
// (sent_messages.odin). The uploads are still this client's to send; one that is gone (an admin
// removed it) comes back failed. filesRefused: the server did not take the message for its files
// (sentFilesRefused). Sending the same uploads again would end the same way, so they are
// forgotten and the chips offer Retry, which uploads the files again. They no longer count toward
// the quota here either: the server most likely swept them, and nothing else says so. Counting too
// little is harmless, for the server checks too.
State_composerReturnFiles :: proc(
	state: ^State,
	serverID, roomID, peerUserID: int,
	files: []SentFile,
	filesRefused := false,
) {
	returning: for file in files {
		for chip in State_composerFiles(state, serverID, roomID, peerUserID) {
			if chip.hasBlobId && chip.blobId == file.blobId {
				continue returning
			}
		}
		chip := ComposerFile {
			serverID   = serverID,
			roomID     = max(roomID, 0),
			peerUserID = max(peerUserID, 0),
			name       = strings.clone(file.name),
		}
		upload := State_findUploadedAttachment(state, serverID, file.blobId)
		switch {
		case upload == nil:
			chip.status = .Failed
			chip.error = strings.clone(ATTACHMENT_RETURNED_GONE_TEXT)
		case filesRefused:
			chip.status = .Failed
			chip.error = strings.clone(ATTACHMENT_RETURNED_REFUSED_TEXT)
			chip.retry = .Again
			chip.path = strings.clone(upload.path)
			chip.fileSize = upload.fileSize
			State_attachmentsNoteFreed(state, serverID, upload.storedSize)
			State_forgetUploadedAttachment(state, serverID, file.blobId)
		case:
			chip.status = .Ready
			chip.blobId = file.blobId
			chip.hasBlobId = true
			chip.fileSize = upload.fileSize
			chip.bytes = upload.storedSize
			chip.total = upload.storedSize
			chip.encrypted = upload.encrypted
			chip.detailsRemoved = upload.detailsRemoved
		}
		append(&state.composerFiles, chip)
	}
}

// Whether the draft's files keep Send disabled, and the sentence that says why (temp or
// static). encryptNow is whether the conversation's messages are sealed now: a file uploaded
// the other way cannot go with them.
composerSendGate :: proc(
	files: []^ComposerFile,
	encryptNow: bool,
) -> (
	blocked: bool,
	reason: string,
) {
	uploading, failed, photos, mismatched := 0, 0, 0, 0
	retry := false
	for file in files {
		switch file.status {
		case .Uploading:
			uploading += 1
		case .Failed:
			failed += 1
			retry ||= file.retry != .No && len(file.path) > 0
			photos += file.retry == .AsItIs ? 1 : 0
		case .Ready:
			if file.encrypted != encryptNow {
				mismatched += 1
			}
		}
	}
	switch {
	case uploading == 1:
		return true, "Waiting for 1 upload to finish…"
	case uploading > 1:
		return true, fmt.tprintf("Waiting for %d uploads to finish…", uploading)
	case photos > 0:
		return true, PHOTO_DETAILS_GATE_TEXT
	case failed == 1 && retry:
		return true, "Retry or remove the file that could not be uploaded to send"
	case failed == 1:
		return true, "Remove the file that could not be uploaded to send"
	case failed > 1 && retry:
		return true, "Retry or remove the files that could not be uploaded to send"
	case failed > 1:
		return true, "Remove the files that could not be uploaded to send"
	case mismatched > 0 && encryptNow:
		return true, "A file was uploaded unencrypted; remove it and attach it again"
	case mismatched > 0:
		return true, "A file was uploaded encrypted; remove it and attach it again"
	case len(files) > common.ATTACHMENTS_PER_MESSAGE_MAX:
		// Several messages may have given their files back.
		return true, ATTACHMENT_FILES_MAX_TEXT + "; remove some to send"
	}
	return false, ""
}

// The gate of one conversation's draft (see composerSendGate).
State_composerSendGate :: proc(
	state: ^State,
	serverID, roomID, peerUserID: int,
) -> (
	blocked: bool,
	reason: string,
) {
	files := State_composerFiles(state, serverID, roomID, peerUserID)
	if len(files) == 0 {
		return false, ""
	}
	if refused := State_composerFilesBlocked(state, serverID, roomID); len(refused) > 0 {
		return true, fmt.tprintf("%s; remove the files to send", refused)
	}
	encryptNow := State_attachmentShouldEncrypt(state, serverID, roomID, peerUserID)
	return composerSendGate(files, encryptNow)
}

// Sends the conversation's draft with its files (Enter, or the Send button). Refused with the
// gate's reason while a file keeps it shut; the chips go once the message went out or was
// queued. roomID must be the selected room (State_sendChannelChat sends the selected room's
// draft); a direct conversation is named by peerUserID.
State_composerSend :: proc(state: ^State, serverID, roomID, peerUserID: int) -> bool {
	if blocked, reason := State_composerSendGate(state, serverID, roomID, peerUserID); blocked {
		State_setChatStatus(state, reason)
		return false
	}
	files := State_composerFiles(state, serverID, roomID, peerUserID)
	blobIds := make([dynamic]common.AttachmentBlobID, 0, len(files), context.temp_allocator)
	for file in files {
		append(&blobIds, file.blobId)
	}
	sent := false
	if peerUserID > 0 {
		sent = State_sendDirectMessageTo(state, serverID, peerUserID, blobIds[:])
	} else {
		sent = State_sendChannelChat(state, attachments = blobIds[:])
	}
	if sent {
		State_composerClearFiles(state, serverID, roomID, peerUserID)
	}
	return sent
}

// ── Saves ────────────────────────────────────────────────────────

// File index of message messageID in a room (kind Room, conversationID the room) or a direct
// conversation (kind Direct, conversationID the peer).
AttachmentFileRef :: struct {
	serverID:       int,
	kind:           common.ReadMarkerKind,
	conversationID: int,
	messageID:      int,
	index:          int,
	// #267: the file of a report this account handles, whose message it may not have.
	reportID:       int,
}

@(private = "file")
attachmentRefRoomPeer :: proc(ref: AttachmentFileRef) -> (roomID, peerUserID: int) {
	if ref.kind == .Room {
		return ref.conversationID, 0
	}
	return 0, ref.conversationID
}

// The file ref names (borrowed from State), and whether its message lists it.
State_attachmentFile :: proc(state: ^State, ref: AttachmentFileRef) -> (^MessageFile, bool) {
	if ref.reportID > 0 {
		file := State_messageReportFile(state, ref.serverID, ref.reportID, ref.index)
		return file, file != nil
	}
	roomID, peerUserID := attachmentRefRoomPeer(ref)
	files, changed, found := State_messageFiles(
		state,
		ref.serverID,
		roomID,
		peerUserID,
		ref.messageID,
	)
	if !found || changed || ref.index < 0 || ref.index >= len(files) {
		return nil, false
	}
	return &files[ref.index], true
}

AttachmentSaveStatus :: enum u8 {
	Choosing, // the save dialog is open
	Saving,
	Saved,
	Failed,
}

// The last save of one file of a message. path and error are owned.
AttachmentSave :: struct {
	file:       AttachmentFileRef,
	blobId:     common.AttachmentBlobID,
	transferID: int,
	status:     AttachmentSaveStatus,
	bytes:      u64,
	total:      u64,
	path:       string,
	error:      string,
	cancelling: bool,
	// Whether the result has been on screen, for how long in all, and when the last frame
	// showed it (0 while it is not on screen). See State_settleAttachmentSaves.
	seen:       bool,
	seenMS:     u64,
	seenAtMS:   u64,
}

AttachmentSave_deinit :: proc(save: ^AttachmentSave) {
	delete(save.path)
	delete(save.error)
	save^ = {}
}

@(private = "file")
State_attachmentSaveIndex :: proc(state: ^State, ref: AttachmentFileRef) -> int {
	for save, index in state.attachmentSaves {
		if save.file == ref {
			return index
		}
	}
	return -1
}

// The save of ref's file, or nil (borrowed).
State_attachmentSave :: proc(state: ^State, ref: AttachmentFileRef) -> ^AttachmentSave {
	if index := State_attachmentSaveIndex(state, ref); index >= 0 {
		return &state.attachmentSaves[index]
	}
	return nil
}

@(private = "file")
State_dropAttachmentSave :: proc(state: ^State, ref: AttachmentFileRef) {
	if index := State_attachmentSaveIndex(state, ref); index >= 0 {
		AttachmentSave_deinit(&state.attachmentSaves[index])
		ordered_remove(&state.attachmentSaves, index)
	}
}

// The name a saved file is offered under (D19): the attachment's name without path separators,
// control characters or characters Windows refuses, without leading dots or trailing dots and
// spaces, never a Windows reserved device name, at most 255 bytes. Nor with what does not show or
// turns the text (#304): with an override in it, "photo" + U+202E + "gnp.exe" reads as
// "photoexe.png" in a file manager. Temp.
attachmentSuggestedSaveName :: proc(name: string) -> string {
	builder := strings.builder_make(context.temp_allocator)
	for r in name {
		replaced := r
		switch {
		case r < 0x20 || (r >= 0x7F && r <= 0x9F) || r == utf8.RUNE_ERROR:
			replaced = '_'
		case strings.contains_rune("/\\:*?\"<>|", r):
			replaced = '_'
		}
		bytes, width := utf8.encode_rune(replaced)
		if strings.builder_len(builder) + width > common.ATTACHMENT_NAME_MAX_BYTES {
			break
		}
		strings.write_bytes(&builder, bytes[:width])
	}
	result := common.textCleaned(strings.to_string(builder))
	result = strings.trim_left(result, ". ")
	result = strings.trim_right(result, ". ")
	if len(result) == 0 {
		return "attachment"
	}
	stem := result
	if dot := strings.index_byte(result, '.'); dot >= 0 {
		stem = result[:dot]
	}
	stem = strings.trim_right(stem, " ")
	if attachmentIsWindowsReservedName(stem) {
		return strings.concatenate({"_", result}, context.temp_allocator)
	}
	return result
}

@(private = "file")
attachmentIsWindowsReservedName :: proc(stem: string) -> bool {
	for reserved in ([?]string{"CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$"}) {
		if strings.equal_fold(stem, reserved) {
			return true
		}
	}
	if len(stem) == 4 && stem[3] >= '0' && stem[3] <= '9' {
		prefix := stem[:3]
		return strings.equal_fold(prefix, "COM") || strings.equal_fold(prefix, "LPT")
	}
	return false
}

// Save… on a card: checks the file can be saved, records that the dialog is open, and returns
// the name to suggest (temp). errorMessage (static) says why not.
State_beginAttachmentSave :: proc(
	state: ^State,
	ref: AttachmentFileRef,
) -> (
	suggestedName: string,
	errorMessage: string,
) {
	file, ok := State_attachmentFile(state, ref)
	if !ok {
		return "", ATTACHMENT_UNAVAILABLE_TEXT
	}
	if file.removed {
		return "", common.attachmentRemovedMessage(file.removalKind)
	}
	if save := State_attachmentSave(state, ref); save != nil {
		if save.status == .Saving || save.status == .Choosing {
			return "", "This file is already being saved"
		}
		State_dropAttachmentSave(state, ref)
	}
	append(&state.attachmentSaves, AttachmentSave{file = ref, blobId = file.blobId})
	return attachmentSuggestedSaveName(file.name), ""
}

// The save dialog answered with path: the download starts (through PATH.part, checked against
// the message). A save that cannot start shows why on its card.
State_attachmentSaveChosen :: proc(state: ^State, ref: AttachmentFileRef, path: string) {
	save := State_attachmentSave(state, ref)
	if save == nil {
		return
	}
	transferID: int
	errorMessage: string
	if ref.reportID > 0 {
		transferID, errorMessage = State_downloadMessageReportFile(
			state,
			ref.serverID,
			ref.reportID,
			ref.index,
			path,
		)
	} else {
		roomID, peerUserID := attachmentRefRoomPeer(ref)
		transferID, errorMessage = State_downloadMessageAttachment(
			state,
			ref.serverID,
			roomID,
			peerUserID,
			ref.messageID,
			ref.index,
			path,
		)
	}
	save = State_attachmentSave(state, ref)
	delete(save.path)
	save.path = strings.clone(path)
	if len(errorMessage) > 0 {
		save.status = .Failed
		delete(save.error)
		save.error = strings.clone(attachmentSaveErrorText(errorMessage))
		return
	}
	save.transferID = transferID
	save.status = .Saving
}

// The save dialog was closed without a choice, or could not open (errorMessage).
State_attachmentSaveDialogClosed :: proc(
	state: ^State,
	ref: AttachmentFileRef,
	errorMessage := "",
) {
	save := State_attachmentSave(state, ref)
	if save == nil || save.status != .Choosing {
		return
	}
	if len(errorMessage) == 0 {
		State_dropAttachmentSave(state, ref)
		return
	}
	save.status = .Failed
	delete(save.error)
	save.error = strings.clone(errorMessage)
}

// Cancel on a card that is saving: the download stops and its part file goes.
State_cancelAttachmentSave :: proc(state: ^State, ref: AttachmentFileRef) {
	save := State_attachmentSave(state, ref)
	if save == nil || save.status != .Saving {
		return
	}
	save.cancelling = true
	if worker := state.transferWorker; worker != nil && save.transferID != 0 {
		ClientTransferWorker_cancelTransfer(worker, ref.serverID, save.transferID)
	} else {
		State_dropAttachmentSave(state, ref)
	}
}

// Drops the results of finished saves ("Saved as", a failure) whose conversation the user has
// left after seeing them (#140), so a card offers a plain Save… again on the next visit. Nothing
// goes while the user is in the conversation, where a line that vanishes would move the text.
// A result that came while the user was elsewhere waits for the visit, and an error seen for
// less than ATTACHMENT_SAVE_ERROR_MIN_MS for the next one. The GUI calls it every frame.
State_settleAttachmentSaves :: proc(state: ^State, nowMS: u64) {
	serverID := state.selected_server_id
	kind := common.ReadMarkerKind.Direct
	conversationID := state.selected_dm_peer_id
	if conversationID == 0 {
		kind = .Room
		conversationID = state.selected_channel_id
	}
	// Settings over the conversation hide it, but closing them comes back to it.
	_, _, _, uncovered := State_currentComposer(state)
	for index := len(state.attachmentSaves) - 1; index >= 0; index -= 1 {
		save := &state.attachmentSaves[index]
		if save.status != .Saved && save.status != .Failed {
			continue
		}
		if save.seenAtMS != 0 {
			save.seenMS += nowMS - save.seenAtMS
			save.seenAtMS = 0
		}
		selected :=
			save.file.serverID == serverID &&
			save.file.kind == kind &&
			save.file.conversationID == conversationID
		if selected {
			if uncovered {
				save.seen = true
				save.seenAtMS = max(nowMS, 1)
			}
			continue
		}
		if !save.seen ||
		   (save.status == .Failed && save.seenMS < ATTACHMENT_SAVE_ERROR_MIN_MS) {
			continue
		}
		AttachmentSave_deinit(save)
		ordered_remove(&state.attachmentSaves, index)
	}
}

// What a card says about a failed save: the D19/D12 sentences as they are, "Attachment
// unavailable" for a file the server cannot find, and the worker's other reasons with a
// capital letter (temp or static).
attachmentSaveErrorText :: proc(message: string) -> string {
	switch message {
	case common.ATTACHMENT_NOT_FOUND_MESSAGE, common.ATTACHMENT_UNAVAILABLE_MESSAGE:
		return ATTACHMENT_UNAVAILABLE_TEXT
	case CONNECTION_LOST_MESSAGE:
		return "The connection was lost; try again"
	case "":
		return "The file could not be saved"
	}
	if message[0] >= 'a' && message[0] <= 'z' {
		return strings.concatenate(
			{strings.to_upper(message[:1], context.temp_allocator), message[1:]},
			context.temp_allocator,
		)
	}
	return message
}

// ── Transfer events ──────────────────────────────────────────────

// Pops every transfer event (State_popTransferEvent keeps finished uploads) and moves it onto
// the chips and cards. Returns whether anything changed. The GUI calls it every loop pass.
State_pollTransfers :: proc(state: ^State) -> bool {
	changed := false
	for {
		event, ok := State_popTransferEvent(state)
		if !ok {
			break
		}
		State_attachmentUITransferEvent(state, &event)
		ClientTransferEvent_deinit(&event)
		changed = true
	}
	return changed
}

// One transfer event, for the chip or card it belongs to.
State_attachmentUITransferEvent :: proc(state: ^State, event: ^ClientTransferEvent) {
	switch event.direction {
	case .Upload:
		file: ^ComposerFile
		for &candidate in state.composerFiles {
			if candidate.serverID == event.serverID &&
			   candidate.transferID == event.id &&
			   candidate.status == .Uploading {
				file = &candidate
				break
			}
		}
		if file == nil {
			// A chip removed just as its upload finished: nothing will send it.
			if event.kind == .Done && event.hasBlobId {
				State_forgetUploadedAttachment(state, event.serverID, event.blobId)
			}
			return
		}
		if event.hasBlobId {
			file.blobId = event.blobId
			file.hasBlobId = true
		}
		file.bytes = event.bytes
		if event.total > 0 {
			file.total = event.total
		}
		if event.fileSize > 0 {
			// A photo without its details is smaller than the file on disk.
			file.fileSize = event.fileSize
			file.detailsRemoved = event.detailsRemoved
		}
		switch event.kind {
		case .Progress:
			file.resuming = false
		case .Done:
			file.status = .Ready
			file.bytes = file.total
			file.encrypted = event.encrypted
		case .Error:
			wasResuming := file.resuming
			ComposerFile_fail(file, event.message)
			if wasResuming && file.retry != .Resume {
				// The server or the worker no longer has this upload, so Retry means a new one.
				State_composerEndUpload(state, file)
				State_composerStartUpload(state, file)
			}
		}
	case .Download:
		for &save, index in state.attachmentSaves {
			if save.file.serverID != event.serverID ||
			   save.transferID != event.id ||
			   save.status != .Saving {
				continue
			}
			save.bytes = event.bytes
			if event.total > 0 {
				save.total = event.total
			}
			switch event.kind {
			case .Progress:
			case .Done:
				save.status = .Saved
			case .Error:
				if save.cancelling {
					AttachmentSave_deinit(&save)
					ordered_remove(&state.attachmentSaves, index)
					return
				}
				save.status = .Failed
				delete(save.error)
				save.error = strings.clone(attachmentSaveErrorText(event.message))
			}
			return
		}
	}
}

// The transfer worker stopped (a reconfigure, or the end): its transfers end without events,
// so the chips still uploading and the cards still saving fail here, and their transfer IDs
// are never matched against a new worker's.
State_attachmentUITransfersStopped :: proc(state: ^State) {
	for &file in state.composerFiles {
		if file.status == .Uploading {
			ComposerFile_fail(&file, CONNECTION_LOST_MESSAGE)
		}
		// Nothing is left to resume either: Retry uploads the file again.
		if file.status == .Failed {
			file.transferID = 0
			file.hasBlobId = false
		}
	}
	for &pending in state.attachmentPendingUploads {
		PendingAttachmentUpload_deinit(&pending)
	}
	clear(&state.attachmentPendingUploads)
	for index := len(state.attachmentSaves) - 1; index >= 0; index -= 1 {
		save := &state.attachmentSaves[index]
		if save.status != .Saving {
			continue
		}
		if save.cancelling {
			AttachmentSave_deinit(save)
			ordered_remove(&state.attachmentSaves, index)
			continue
		}
		save.status = .Failed
		save.transferID = 0
		delete(save.error)
		save.error = strings.clone(attachmentSaveErrorText(CONNECTION_LOST_MESSAGE))
	}
}

// ── View models ──────────────────────────────────────────────────

// One chip as the composer draws it. Strings are borrowed or temp.
ComposerChipView :: struct {
	name:     string,
	detail:   string, // "8.0 MB", "45% of 8.0 MB", or the error
	tooltip:  string, // "" for none
	failed:   bool,
	canRetry: bool,
	retryText:    string, // on the button that canRetry shows
	retryTooltip: string,
	progress: f32, // 0..1 while uploading, -1 otherwise
}

// The composer's attachment controls: the paperclip, the chips and the send gate.
ComposerAttachmentsView :: struct {
	showAttach:   bool, // false while attachments are off or the server is not connected
	canAttach:    bool,
	attachReason: string, // why the paperclip is disabled (its tooltip)
	chips:        []ComposerChipView,
	sendBlocked:  bool,
	gateReason:   string,
	// Why the chips are there while a note replaces the composer (viewHeldChips), "" without.
	heldNote:     string,
}

buildComposerAttachmentsView :: proc(
	state: ^State,
	serverID, roomID, peerUserID: int,
	allocator := context.temp_allocator,
) -> (
	view: ComposerAttachmentsView,
) {
	view.showAttach = State_attachmentLimits(state, serverID).enabled
	view.attachReason = State_composerAttachBlocked(state, serverID, roomID, peerUserID)
	view.canAttach = len(view.attachReason) == 0
	files := State_composerFiles(state, serverID, roomID, peerUserID)
	chips := make([]ComposerChipView, len(files), allocator)
	for file, index in files {
		chip := ComposerChipView {
			name     = file.name,
			progress = -1,
		}
		size := attachmentSizeText(file.fileSize)
		switch file.status {
		case .Uploading:
			fraction: f32 = 0
			if file.total > 0 {
				fraction = clamp(f32(f64(file.bytes) / f64(file.total)), 0, 1)
			}
			chip.progress = fraction
			chip.detail = fmt.aprintf("%d%% of %s", int(fraction * 100), size, allocator = allocator)
		case .Ready:
			chip.detail = size
			if file.detailsRemoved != {} {
				chip.detail = fmt.aprintf("%s · details removed", size, allocator = allocator)
				chip.tooltip = PHOTO_DETAILS_REMOVED_TOOLTIP
			}
		case .Failed:
			chip.failed = true
			chip.canRetry = State_composerCanRetryFile(state, file)
			chip.detail = file.error
			chip.tooltip = file.error
			chip.retryText = "Retry"
			chip.retryTooltip = "Upload the file again"
			if file.retry == .AsItIs {
				chip.detail = PHOTO_DETAILS_KEPT_BACK_TEXT
				chip.retryText = PHOTO_ATTACH_AS_IS_TEXT
				chip.retryTooltip = PHOTO_ATTACH_AS_IS_TOOLTIP
			}
		}
		chips[index] = chip
	}
	view.chips = chips
	switch len(chips) {
	case 0:
	case 1:
		view.heldNote = "1 attached file waits here until you can send again"
	case:
		view.heldNote = fmt.aprintf(
			"%d attached files wait here until you can send again",
			len(chips),
			allocator = allocator,
		)
	}
	view.sendBlocked, view.gateReason = State_composerSendGate(
		state,
		serverID,
		roomID,
		peerUserID,
	)
	return
}

FileCardState :: enum u8 {
	Idle,
	Choosing,
	Saving,
	Saved,
	Failed,
	Removed,
}

// One file card in the transcript. Strings are borrowed from State or temp.
FileCardView :: struct {
	index:     int,
	title:     string, // the file's name
	detail:    string, // "8.0 MB · text/plain"
	status:    string, // the save's progress or result, or the removal
	state:     FileCardState,
	progress:  f32, // 0..1 while saving
	canSave:   bool,
	canCancel: bool,
	picture:   Maybe(PictureRow), // it stands as a picture and not as a card
}

// The cards of a shown message's files (files from State_messageFiles), each with its save.
buildFileCardViews :: proc(
	state: ^State,
	serverID: int,
	kind: common.ReadMarkerKind,
	conversationID, messageID: int,
	files: []MessageFile,
	allocator := context.temp_allocator,
	reportID := 0,
) -> []FileCardView {
	if len(files) == 0 {
		return nil
	}
	cards := make([]FileCardView, len(files), allocator)
	// A report shows no picture (P25): whoever handles it reads a card.
	pictures := reportID == 0 && State_pictureRowsReserved(state)
	for file, index in files {
		card := FileCardView {
			index   = index,
			title   = file.name,
			detail  = fmt.aprintf(
				"%s · %s",
				attachmentSizeText(file.fileSize),
				file.mediaType,
				allocator = allocator,
			),
			canSave = true,
		}
		if file.removed {
			card.state = .Removed
			// Whoever handles a report reads above it that the message was deleted; what they do
			// not know is that its files are gone by now (#316).
			gone := reportID > 0 && file.removalKind == .MessageDeleted
			card.status = common.attachmentRemovedMessage(gone ? .Missing : file.removalKind)
			card.canSave = false
			cards[index] = card
			continue
		}
		ref := AttachmentFileRef{serverID, kind, conversationID, messageID, index, reportID}
		if pictures {
			if row, isPicture := State_pictureRow(state, ref, allocator); isPicture {
				card.picture = row
				card.detail = attachmentSizeText(file.fileSize)
			}
		}
		if save := State_attachmentSave(state, ref); save != nil {
			switch save.status {
			case .Choosing:
				card.state = .Choosing
				card.status = ATTACHMENT_SAVE_CHOOSING_TEXT
				card.canSave = false
			case .Saving:
				fraction: f32 = 0
				if save.total > 0 {
					fraction = clamp(f32(f64(save.bytes) / f64(save.total)), 0, 1)
				}
				card.state = .Saving
				card.progress = fraction
				card.status = fmt.aprintf(
					"Saving… %d%%",
					int(fraction * 100),
					allocator = allocator,
				)
				card.canSave = false
				card.canCancel = !save.cancelling
			case .Saved:
				card.state = .Saved
				card.status = fmt.aprintf(
					"Saved as %s",
					common.nameInText(filepath.base(save.path)),
					allocator = allocator,
				)
			case .Failed:
				card.state = .Failed
				card.status = save.error
			}
		}
		cards[index] = card
	}
	return cards
}

// ── Remove attachment (admins) ───────────────────────────────────

// The open Remove attachment confirmation. name and error are owned; reason is the field.
AttachmentRemoveDialog :: struct {
	open:   bool,
	file:   AttachmentFileRef,
	blobId: common.AttachmentBlobID,
	name:   string,
	reason: [dynamic]u8,
	sent:   bool,
	error:  string, // a refusal before anything was sent
	// The view put the keyboard in the reason field once (the dialog's first frame).
	focused: bool,
}

AttachmentRemoveDialog_deinit :: proc(dialog: ^AttachmentRemoveDialog) {
	delete(dialog.name)
	delete(dialog.reason)
	delete(dialog.error)
	dialog^ = {}
}

// Opens the confirmation for ref's file (admins of its server, a file not removed yet).
State_openAttachmentRemoveDialog :: proc(state: ^State, ref: AttachmentFileRef) -> bool {
	if !State_isServerAdmin(state, ref.serverID) {
		return false
	}
	file, ok := State_attachmentFile(state, ref)
	if !ok || file.removed {
		return false
	}
	AttachmentRemoveDialog_deinit(&state.attachmentRemoveDialog)
	state.attachmentRemoveDialog = AttachmentRemoveDialog {
		open   = true,
		file   = ref,
		blobId = file.blobId,
		name   = strings.clone(file.name),
	}
	State_clearAdminRequestStatus(state)
	return true
}

State_closeAttachmentRemoveDialog :: proc(state: ^State) {
	AttachmentRemoveDialog_deinit(&state.attachmentRemoveDialog)
}

// Remove: sends the removal with the reason (optional). The dialog stays open with "Waiting for
// the server…" and closes once the server confirmed (buildAttachmentRemoveDialogView.done).
State_submitAttachmentRemoveDialog :: proc(state: ^State) {
	dialog := &state.attachmentRemoveDialog
	if !dialog.open || dialog.sent {
		return
	}
	reason := strings.trim_space(string(dialog.reason[:]))
	delete(dialog.error)
	dialog.error = ""
	if !common.attachmentRemoveReasonIsValid(reason) {
		dialog.error = strings.clone(common.ATTACHMENT_REMOVE_REASON_INVALID_MESSAGE)
		return
	}
	if errorMessage := State_removeAttachment(state, dialog.file.serverID, dialog.blobId, reason);
	   len(errorMessage) > 0 {
		dialog.error = strings.clone(errorMessage)
		return
	}
	dialog.sent = true
}

AttachmentRemoveDialogView :: struct {
	visible:     bool,
	serverID:    int,
	title:       string,
	text:        string,
	status:      string,
	statusError: bool,
	busy:        bool, // waiting for the server: Remove does nothing
	done:        bool, // the server removed it: the view closes the dialog
}

buildAttachmentRemoveDialogView :: proc(
	state: ^State,
	allocator := context.temp_allocator,
) -> (
	view: AttachmentRemoveDialogView,
) {
	dialog := &state.attachmentRemoveDialog
	if !dialog.open {
		return
	}
	file, ok := State_attachmentFile(state, dialog.file)
	if !ok || !State_isServerAdmin(state, dialog.file.serverID) {
		// The message left the cache or the role went: nothing to confirm any more.
		view.done = true
		return
	}
	view.visible = true
	view.serverID = dialog.file.serverID
	view.title = ATTACHMENT_REMOVE_TITLE
	// The file of a report whose sender deleted the message or removed the file (#316): everybody
	// else has seen it go.
	effect := fmt.aprintf(
		"The message stays, and everyone who can read it sees \"%s\" instead of the file.",
		common.ATTACHMENT_REMOVED_MESSAGE,
		allocator = allocator,
	)
	report, _ := State_messageReportRow(state, dialog.file.serverID, dialog.file.reportID)
	if report != nil && (report.entry.messageDeleted || MessageFile_isKept(file^)) {
		effect = ATTACHMENT_REMOVE_KEPT_FILE_TEXT
	}
	view.text = fmt.aprintf(
		"Remove %s from the server? %s A reason is optional; the server keeps it in its " +
		"removal log, which only admins can see.",
		common.nameInText(dialog.name),
		effect,
		allocator = allocator,
	)
	request := &state.adminRequest
	matches :=
		dialog.sent &&
		request.serverID == dialog.file.serverID &&
		request.action == .RemoveAttachment &&
		request.blobID == dialog.blobId
	switch {
	case len(dialog.error) > 0:
		view.status = dialog.error
		view.statusError = true
	case matches && request.pending:
		view.status = "Waiting for the server…"
		view.busy = true
	case matches && len(request.error) > 0:
		view.status = request.error
		view.statusError = true
	case matches && len(request.result) > 0:
		view.done = true
	case dialog.sent && file.removed:
		view.done = true
	case dialog.sent:
		view.busy = true
		view.status = "Waiting for the server…"
	}
	return
}

// ── Admin → Storage ──────────────────────────────────────────────

AdminStorageRow :: struct {
	userID: int,
	label:  string,
	bytes:  string,
	count:  string,
}

AdminStorageView :: struct {
	hasUsage: bool,
	pending:  bool,
	used:     string,
	capacity: string,
	free:     string,
	accounts: []AdminStorageRow, // The page's
	pager:    AdminPagerView,
}

ADMIN_STORAGE_UNKNOWN_TEXT :: "unknown"
// The server names up to 100 accounts; Storage lists as many at a time as Members does (#140).
ADMIN_STORAGE_PAGE_SIZE :: ADMIN_MEMBERS_PAGE_SIZE

// Previous and Next under By account. The builder clamps the page.
State_setAdminStoragePage :: proc(state: ^State, page: int) {
	state.serverSettings.storagePage = max(0, page)
}

// Admin → Storage from the last usage the server reported. The sizes are temp; the rows are in
// allocator.
buildAdminStorageView :: proc(
	state: ^State,
	serverID: int,
	allocator := context.temp_allocator,
) -> (
	view: AdminStorageView,
) {
	if index := State_serverConnectionIndex(state^, serverID); index >= 0 {
		view.pending = state.serverConnections[index].attachmentUsagePending
	}
	usage, ok := State_attachmentUsage(state, serverID)
	if !ok {
		return
	}
	view.hasUsage = true
	view.used = attachmentSizeText(usage.usedBytes)
	view.capacity = "No limit"
	if usage.capacityBytes > 0 {
		view.capacity = attachmentSizeText(usage.capacityBytes)
	}
	view.free = ADMIN_STORAGE_UNKNOWN_TEXT
	if usage.freeBytesKnown {
		view.free = attachmentSizeText(usage.freeBytes)
	}
	cache: ^ServerDirectCache
	if cacheIndex := State_serverDirectCacheIndex(state^, serverID); cacheIndex >= 0 {
		cache = &state.serverDirectCaches[cacheIndex]
	}
	first, last: int
	page := state.serverSettings.storagePage
	view.pager, first, last = buildAdminPager(
		page,
		len(usage.accounts),
		ADMIN_STORAGE_PAGE_SIZE,
		allocator,
	)
	rows := make([]AdminStorageRow, last - first, allocator)
	for account, index in usage.accounts[first:last] {
		nickname := ""
		if cache != nil {
			nickname = ServerDirectCache_peerNickname(cache, account.userId)
		}
		label := userLabel(nickname, account.userId, allocator)
		if account.userId == State_selfUserID(state, serverID) {
			label = fmt.aprintf("%s (you)", common.nameInText(label), allocator = allocator)
		}
		rows[index] = AdminStorageRow {
			userID = account.userId,
			label  = label,
			bytes  = attachmentSizeText(account.bytes),
			count  = fmt.aprintf(
				account.count == 1 ? "%d file" : "%d files",
				account.count,
				allocator = allocator,
			),
		}
	}
	view.accounts = rows
	return
}

// ── Removed files (protocol 29, #138) ────────────────────────────

// What a removal log row says for an encrypted file (its name is inside the seal, which the
// server never opens), a plaintext file never sent (named only once a message lists it), a
// removal made in SQL, a direct message, and a room since deleted.
ATTACHMENT_REMOVAL_ENCRYPTED_NAME :: "Encrypted file"
ATTACHMENT_REMOVAL_UNSENT_NAME :: "File never sent"
ATTACHMENT_REMOVAL_OPERATOR :: "an operator"
ATTACHMENT_REMOVAL_DIRECT :: "Direct message"
ATTACHMENT_REMOVAL_DELETED_ROOM :: "A deleted room"

// 1970-01-01 as core:time/datetime counts days (1 January of year 1 is day 1).
@(private = "file")
UNIX_EPOCH_ORDINAL :: 719_163

AttachmentRemovalRow :: struct {
	id:        int,
	time:      string,
	name:      string,
	owner:     string,
	removedBy: string,
	place:     string,
	reason:    string, // "" for none
}

AttachmentRemovalsView :: struct {
	loaded:  bool,
	pending: bool,
	hasMore: bool,
	rows:    []AttachmentRemovalRow,
}

// A removal time as "YYYY-MM-DD HH:MM UTC" (the server's timestamptz text as it came when it
// cannot be read).
attachmentRemovalTimeText :: proc(text: string, allocator := context.temp_allocator) -> string {
	seconds, ok := parseServerTimestampUnix(text)
	if !ok {
		return strings.clone(text, allocator)
	}
	return formatUnixTimeUTC(seconds, allocator)
}

// "YYYY-MM-DD HH:MM UTC", or "an unknown time" for one outside the years 1 to 9999 (a file may
// say anything).
formatUnixTimeUTC :: proc(seconds: i64, allocator := context.temp_allocator) -> string {
	// Not through core:time, whose nanoseconds only reach from 1677 to 2262.
	days, second := math.floor_divmod(seconds, 24 * 60 * 60)
	date, dateErr := datetime.ordinal_to_date(days + UNIX_EPOCH_ORDINAL)
	if dateErr != nil || date.year < 1 || date.year > 9999 {
		return strings.clone("an unknown time", allocator)
	}
	return fmt.aprintf(
		"%04d-%02d-%02d %02d:%02d UTC",
		date.year,
		date.month,
		date.day,
		second / 3600,
		second / 60 % 60,
		allocator = allocator,
	)
}

// A room's name from the room list or, for an admin, every room (ServerAdminRooms).
@(private = "file")
attachmentRemovalRoomName :: proc(state: ^State, serverID, roomID: int) -> string {
	index := State_serverRoomCacheIndex(state^, serverID)
	if index < 0 {
		return ""
	}
	cache := &state.server_room_caches[index]
	for room in cache.rooms {
		if room.id == roomID {
			return room.name
		}
	}
	for summary in cache.adminRooms {
		if summary.room.id == roomID {
			return summary.room.name
		}
	}
	return ""
}

// Removed files from the removal log pages held. The strings are in allocator.
buildAttachmentRemovalsView :: proc(
	state: ^State,
	serverID: int,
	allocator := context.temp_allocator,
) -> (
	view: AttachmentRemovalsView,
) {
	entries, loaded, hasMore, pending := State_attachmentRemovals(state, serverID)
	view.loaded = loaded
	view.pending = pending
	view.hasMore = hasMore
	cache: ^ServerDirectCache
	if cacheIndex := State_serverDirectCacheIndex(state^, serverID); cacheIndex >= 0 {
		cache = &state.serverDirectCaches[cacheIndex]
	}
	selfID := State_selfUserID(state, serverID)
	account := proc(
		cache: ^ServerDirectCache,
		userID, selfID: int,
		allocator: runtime.Allocator,
	) -> string {
		nickname := ""
		if cache != nil {
			nickname = ServerDirectCache_peerNickname(cache, userID)
		}
		label := userLabel(nickname, userID, allocator)
		if userID == selfID {
			label = fmt.aprintf("%s (you)", common.nameInText(label), allocator = allocator)
		}
		return label
	}
	rows := make([]AttachmentRemovalRow, len(entries), allocator)
	for entry, index in entries {
		row := AttachmentRemovalRow {
			id     = entry.id,
			time   = attachmentRemovalTimeText(entry.removedAt, allocator),
			owner  = account(cache, entry.ownerUserId, selfID, allocator),
			reason = strings.clone(entry.reason, allocator),
		}
		switch {
		case entry.encrypted:
			row.name = ATTACHMENT_REMOVAL_ENCRYPTED_NAME
		case len(entry.name) > 0:
			row.name = strings.clone(entry.name, allocator)
		case:
			row.name = ATTACHMENT_REMOVAL_UNSENT_NAME
		}
		row.removedBy = ATTACHMENT_REMOVAL_OPERATOR
		if entry.removedByUserId > 0 {
			row.removedBy = account(cache, entry.removedByUserId, selfID, allocator)
		}
		switch {
		case entry.direct:
			row.place = ATTACHMENT_REMOVAL_DIRECT
		case entry.roomId > 0:
			name := attachmentRemovalRoomName(state, serverID, entry.roomId)
			row.place = fmt.aprintf("Room %d", entry.roomId, allocator = allocator)
			if len(name) > 0 {
				row.place = fmt.aprintf("#%s", common.nameInText(name), allocator = allocator)
			}
		case:
			row.place = ATTACHMENT_REMOVAL_DELETED_ROOM
		}
		rows[index] = row
	}
	view.rows = rows
	return
}

// ── File dialogs and drops ───────────────────────────────────────

// Takes the native dialogs' and automation's answers and applies them: picked files go to their
// composer (automation's to the one on screen), a save's path starts its download. Returns
// whether anything changed. The GUI calls it every loop pass.
State_pollFileDialogs :: proc(state: ^State) -> bool {
	answers := FileDialogQueue_take(state.fileDialogs)
	defer delete(answers)
	for &answer in answers {
		defer FileDialogAnswer_deinit(&answer)
		target := answer.target
		switch answer.kind {
		case .OpenKeyBackup:
			State_keyBackupDialogAnswered(state, &answer)
		case .SaveKeyBackup:
			State_keyBackupDialogAnswered(state, &answer)
		case .OpenSettings, .SaveSettings:
			State_settingsFileDialogAnswered(state, &answer)
		case .Open:
			if target.current &&
			   (State_keyBackupShown(state) || State_passphraseChoosesBackup(state)) {
				State_keyBackupDialogAnswered(state, &answer)
				continue
			}
			if target.current && State_settingsFileShown(state) {
				State_settingsFileDialogAnswered(state, &answer)
				continue
			}
			if target.current {
				serverID, roomID, peerUserID, ok := State_currentComposer(state)
				if !ok {
					State_setChatStatus(state, "Open a room or a conversation to attach files")
					continue
				}
				target.serverID, target.roomID, target.peerUserID = serverID, roomID, peerUserID
			}
			if len(answer.error) > 0 {
				State_setChatStatus(
					state,
					fmt.tprintf("The file dialog could not open: %s", answer.error),
				)
				continue
			}
			State_composerAddFiles(
				state,
				target.serverID,
				target.roomID,
				target.peerUserID,
				answer.paths[:],
			)
		case .Save:
			kind := target.roomID > 0 ? common.ReadMarkerKind.Room : common.ReadMarkerKind.Direct
			conversationID := target.roomID > 0 ? target.roomID : target.peerUserID
			ref := AttachmentFileRef {
				target.serverID,
				kind,
				conversationID,
				target.messageID,
				target.index,
				target.reportID,
			}
			switch {
			case len(answer.error) > 0:
				State_attachmentSaveDialogClosed(
					state,
					ref,
					"The save dialog could not open",
				)
			case len(answer.paths) == 0:
				State_attachmentSaveDialogClosed(state, ref)
			case:
				State_attachmentSaveChosen(state, ref, answer.paths[0])
			}
		}
	}
	return len(answers) > 0
}

// Adds several picked or dropped files to a composer; the first reason a file could not be
// added goes to the status line.
State_composerAddFiles :: proc(state: ^State, serverID, roomID, peerUserID: int, paths: []string) {
	for path in paths {
		if reason := State_composerAddFile(state, serverID, roomID, peerUserID, path);
		   len(reason) > 0 {
			State_setChatStatus(state, reason)
			return
		}
	}
}

// A file dropped on the window (SDL_EVENT_DROP_FILE) goes to the composer on screen, or to
// Settings → Keys, which restores from it, or to Settings → General, which imports it.
State_dropFile :: proc(state: ^State, path: string) {
	if State_keyBackupShown(state) {
		State_keyBackupChoose(state, path)
		return
	}
	if State_passphraseChoosesBackup(state) {
		State_passphraseChooseBackup(state, path)
		return
	}
	if State_settingsFileShown(state) {
		State_settingsFileChoose(state, path)
		return
	}
	serverID, roomID, peerUserID, ok := State_currentComposer(state)
	if !ok {
		State_setChatStatus(state, "Open a room or a conversation to attach files")
		return
	}
	paths := [1]string{path}
	State_composerAddFiles(state, serverID, roomID, peerUserID, paths[:])
}

// The target of a save dialog for ref.
attachmentSaveDialogTarget :: proc(ref: AttachmentFileRef) -> FileDialogTarget {
	roomID, peerUserID := attachmentRefRoomPeer(ref)
	return FileDialogTarget {
		serverID = ref.serverID,
		roomID = roomID,
		peerUserID = peerUserID,
		messageID = ref.messageID,
		index = ref.index,
		reportID = ref.reportID,
	}
}
