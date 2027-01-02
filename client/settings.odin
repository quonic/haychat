package client

import "../common"
import "core:fmt"
import "core:strconv"
import "core:strings"

// The first-run and settings screen: the display name plus the server list. The form edits
// draft buffers; State_applySettings validates them, updates the config, saves it, and
// reconnects whatever changed.

// The server refuses a sign-in under a name of another length (server/main.odin
// handleClientAuthRequest). validateDisplayName is the whole rule.
DISPLAY_NAME_MIN_BYTES :: common.NICKNAME_MIN_BYTES
DISPLAY_NAME_MAX_BYTES :: common.NICKNAME_MAX_BYTES
SERVER_HOST_MAX_BYTES :: 253
SERVER_PORT_MAX_BYTES :: 5

// The settings screen's sections. First run shows only General.
SettingsTab :: enum u8 {
	General,
	Voice,
	// #208: camera, preview, screen sharing and receiving (view_video.odin).
	Video,
	// #84: key backups (view_key_backup.odin). First run shows it alone, to restore one.
	Keys,
	// #287: what happens to files before they are sent.
	Files,
	// #85: what the message cache keeps (view_storage.odin).
	Storage,
	// #86: the account's computers (view_devices.odin).
	Devices,
}

SETTINGS_TAB_LABELS := [SettingsTab]string {
	.General = "General",
	.Voice   = "Voice",
	.Video   = "Video",
	.Keys    = "Keys",
	.Files   = "Files",
	.Storage = "Storage",
	.Devices = "Devices",
}

SettingsForm :: struct {
	tab:             SettingsTab,
	displayName:     [dynamic]u8, // Edited in place by the text inputs
	serverHost:      [dynamic]u8,
	serverPort:      [dynamic]u8,
	// The server whose address the form edits; 0 while adding a new one.
	editingServerID: int,
	// I have an invite code: the server's use_invite_code (protocol 25), so the first
	// connection asks for the sign-up screen even on an Open server.
	useInviteCode:   bool,
	error:           string, // Owned
	contentH:        f32, // General's height as last drawn, for its scrollbar
	scroll:          SettingsScroll,
}

// Where General is scrolled to with its next frame (viewSettings).
SettingsScroll :: enum u8 {
	Stay,
	Top, // it shows something else now
	End, // the settings file section at its end has something to say
}

SettingsForm_deinit :: proc(form: ^SettingsForm) {
	delete(form.displayName)
	delete(form.serverHost)
	delete(form.serverPort)
	delete(form.error)
	form^ = {}
}

@(private = "file")
SettingsForm_setError :: proc(form: ^SettingsForm, message: string) {
	delete(form.error)
	form.error = strings.clone(message)
}

@(private = "file")
setBuffer :: proc(buffer: ^[dynamic]u8, value: string) {
	clear(buffer)
	append(buffer, value)
}

// The GUI opens the settings screen by itself, and keeps it open, until the config has a
// display name and at least one server.
State_needsFirstRunSetup :: proc(config: Config) -> bool {
	return len(strings.trim_space(config.display_name)) == 0 || len(config.servers) == 0
}

// Settings the form produced once validated. Strings borrow from the form buffers.
SettingsInput :: struct {
	displayName: string,
	hasServer:   bool,
	host:        string,
	port:        i32,
}

// Validates the form fields. requireServer is true when the host may not be left empty
// (first run, or editing an existing server). Returns an empty error on success.
validateSettings :: proc(
	displayName, host, port: string,
	requireServer: bool,
) -> (
	input: SettingsInput,
	errorMessage: string,
) {
	input.displayName, errorMessage = validateDisplayName(displayName)
	if len(errorMessage) > 0 {
		return
	}
	input.host, input.port, input.hasServer, errorMessage = validateServerAddress(
		host,
		port,
		requireServer,
	)
	return
}

