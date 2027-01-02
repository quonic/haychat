#+feature dynamic-literals
package client

// HayChat Client - A simple chat client built in Odin using SDL3 for graphics and a custom protocol
// for communication with the server.

import "../common"
import "core:os"
import "core:strings"
import "core:time"
import "core:unicode"
import "core:unicode/utf8"
import "hotkey"

CHAT_RUNTIME_MAX_EVENTS_PER_FRAME :: 32

RoomChatSendBridge :: proc(transport: ^ClientServerTransport, send: RoomChatSend) -> bool

roomChatSendBridge: RoomChatSendBridge = ClientServerTransport_sendRoomChatMessage

RoomCache :: struct {
	roomID:               int,
	// Ordered by message ID. Sealed messages (protocol 19) hold their opened text in content.
	messages:             [dynamic]RoomMessageEntry,
	draft:                [dynamic]u8, // Client-local, edited in place by the chat input
	draftReturned:        DraftReturned, // Refused messages at its front (sent_messages.odin)
	initialHistoryLoaded: bool,
	isLoadingHistory:     bool,
	historyBeforeID:      int, // What the last history request asked for (0: the newest page)
	oldestMessageID:      int,
	hasOlder:             bool,
	// The room's last mark-read (read_state.odin); its marker and unread count live in the
	// room's RoomSummary in ServerRoomCache.rooms.
	readSend:             ReadMarkerSendState,
}

ServerRoomCache :: struct {
	serverID:          int,
	rooms:             [dynamic]common.RoomSummary,
	roomCaches:        [dynamic]RoomCache,
	roomsLoaded:       bool,
	roomsLoading:      bool,
	// This session's list arrived, so the rooms are not from before the connection dropped.
	roomsCurrent:      bool,
	// Every room on the server, joined or not, for an admin (ServerAdminRooms, protocol 15;
	// room_members.odin). Only the Admin section and room management read it.
	adminRooms:        [dynamic]common.AdminRoomSummary,
	adminRoomsLoaded:  bool,
	adminRoomsLoading: bool,
	adminRoomsCurrent: bool, // As roomsCurrent
	// A room changed while the list was loading (protocol 31): the answer may predate the
	// change, so the list is fetched once more when it arrives.
	adminRoomsStale:   bool,
	// Rooms' grants and access roles from ServerAdminRoomPermissions (protocol 24,
	// room_permissions.odin), for the Permissions page and a Role room's edit form.
	roomGrants:        [dynamic]RoomGrants,
	// What this session asked about rooms' grants and still has to hear.
	roomGrantsWaits:   [dynamic]RoomGrantsWait,
}

// What belongs to this process and not to the account. Restoring a key backup over the profile
// makes State anew and keeps this part whole (State_replaceProfile), so a thread, a resource of
// the window or a switch of the harness goes here, and everything of the account into State.
StateProcess :: struct {
	// Wakes the UI loop when the worker queues events; kept so the worker can be restarted
	// after a settings change.
	networkWake:            NetworkWorkerEventQueuedProc,
	networkWakeData:        rawptr,
	// Only the real app writes config.json; states built by tests never touch the disk.
	persistConfig:          bool,
	// The harness: it writes config.json for a change of the account's devices and their keys,
	// without which a profile that starts again is another computer, and for nothing else.
	persistDevices:         bool,
	// Whether the window has input focus. Only the GUI sets it; a conversation counts as
	// viewed (marked read, no new badge) only while it is set (read_state.odin).
	windowFocused:          bool,
	// The native file dialogs (file_dialog.odin; made on first use).
	fileDialogs:            ^FileDialogQueue,
	// Whether this process watches the hand-off file for links other processes pass on (the GUI
	// only).
	linkHandoffWatch:       bool,
	linkHandoffPolledAt:    time.Tick,
	// Whether State.directNotes, messageEditNotes, roomLogNotes and roomChainNotes are kept for
	// the headless harness.
	recordDirectNotes:      bool,
	recordMessageEditNotes: bool,
	recordRoomLogNotes:     bool,
	roomLogChanged:         RoomLogChangedProc,
	recordRoomChainNotes:   bool,
	// #285: the clock key requests pause by (e2ee_retry.odin); tests set it, 0 is the real one.
	e2eeNowOverrideMS:      i64,
	// #78: the clock key checks back off by (tests set it; 0 is the wall clock), and the
	// harness's test-only `room-keys ROOM_ID forge-forwards on` (forwards and answers then seal
	// a random chain key, so the live proof has a forged forward to reject).
	roomChainNowOverrideMS: i64,
	roomChainForgeForwards: bool,
}

State :: struct {
	using process:                  StateProcess,
	config:                         Config,
	serverTransports:               [dynamic]ClientServerTransport,
	// Key stores that could not be written, at most one per file (keystore_unsaved.odin).
	unsavedKeyStores:               [dynamic]KeyStoreWrite,
	// The server whose channels, conversations, and members the sidebar shows.
	selected_server_id:             int,
	selected_transport_index:       int,
	chat_status_message:            string,
	// The room of the selected server whose messages are shown.
	selected_channel_id:            int,
	// The peer of the open direct conversation on the selected server, or 0 while a room is
	// shown. Kept apart from selected_channel_id so closing the conversation restores the room.
	selected_dm_peer_id:            int,
	server_room_caches:             [dynamic]ServerRoomCache,
	// Directory, conversation list, and conversation caches per server (direct_messages.odin).
	serverDirectCaches:             [dynamic]ServerDirectCache,
	// Connects and services every server session off the UI thread; nil until
	// State_startNetwork. Tests that never start it get no network I/O at all.
	networkWorker:                  ^ClientNetworkWorker,
	// Protocol 26 (attachment_transfer.odin): started on the first transfer, stopped before the
	// network worker it sends through.
	transferWorker:                 ^ClientTransferWorker,
	// Protocol 27 (attachments.odin): finished uploads a message may name, and uploads the
	// worker is running.
	attachmentUploads:              [dynamic]UploadedAttachment,
	attachmentPendingUploads:       [dynamic]PendingAttachmentUpload,
	// F4 (attachment_ui.odin): the drafts' file chips, the file cards' saves, the open Remove
	// attachment confirmation, and the queue the native file dialogs answer into
	// (file_dialog.odin; made on first use).
	composerFiles:                  [dynamic]ComposerFile,
	attachmentSaves:                [dynamic]AttachmentSave,
	attachmentRemoveDialog:         AttachmentRemoveDialog,
	// #76 M3 (message_edit_ui.odin): the inline edit of one message, the Delete message…
	// confirmation and the edit history popover.
	messageEditComposer:            MessageEditComposer,
	messageDeleteDialog:            MessageDeleteDialog,
	editHistory:                    EditHistoryPopover,
	// #267 (message_report_ui.odin): the Report message… dialog. The reports this account handles
	// are in ServerConnection.messageReports.
	messageReportDialog:            MessageReportDialog,
	editHistorySerial:              int,
	// Esc closed the history and may still be held: its repeats must not reach the inline edit.
	editHistoryEscHeld:             bool,
	// The UI thread's view of each server's connection, updated from runtime events, so the
	// view never reads transport fields the worker writes.
	serverConnections:              [dynamic]ServerConnection,
	// The settings screen replaces the chat view while open. It opens by itself on first run.
	settingsOpen:                   bool,
	settings:                       SettingsForm,
	// The admin's room create/edit form (room_admin.odin); shown in the main pane while open
	// on the selected server.
	roomEditor:                     RoomEditor,
	// The last admin action on an account and its answer (admin.odin, protocol 14).
	adminRequest:                   AdminRequestState,
	// One server's settings screen (server_settings.odin); shown in the main pane while open
	// on the selected server.
	serverSettings:                 ServerSettingsForm,
	// Voice rooms (voice_state.odin): the session status, the participant lists, and the
	// running engine.
	voice:                          ClientVoiceState,
	// Video in voice rooms (video_state.odin, #207): the video session while voice is joined,
	// local streams, the room's streams and this client's subscriptions, the frame store.
	video:                          ClientVideoState,
	// The video UI (video_ui.odin, #208): the call area's layout, the windows' surface caches,
	// the monitor picker, Settings → Video and the Admin → Video form.
	videoUI:                        VideoUIState,
	// The Settings → Voice section (voice_settings.odin): device lists and the microphone
	// test, held only while the section is shown.
	voicePanel:                     VoiceSettingsPanel,
	// The open right-click menu's target (context_menu.odin), drawn by viewContextMenu.
	contextMenu:                    ContextMenuState,
	// Account encryption keys per server (e2ee_state.odin): the key store and what this
	// session learned about each peer's key.
	e2ee:                           [dynamic]ServerE2EEState,
	// This account's devices, and what the user is asked about them (device_changes.odin).
	ownDevices:                     OwnDevices,
	// What they and this one tell each other (own_messages.odin).
	ownMessages:                    OwnMessages,
	// Where key stores are written (keystore.odin); empty keeps them in memory, which is what
	// states built by tests do. init and the headless harness set it.
	keyStoreDir:                    string,
	// The message cache (#85, message_cache_state.odin): its directory (empty: nothing is
	// cached, as in the states tests build), and its worker, which also writes the key stores.
	// init and the headless harness set the directory.
	messageCacheDir:                string,
	messageCache:                   ClientMessageCache,
	// How far each server's conversations are fetched into the cache (message_sync_state.odin).
	messageSyncs:                   [dynamic]^ServerMessageSync,
	// The Verify encryption… dialog (e2ee_view_model.odin).
	verifyDialog:                   VerifyDialogState,
	// Settings → Keys (#84, key_backup_state.odin): the export and import forms, their
	// passphrases, the running key derivation and an opened backup that waits for its
	// confirmation. An import builds State again, except StateProcess.
	keyBackup:                      KeyBackupForm,
	passphrase:                     AccountPassphrase,
	// Settings → Devices (devices_window.odin).
	devices:                        DevicesForm,
	newAccount:                     NewAccountForm,
	everything:                     DeleteEverything,
	// The messages on a computer that was removed (kept_messages.odin).
	kept:                           KeptMessages,
	// Settings → Storage (view_storage.odin).
	storage:                        StorageForm,
	// Settings → General's settings file (#68, settings_file_state.odin): an import that waits
	// for its confirmation, and what the last export or import said.
	settingsFile:                   SettingsFileForm,
	// Encrypted direct messages (direct_messages_e2ee.odin): changes the headless harness
	// prints after the event that caused them, recorded only while recordDirectNotes is set.
	directNotes:                    [dynamic]DirectNote,
	// Edits that waited and settled (message_edits.odin), for the harness as well.
	messageEditNotes:               [dynamic]MessageEditNote,
	// GUI automation only (hold-keys, ui_script.odin): while holdUserKeys is set the server's
	// answers to key fetches wait here, in order, so a script can see what waits for a key.
	holdUserKeys:                   bool,
	heldUserKeys:                   [dynamic]ClientTransportRuntimeEvent,
	// Encrypted rooms' member logs per server (room_log.odin): verified state, creates and
	// changes waiting for keys, the rooms the harness reports on (recordRoomLogNotes), and a
	// hook E4b sets to hear about verified changes.
	roomLogs:                       [dynamic]ServerRoomLogs,
	roomLogPendingCreates:          [dynamic]RoomLogPendingCreate,
	roomLogPendingActions:          [dynamic]RoomLogPendingAction,
	roomLogSentChanges:             [dynamic]RoomLogSentChange,
	roomLogRefusedChanges:          [dynamic]RoomLogSentChange,
	// Protocol 55: chains and voice keys that are being sealed on threads (key_sealing.odin).
	keySeals:                       [dynamic]^KeySealJob,
	roomLogNotes:                   [dynamic]RoomLogNote,
	// Sender chains in encrypted rooms per server (room_chains.odin): the chain this session
	// sends with, queued messages, key fetches and requests; and what the harness prints after
	// the event that caused it (recordRoomChainNotes).
	roomChains:                     [dynamic]ServerRoomChains,
	roomChainNotes:                 [dynamic]RoomChainNote,
	// Signed room messages and direct messages in flight (sent_messages.odin, protocol 42):
	// what a refusal gives back to the draft.
	sentMessages:                   [dynamic]SentMessage,
	// Sealed edits of direct messages in flight, or waiting for a key after the server refused
	// them for an outdated one (seal_refused.odin, protocol 49).
	directEditsSent:                [dynamic]DirectEditSent,
	// Each server's roles (roles.odin, protocol 23).
	serverRoles:                    [dynamic]ServerRoleCache,
	// Registration (protocol 25, #43 G2, registration.odin): each server's invites and sign-up
	// requests, the sign-up screen's fields (the code only in memory), the Admin section's
	// invite form and decline reason.
	serverRegistrations:            [dynamic]ServerRegistrationCache,
	signUpForm:                     SignUpForm,
	inviteForm:                     InviteForm,
	decisionForm:                   DecisionForm,
	// A haychat:// link waiting for the user's answer (invite_link.odin).
	pendingLink:                    PendingLink,
	// How many links were opened. A link that replaces another is another question (ui/guard.odin).
	linksOpened:                    int,
	// The file the keyboard is on (view_pictures.odin).
	filePick: FilePick,
	// Pictures in memory (pictures.odin, #142): what is in view, downloads and bytes.
	pictures:                       Pictures,
}