// Checks a display name that somebody typed: the server would clean one that shows characters it
// does not have (#304), and the name others see would not be the one chosen here. The result
// borrows from name, without surrounding spaces. Returns an empty error on success.
validateDisplayName :: proc(name: string) -> (cleanName: string, errorMessage: string) {
	cleanName = strings.trim_space(name)
	if problem := common.nameProblem(cleanName); len(problem) > 0 {
		return cleanName, problem
	}
	if !common.nicknameIsValid(cleanName) {
		return cleanName,
			"The display name must have at least 2 characters and at most 32 bytes. Most letters " +
			"take 1 byte; accented letters and emoji take 2 to 4."
	}
	return cleanName, ""
}

// Checks a server address. "host:port" in the host field is split, and an empty port is the
// default one. An empty host is an error only when required; otherwise hasServer is false.
// The host borrows from the input. Returns an empty error on success.
validateServerAddress :: proc(
	host, port: string,
	required: bool,
) -> (
	cleanHost: string,
	cleanPort: i32,
	hasServer: bool,
	errorMessage: string,
) {
	cleanHost = strings.trim_space(host)
	portText := strings.trim_space(port)
	// ":PORT" has no host to split off. "::1" and other IPv6 addresses also start with a colon,
	// so only a single colon is rejected.
	if strings.has_prefix(cleanHost, ":") && strings.count(cleanHost, ":") == 1 {
		errorMessage = "Enter the server's host name or IP address before the port."
		return
	}
	// Accept "host:port" pasted into the host field.
	if colon := strings.last_index_byte(cleanHost, ':'); colon > 0 &&
	   strings.count(cleanHost, ":") == 1 {
		portText = cleanHost[colon + 1:]
		cleanHost = cleanHost[:colon]
	}
	if len(cleanHost) == 0 {
		if required {
			errorMessage = "Enter the server's host name or IP address."
		}
		return
	}
	if strings.contains_any(cleanHost, " \r\n\t/") {
		errorMessage = "The server host cannot contain spaces or slashes."
		return
	}
	if len(cleanHost) > SERVER_HOST_MAX_BYTES {
		errorMessage = "The server host is too long."
		return
	}

	cleanPort = common.DEFAULT_SERVER_PORT
	if len(portText) > 0 {
		value, ok := strconv.parse_int(portText, 10)
		if !ok || value < 1 || value > 65535 {
			errorMessage = "The port must be a number from 1 to 65535."
			return
		}
		cleanPort = i32(value)
	}
	hasServer = true
	return
}

// Whether another configured server than exceptServerID already has this address.
State_serverAddressTaken :: proc(
	state: ^State,
	host: string,
	port: i32,
	exceptServerID: int,
) -> bool {
	for server in state.config.servers {
		if server.id != exceptServerID &&
		   strings.equal_fold(server.host, host) &&
		   server.port == port {
			return true
		}
	}
	return false
}

// Moves server to a new address. Its label follows only when it was the automatic one (the
// old address), and its key is pinned afresh, since a different address is a different
// server. Returns false when the address did not change.
Server_setAddress :: proc(server: ^Server, host: string, port: i32) -> bool {
	if strings.equal_fold(server.host, host) && server.port == port {
		return false
	}
	oldLabel := serverLabel(server.host, server.port)
	defer delete(oldLabel)
	// Keep a name the user chose; only an automatic label follows the address.
	if server.name == oldLabel {
		oldShort := getShortServerName(server.name)
		defer delete(oldShort)
		shortWasAutomatic := server.short_name == oldShort
		delete(server.name)
		server.name = serverLabel(host, port)
		if shortWasAutomatic {
			delete(server.short_name)
			server.short_name = getShortServerName(server.name)
		}
	}
	delete(server.host)
	server.host = strings.clone(host)
	server.port = port
	Server_setPins(server, "", "")
	return true
}

// A server's label in the rail tooltip and headers: the host, plus the port when it is not
// the default.
serverLabel :: proc(host: string, port: i32, allocator := context.allocator) -> string {
	if port == common.DEFAULT_SERVER_PORT {
		return strings.clone(host, allocator)
	}
	return fmt.aprintf("%s:%d", host, port, allocator = allocator)
}