State_selectedTransportIndexForServerID :: proc(state: State, serverID: int) -> int {
	for i in 0 ..< len(state.serverTransports) {
		if state.serverTransports[i].serverID == serverID {
			return i
		}
	}
	return -1
}

State_serverForTransport :: proc(
	state: ^State,
	transport: ^ClientServerTransport,
) -> (
	^Server,
	bool,
) {
	for i in 0 ..< len(state.config.servers) {
		if state.config.servers[i].id == transport.serverID {
			return &state.config.servers[i], true
		}
	}
	return nil, false
}

// Builds a state from a deep copy of config, so callers still own (and free) theirs. Every
// server with a usable config is queued to connect as soon as the network worker starts; no
// network I/O happens here. The config is used as given: an empty display name or server list
// opens the first-run settings screen. Tests that want the old built-in profile ("Test User"
// on localhost) can call Config_fillLocalDefaults first.
State_initFromConfig :: proc(config: Config) -> (init_state: State) {
	init_state.config = Config_clone(config)
	Config_validateServers(&init_state.config)
	// loadConfig gives every profile an encryption key; a config built in code (tests, tools) gets
	// one for this run only, when it has an identity key to sign it with.
	ensureEncryptionKey(&init_state.config)
	init_state.serverTransports = ClientTransportCatalog_init(&init_state.config)
	for index in 0 ..< len(init_state.serverTransports) {
		transport := &init_state.serverTransports[index]
		ClientServerTransport_requestConnect(transport, {})
		State_resetServerConnection(&init_state, transport)
	}

	init_state.selected_transport_index = -1
	init_state.selected_channel_id = common.GENERAL_ROOM_ID
	if len(init_state.config.servers) > 0 {
		init_state.selected_server_id = init_state.config.servers[0].id
		init_state.selected_transport_index = State_selectedTransportIndexForServerID(
			init_state,
			init_state.selected_server_id,
		)
	}
	if State_needsFirstRunSetup(init_state.config) {
		State_openSettings(&init_state)
	}
	State_setVoiceEngineTemplate(&init_state, voiceDefaultEngineTemplate(init_state.config))
	// Whoever watches a screen hears its sound (#226).
	State_soundSetPlayed(&init_state, true)
	return
}