State_openSettings :: proc(state: ^State, tab := SettingsTab.General) {
	// The settings screen takes the whole window; a server's own settings close behind it.
	State_closeServerSettings(state)
	State_settingsImportCancel(state)
	state.settingsOpen = true
	form := &state.settings
	form.tab = tab
	form.scroll = .Top
	State_settingsReloadName(state)
	delete(form.error)
	form.error = ""
	// First run edits the one server it asks for. Later, General only adds servers: an
	// existing server's address is changed in its own Server settings.
	editID := 0
	if State_needsFirstRunSetup(state.config) {
		editID = state.selected_server_id
		if _, ok := State_serverConfig(state, editID); !ok {
			editID = len(state.config.servers) > 0 ? state.config.servers[0].id : 0
		}
	}
	State_settingsEditServer(state, editID)
	State_settingsTabShown(state)
}

@(private = "file")
State_settingsTabShown :: proc(state: ^State) {
	if state.settings.tab == .Storage {
		State_storageCancelDelete(state)
		State_messageCacheRequestUsage(state)
	} else if state.settings.tab == .Keys {
		if state.devices.page == .Add || state.devices.page == .NewAccountBackup {
			// Both show the same form. What was suggested or typed there is not for an export here.
			State_keyBackupForget(state)
			State_devicesShowPage(state, .List)
		}
		// What an export takes along.
		State_messageCacheRequestUsage(state)
	} else if state.settings.tab == .Devices {
		State_devicesShown(state)
	}
}

// Puts the config's display name into the form, as the server keeps it (#304): a name from before
// that rule must not stand in the way of saving the other settings. They leave it as it is
// (State_applySettings).
State_settingsReloadName :: proc(state: ^State) {
	setBuffer(&state.settings.displayName, common.nameCleaned(state.config.display_name))
}

State_selectSettingsTab :: proc(state: ^State, tab: SettingsTab) {
	if State_needsFirstRunSetup(state.config) {
		return
	}
	state.settings.tab = tab
	State_settingsTabShown(state)
}

// Closing is refused until first-run setup is complete, since there is nothing to show.
State_closeSettings :: proc(state: ^State) {
	if State_needsFirstRunSetup(state.config) {
		return
	}
	state.settingsOpen = false
	delete(state.settings.error)
	state.settings.error = ""
}

// Loads a server's address into the form; serverID 0 starts a new server.
State_settingsEditServer :: proc(state: ^State, serverID: int) {
	form := &state.settings
	form.editingServerID = 0
	form.useInviteCode = false
	clear(&form.serverHost)
	setBuffer(&form.serverPort, fmt.tprintf("%d", common.DEFAULT_SERVER_PORT))
	if server, ok := State_serverConfig(state, serverID); ok {
		form.editingServerID = serverID
		form.useInviteCode = server.use_invite_code
		setBuffer(&form.serverHost, server.host)
		setBuffer(&form.serverPort, fmt.tprintf("%d", server.port))
	}
}

// I have an invite code, on the first-run and add-server form: applied with the form.
State_toggleSettingsInviteCode :: proc(state: ^State) {
	state.settings.useInviteCode = !state.settings.useInviteCode
}

// Remove location and camera details from photos, on the Files tab: applied and saved at once, for
// files attached from then on.
State_toggleRemovePhotoDetails :: proc(state: ^State) {
	Config_setRemovePhotoDetails(&state.config, !Config_removePhotoDetails(state.config))
	State_saveConfig(state)
}