// Starts the network worker, which connects every queued server. onEventQueued runs on the
// worker thread whenever events are queued, so the UI loop can wake up and drain them.
State_startNetwork :: proc(
	state: ^State,
	onEventQueued: NetworkWorkerEventQueuedProc = nil,
	onEventQueuedData: rawptr = nil,
) {
	state.networkWake = onEventQueued
	state.networkWakeData = onEventQueuedData
	if state.networkWorker != nil {
		return
	}
	// Here, where the key stores' directory is set and no worker reads the transports yet. The
	// network thread may read a key store there (ClientServerTransport_pinServerIdentity).
	State_waitForKeyStores(state)
	for &transport in state.serverTransports {
		if server, ok := State_serverConfig(state, transport.serverID); ok {
			transport.renameAccount = State_e2eeWantsRename(state, server^)
			transport.awaitsKeyStore = State_e2eeServer(state, server.id).storeUnread
			delete(transport.keyStoreDir)
			transport.keyStoreDir = strings.clone(state.keyStoreDir)
		}
	}
	state.networkWorker = ClientNetworkWorker_start(
		state.serverTransports[:],
		onEventQueued,
		onEventQueuedData,
	)
}

// The transfer worker for the network worker's transports, started on first use (protocol 26).
// nil while the network is stopped.
State_transferWorker :: proc(state: ^State) -> ^ClientTransferWorker {
	if state.transferWorker == nil && state.networkWorker != nil {
		state.transferWorker = ClientTransferWorker_start(
			state.networkWorker,
			state.serverTransports[:],
		)
	}
	return state.transferWorker
}

// Stops the transfer worker; transfers in progress end without an event.
State_stopTransfers :: proc(state: ^State) {
	ClientTransferWorker_stop(state.transferWorker)
	state.transferWorker = nil
	// A new worker numbers its transfers from 1 again: chips and saves of this one end here.
	State_attachmentUITransfersStopped(state)
	State_picturesTransfersStopped(state)
}

// Stops the network worker without closing any session, applying the events it had already
// queued so nothing it reported is lost. Used before the transport array is rebuilt.
State_stopNetwork :: proc(state: ^State) {
	if state.networkWorker == nil {
		return
	}
	// The voice thread sends through the worker's transports, so it stops while they exist,
	// and so does the transfer worker.
	State_voiceSuspendForReconfigure(state)
	State_stopTransfers(state)
	ClientNetworkWorker_stopThread(state.networkWorker)
	for State_drainNetworkEvents(state) {
	}
	ClientNetworkWorker_stop(state.networkWorker)
	state.networkWorker = nil
}

State_deinit :: proc(state: ^State) {
	// The voice engine sends through the worker and its transports, so it stops first; then
	// the worker stops before the transports it services are freed.
	State_setVoiceSettingsVisible(state, false)
	// Its thread wakes the UI loop through SDL, so it stops while SDL is still up.
	hotkey.destroy(state.voice.globalPushToTalk)
	state.voice.globalPushToTalk = nil
	State_voiceShutdown(state)
	State_stopTransfers(state)
	ClientNetworkWorker_stop(state.networkWorker)
	// The cache's last reports can still confirm a sign-in, which takes the worker's lock if there
	// is a worker.
	state.networkWorker = nil
	for &e2ee in state.e2ee {
		State_e2eeHeardUntil(state, e2ee.serverID)
	}
	State_e2eeSaveDueStores(state)
	// While the key stores it reports to are still there.
	State_messageCacheDeinit(state)
	State_writeUnsavedKeyStoresLast(state)
	KeyBackupForm_deinit(&state.keyBackup)
	AccountPassphrase_deinit(&state.passphrase)
	OwnDevices_deinit(&state.ownDevices)
	DevicesForm_deinit(&state.devices)
	NewAccountForm_deinit(&state.newAccount)
	DeleteEverything_deinit(&state.everything)
	KeptMessages_deinit(&state.kept)
	StorageForm_deinit(&state.storage)
	SettingsFileForm_deinit(&state.settingsFile)
	State_attachmentUIDeinit(state)
	State_messageEditUIDeinit(state)
	State_messageReportUIDeinit(state)
	State_attachmentsDeinit(state)
	Pictures_deinit(&state.pictures)
	Config_deinit(&state.config)
	ClientTransportCatalog_deinit(&state.serverTransports)
	delete(state.chat_status_message)
	for index in 0 ..< len(state.server_room_caches) {
		ServerRoomCache_deinit(&state.server_room_caches[index])
	}
	delete(state.server_room_caches)
	for index in 0 ..< len(state.serverDirectCaches) {
		ServerDirectCache_deinit(&state.serverDirectCaches[index])
	}
	delete(state.serverDirectCaches)
	for index in 0 ..< len(state.serverConnections) {
		ServerConnection_deinit(&state.serverConnections[index])
	}
	delete(state.serverConnections)
	SettingsForm_deinit(&state.settings)
	RoomEditor_deinit(&state.roomEditor)
	AdminRequestState_deinit(&state.adminRequest)
	State_deinitRoles(state)
	if state.linkHandoffWatch {
		removeLinkInstanceFile()
	}
	State_deinitRegistration(state)
	ServerSettingsForm_deinit(&state.serverSettings)
	ClientVoiceState_deinit(&state.voice)
	// The preview writes to the video state's frame store, so it stops first.
	State_videoUIDeinit(state)
	ClientVideoState_deinit(&state.video)
	VoiceSettingsPanel_deinit(&state.voicePanel)
	ContextMenuState_deinit(&state.contextMenu)
	State_e2eeDeinit(state)
	State_roomLogDeinit(state)
	State_roomChainsDeinit(state)
	State_keySealsDeinit(state)
	State_sentMessagesDeinit(state)
	State_directEditsDeinit(state)
	delete(state.directNotes)
	delete(state.messageEditNotes)
	for &event in state.heldUserKeys {
		ClientTransportRuntimeEvent_deinit(&event)
	}
	delete(state.heldUserKeys)
	state^ = {}
}