// Validates and applies the form. Returns false (with form.error set) when nothing changed.
State_applySettings :: proc(state: ^State) -> bool {
	form := &state.settings
	editingServer, editingExisting := State_serverConfig(state, form.editingServerID)
	requireServer := len(state.config.servers) == 0 || editingExisting
	input, errorMessage := validateSettings(
		string(form.displayName[:]),
		string(form.serverHost[:]),
		string(form.serverPort[:]),
		requireServer,
	)
	if len(errorMessage) > 0 {
		SettingsForm_setError(form, errorMessage)
		return false
	}
	if input.hasServer &&
	   State_serverAddressTaken(state, input.host, input.port, form.editingServerID) {
		SettingsForm_setError(form, "That server is already in your list.")
		return false
	}

	// The field started with the cleaned name: one that nobody changed stays as it was.
	if input.displayName != common.nameCleaned(state.config.display_name) {
		delete(state.config.display_name)
		state.config.display_name = strings.clone(input.displayName)
	}

	addedServerID := 0
	if input.hasServer && editingExisting {
		Server_setAddress(editingServer, input.host, input.port)
		// A rebuilt transport reads the flag from the config; a kept one is told below.
		editingServer.use_invite_code = form.useInviteCode
	} else if input.hasServer {
		addedServerID = 1
		for server in state.config.servers {
			addedServerID = max(addedServerID, server.id + 1)
		}
		name := serverLabel(input.host, input.port)
		append(
			&state.config.servers,
			Server {
				id = addedServerID,
				name = name,
				short_name = getShortServerName(name),
				host = strings.clone(input.host),
				port = input.port,
				use_invite_code = form.useInviteCode,
			},
		)
	}

	State_saveConfig(state)
	State_reconfigureNetwork(state)
	if input.hasServer && editingExisting {
		// use_invite_code, or a link's invite still waiting (#108).
		State_applyRegistering(state, form.editingServerID)
	}
	state.settingsOpen = false
	delete(form.error)
	form.error = ""
	if addedServerID != 0 {
		State_switchToServer(state, addedServerID)
	}
	return true
}

// Removes a server from the config and disconnects it. Removing the last one returns to the
// first-run screen. The messages cached from it go too (#85), which the confirmations say; its
// pins stay, for when it is added again.
State_settingsRemoveServer :: proc(state: ^State, serverID: int) {
	if State_messageCacheGoesWithServer(state, serverID) {
		server, _ := State_serverConfig(state, serverID)
		State_messageCacheDeleteServer(state, server.pinned_server_fingerprint)
	}
	for index in 0 ..< len(state.config.servers) {
		if state.config.servers[index].id == serverID {
			Server_deinit(&state.config.servers[index])
			ordered_remove(&state.config.servers, index)
			break
		}
	}
	State_saveConfig(state)
	State_reconfigureNetwork(state)
	if state.settingsOpen {
		// Only first run edits an existing server's address here.
		editID := State_needsFirstRunSetup(state.config) ? state.selected_server_id : 0
		State_settingsEditServer(state, editID)
	}
}

@(private = "file")
State_removeServerRoomCache :: proc(state: ^State, serverID: int) {
	State_closeRoomEditorForServer(state, serverID)
	if index := State_serverRoomCacheIndex(state^, serverID); index >= 0 {
		ServerRoomCache_deinit(&state.server_room_caches[index])
		ordered_remove(&state.server_room_caches, index)
	}
	// A different address or name is a different account, so its conversations go too, and
	// its key store is loaded again (pins are per server key, keystore.odin).
	State_removeServerDirectCache(state, serverID)
	State_removeServerMessageSync(state, serverID)
	State_removeServerE2EE(state, serverID)
	State_removeServerRoomLogs(state, serverID)
	State_removeServerRoomChains(state, serverID)
	State_sentMessagesReset(state, serverID, removed = true)
	State_directEditsReset(state, serverID, removed = true)
	State_attachmentsForgetServer(state, serverID)
	State_forgetRegistrationRequests(state, serverID)
}

// A live transport can be kept across a settings change only if nothing it connects with
// changed: the address, the name it signs in with on this server (its own display name or the
// global one), and the pinned key ("Forget key" clears the pin, which reconnects only that
// server). isDevice is false when only the key of this computer changed: it signs in again, for the
// same account on the same server. Called only while the network worker is stopped, so the
// transport's fields are stable and every Connected event that pinned a key has already reached the
// config.
ClientServerTransport_matchesConfig :: proc(
	transport: ^ClientServerTransport,
	server: Server,
	config: Config,
) -> (
	isAccount, isDevice: bool,
) {
	deviceKey, keyOK := Config_deviceKey(config)
	isDevice = keyOK && transport.clientDeviceKey == deviceKey
	isAccount =
		!transport.configInvalid &&
		transport.serverID == server.id &&
		transport.serverHost == server.host &&
		transport.serverPort == server.port &&
		transport.nickname == Server_displayName(server, config) &&
		transport.pinnedServerPublicKey == server.pinned_server_public_key
	return
}