// config stays the caller's. onEventQueued is called from the network worker thread whenever it
// queues runtime events, so the UI loop can wake up and drain them.
init :: proc(
	config: Config,
	onEventQueued: NetworkWorkerEventQueuedProc = nil,
	onEventQueuedData: rawptr = nil,
) -> (
	init_state: State,
) {
	init_state = State_initFromConfig(config)
	init_state.persistConfig = true
	profileDir := getConfigDir()
	defer delete(profileDir)
	init_state.keyStoreDir = keyStoreDirForProfile(profileDir, config)
	init_state.messageCacheDir = messageCacheDirForProfile(profileDir, config)
	// Connecting happens on the worker, so this returns at once and the window can show the
	// connection status while it runs.
	State_startNetwork(&init_state, onEventQueued, onEventQueuedData)
	State_messageCacheStart(&init_state)

	// A haychat:// link this process was started with (plan D19): shown for confirmation once
	// the window is up; nothing connects or signs up before the user answers. main already
	// handed it to a running window when there is one (schemeHandler).
	if link := schemeLinkArgument(os.args[1:]); len(link) > 0 {
		State_openLink(&init_state, link)
	}
	// Links opened while this window runs arrive through the hand-off file.
	init_state.linkHandoffWatch = writeLinkInstanceFile()

	return
}

// Whether more fits on a short label after label (the limits of validateServerSettings).
@(private = "file")
shortLabelHasRoom :: proc(label, more: string) -> bool {
	return(
		len(label) + len(more) <= SERVER_SHORT_LABEL_MAX_BYTES &&
		utf8.rune_count_in_string(label) + utf8.rune_count_in_string(more) <=
			SERVER_SHORT_LABEL_MAX_RUNES \
	)
}

// Builds a short server label from the first character of each word, or the first two of a
// single-word name. A character is what the reader sees as one: a flag, an emoji with its style.
// One that does not fit any more (a family is longer than a whole label) is left out. The result
// is always heap allocated.
getShortServerName :: proc(serverName: string, allocator := context.allocator) -> string {
	builder := strings.builder_make(allocator)
	name := strings.trim_space(serverName)
	perWord := strings.index_proc(name, unicode.is_space) < 0 ? 2 : 1
	remaining := name
	for word in strings.fields_iterator(&remaining) {
		taken := 0
		characters := utf8.decode_grapheme_iterator_make(word)
		for character, _ in utf8.decode_grapheme_iterate(&characters) {
			if shortLabelHasRoom(strings.to_string(builder), character) {
				strings.write_string(&builder, character)
				taken += 1
			}
			// A word of several stands for itself with its first character or not at all.
			if taken == perWord || perWord == 1 {
				break
			}
		}
	}
	if strings.builder_len(builder) == 0 {
		// Of a family alone, the first person.
		first, _ := strings.substring(name, 0, 1)
		strings.write_string(&builder, len(first) > 0 ? first : "?")
	}
	return strings.to_string(builder)
}

// The label getShortServerName made before it knew limits and characters: the first code point of
// each word, or the first two of a single-word name. Temp-allocated.
@(private = "file")
oldShortServerName :: proc(serverName: string) -> string {
	builder := strings.builder_make(context.temp_allocator)
	name := strings.trim_space(serverName)
	if strings.index_proc(name, unicode.is_space) < 0 {
		first, _ := strings.substring(name, 0, 2)
		return first
	}
	for word in strings.fields_iterator(&name) {
		first, _ := strings.substring(word, 0, 1)
		strings.write_string(&builder, first)
	}
	return strings.to_string(builder)
}

// The short label that a config read from disk should have for shortLabel, borrowed or
// temp-allocated: an automatic one of an older version is made again, and one that is too long
// for Server settings, which somebody wrote into the file, is cut between two characters. An empty
// one stays.
shortLabelForConfig :: proc(serverName, shortLabel: string) -> string {
	if len(shortLabel) == 0 {
		return shortLabel
	}
	if shortLabel == oldShortServerName(serverName) {
		return getShortServerName(serverName, context.temp_allocator)
	}
	kept := 0
	characters := utf8.decode_grapheme_iterator_make(shortLabel)
	for character, _ in utf8.decode_grapheme_iterate(&characters) {
		if !shortLabelHasRoom(shortLabel[:kept], character) {
			break
		}
		kept += len(character)
	}
	if label := strings.trim_space(shortLabel[:kept]); len(label) > 0 {
		return label
	}
	return getShortServerName(serverName, context.temp_allocator)
}