// Rebuilds the transport list from the config. Servers whose address and nickname did not
// change keep their sessions; the others reconnect from scratch and lose their room caches,
// since a different address or name is a different account. After a change of this computer's own
// key they only sign in again, and keep what is queued. renameServerID (0 for none) does too,
// although nothing changed, and is asked for the display name that is set here. The worker is
// stopped while the array changes, because it holds a slice of it.
State_reconfigureNetwork :: proc(state: ^State, renameServerID := 0) {
	wasRunning := state.networkWorker != nil
	State_stopNetwork(state)

	// A link's invite whose server went or whose pinned key changed is dropped (D19).
	State_dropStaleLinkInvite(state)
	previous := state.serverTransports
	rebuilt := make([dynamic]ClientServerTransport, 0, len(state.config.servers))
	for server in state.config.servers {
		reused, signsInAgain := false, false
		for index in 0 ..< len(previous) {
			transport := &previous[index]
			isAccount, isDevice := ClientServerTransport_matchesConfig(
				transport,
				server,
				state.config,
			)
			if !isAccount || server.id == renameServerID {
				continue
			}
			if isDevice {
				append(&rebuilt, transport^)
				transport^ = {}
				reused = true
			}
			signsInAgain = !isDevice
			break
		}
		if reused {
			continue
		}
		append(&rebuilt, ClientServerTransport_initForServer(server, state.config))
		transport := &rebuilt[len(rebuilt) - 1]
		// The new transport starts from use_invite_code; a link's invite keeps it on (#108).
		transport.registering = State_serverRegistering(state, server)
		ClientServerTransport_requestConnect(transport, {})
		if signsInAgain {
			lost := ClientTransportRuntimeEvent {
				kind     = .Disconnected,
				serverID = server.id,
			}
			State_connectionLost(state, &lost)
		} else {
			State_removeServerRoomCache(state, server.id)
		}
		State_resetServerConnection(state, transport)
		if server.id == renameServerID {
			State_e2eeServer(state, server.id).renameAsked = true
		}
	}
	// A removed server's session ends here. Its key store stays on the disk.
	for &connection in state.serverConnections {
		if _, ok := State_serverConfig(state, connection.serverID); !ok {
			State_e2eeHeardUntil(state, connection.serverID)
		}
	}
	// Whatever was not moved belongs to a removed or changed server; this closes it.
	ClientTransportCatalog_deinit(&previous)
	state.serverTransports = rebuilt

	for index := len(state.serverConnections) - 1; index >= 0; index -= 1 {
		serverID := state.serverConnections[index].serverID
		if _, ok := State_serverConfig(state, serverID); !ok {
			State_removeServerConnection(state, serverID)
			State_removeServerRoomCache(state, serverID)
		}
	}

	if _, ok := State_serverConfig(state, state.selected_server_id); !ok {
		state.selected_server_id = 0
		state.selected_channel_id = 0
		State_closeDirectConversation(state)
		if len(state.config.servers) > 0 {
			state.selected_server_id = state.config.servers[0].id
			state.selected_channel_id = common.GENERAL_ROOM_ID
		}
	}
	state.selected_transport_index = State_selectedTransportIndexForServerID(
		state^,
		state.selected_server_id,
	)
	State_closeServerSettingsIfServerGone(state)
	if State_needsFirstRunSetup(state.config) && !state.settingsOpen {
		State_openSettings(state)
	}

	if wasRunning {
		State_startNetwork(state, state.networkWake, state.networkWakeData)
	}
	State_voiceResumeAfterReconfigure(state)
}
