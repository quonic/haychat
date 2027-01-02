package server

import "../common"
import "base:runtime"
import "core:c/libc"
import "core:crypto"
import "core:encoding/cbor"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"

import "core:time"
import "core:unicode/utf8"

PendingDBRequestType :: enum {
	ResolveUserIdentity,
	ListRooms,
	PostChatMessage,
	GetRoomHistory,
	// Room management: each statement checks ManageRooms itself (protocol 23).
	CreateRoom,
	EditRoom,
	ListEditRoomRecipients,
	DeleteRoom,
	PostDirectMessage,
	GetDirectHistory,
	ListDirectConversations,
	ListUsers,
	JoinVoiceMemberCheck,
	MarkRead,
	// An admin action on an account (router_admin.odin); one statement checks the role too.
	AdminUserAction,
	// Protocol 15 (router_room_access.odin): an add, remove, leave or member fetch, whose one
	// statement checks the requester and the room's mode, and the admin's room list.
	RoomMemberAction,
	AdminListRooms,
	// Account encryption keys (router_encryption_keys.odin, protocol 16).
	PublishEncryptionKey,
	FetchUserKeys,
	FetchUserKeyDigests, // protocol 43 (#259)
	// Encrypted rooms' member logs (router_room_log.odin, protocol 18).
	AppendRoomLog,
	FetchRoomLog,
	// Sender chains in encrypted rooms (router_room_keys.odin, protocol 19).
	StoreRoomKeyEnvelope,
	FetchRoomKeys,
	RoomKeyRequestCheck,
	// Protocol 34 (#78): a rejected envelope, never answered.
	RejectRoomKeyEnvelope,
	// Roles (router_roles.odin, protocol 23): the role list, and an admin's role change whose
	// one statement checks the role and the guards.
	ListRoles,
	RoleAction,
	// Room permissions (router_room_permissions.odin, protocol 24): a fetch or a set of a room's
	// grants, whose one statement checks ManageRooms or the room's EditRoom.
	RoomPermissions,
	// Registration (router_registration.odin, protocol 25): a message about an account waiting
	// for the database to say who may see it (no peer), the restricted accounts loaded at start
	// (no peer), a ClientRegister, an invite create, list or revoke, a request list or
	// decision, and the registration mode.
	VisibleRecipients,
	LoadRestrictedUsers,
	// #116 (router_database_changes.odin): accounts whose restriction changed in the database,
	// read again (no peer).
	RestrictedChanges,
	// #75 (router_known_accounts.odin, router_database_changes.odin): every account and role,
	// loaded at start and at each resync, and those that changed in the database, read again
	// (no peer).
	LoadKnownAccounts,
	// Protocol 55 (#86, router_devices.odin): devices in the member logs, at a start and after a
	// lost database connection.
	RepairDevices,
	AccountChanges,
	Register,
	InviteAction,
	// #164: a session's invite list read again because a room change revoked codes in it. The
	// session did not ask, so a failure is not answered.
	InviteListUpdate,
	RegistrationRequests,
	RegistrationMode,
	// Attachments (router_attachments.odin, protocol 26): one statement of a transfer step, the
	// sweeper or the startup scan. It outlives its peer's disconnect: the session ID below
	// decides whether anyone is still there to answer.
	Attachment,
	// Message edits and deletes (router_message_edits.odin, protocol 30): an edit, a delete or
	// an edit fetch, whose one statement checks everything. It outlives its peer's disconnect
	// like Attachment, so an applied delete always removes its files and tells the readers.
	MessageChange,
	// Member log repair (router_room_log_repair.odin, protocol 35): a status or a truncation.
	// It outlives its peer's disconnect like MessageChange, so an applied truncation is always
	// fanned out. adminAction is TruncateRoomLog for a truncation.
	RoomLogRepair,
	// Message reports (router_message_reports.odin, protocol 48): a report filed, listed or
	// closed, or the retention pass (no peer). It outlives its peer's disconnect like
	// MessageChange, so a stored change is always announced to the report's handlers.
	MessageReport,
	// Video settings (video.odin, protocol 36): the startup load (no peer) and an admin's change.
	LoadVideoSettings,
	VideoSettings,
	// Protocol 47 (router_moderation.odin): a page of the moderation log, and the bans.
	ModerationLog,
	ListBans,
	// Protocol 61 (#467): when the newest accounts were made (router_moderation.odin), and a new
	// account for an old one (router_replace_account.odin), which outlives its peer's disconnect
	// like AdminUserAction.
	NewAccounts,
	ReplaceAccount,
	// Protocol 50 (router_devices.odin, #86): device lists stored or fetched, or a sign-in number
	// confirmed. It outlives its peer's disconnect like MessageChange, so a stored list always
	// ends the sessions it removes and reaches those who see the account.
	Devices,
	// Protocol 59 (router_own_devices.odin, #86): messages between an account's computers, stored,
	// fetched, confirmed or dropped for their age (no peer).
	OwnDevices,
	// Protocol 60 (router_lost_device.odin, #86): the server's help against somebody whom a lost
	// computer let into an encrypted room. It outlives its peer's disconnect like MessageChange,
	// so the members always get the entry.
	RemoveAddedByLost,
	// Protocol 53 (router_message_sync.odin, #85): what changed in one conversation, which direct
	// conversations changed, and a device's marks, which are never answered.
	SyncMessages,
	ChangedDirects,
	SyncMarks,
}

PendingDBRequest :: struct {
	requestID:        u64,
	peerID:           u32,
	requestType:      PendingDBRequestType,
	roomID:           int,
	name:             string,
	description:      string,
	// Room member mutations: the member. Direct messages and history: the peer account.
	targetUserID:     int,
	// Mark-read: which kind of conversation roomID or targetUserID names.
	readMarkerKind:   common.ReadMarkerKind,
	recipientUserIDs: [dynamic]int,
	// ClientJoinVoice: the flags the joiner asked for, applied once the membership check passes,
	// and whether it is the client's automatic re-join (protocol 13).
	voiceMuted:       bool,
	voiceDeafened:    bool,
	voiceRejoin:      bool,
	// Room create and edit: the room type asked for (protocol 14), and the access mode, the
	// history setting and whether the creator joins (protocol 15).
	roomType:         common.RoomType,
	roomAccess:       common.RoomAccess,
	roomHistory:      common.RoomHistoryVisibility,
	creatorJoins:     bool,
	// Room create and edit (protocol 18): the encrypted flag asked for.
	roomEncrypted:    bool,
	// RoomMemberAction: which one.
	roomMemberAction: common.RoomMemberAction,
	// Admin actions (protocol 14): which one, who asked, and its flag (isAdmin, locked, or
	// banned). name holds a rename's nickname and description a kick or ban reason.
	adminAction:      common.AdminAction,
	requesterUserID:  int,
	adminFlag:        bool,
	// RoleAction (protocol 23): which role statement, and the role it names (0 for a create).
	roleAction:       common.DatabaseRoleAction,
	roleID:           int,
	// RoomPermissions (protocol 24): a fetch or a set of a room's grants.
	roomPermissionsAction: common.DatabaseRoomPermissionsAction,
	// VisibleRecipients (protocol 25): the message (owned) and the session it skips.
	visibility:            MainRouterVisibilityPayload,
	excludePeerID:         u32,
	// Register (protocol 25) and ResolveUserIdentity: the applicant's identity key, for the
	// account announced when the session that asked is gone.
	identityPublicKey:     common.IdentityPublicKeyBytes,
	// The session that asked, for every request that outlives its peer's disconnect
	// (MainRouterState_askingSession). Attachment (protocol 26): the step, the blob, the
	// client's begin request ID, the declared size, and a download's start offset.
	sessionID:             common.SessionID,
	attachmentAction:      common.DatabaseAttachmentAction,
	blobID:                common.AttachmentBlobID,
	attachmentRequestID:   u32,
	attachmentSize:        u64,
	attachmentOffset:      u64,
	// Removals (protocol 29): the page's cursor, echoed in ServerAdminAttachmentRemovals.
	attachmentBeforeID:    int,
	// ModerationLog and ListBans (protocol 47): the page's cursor and (protocol 51) whose entries,
	// echoed in ServerAdminModerationLog and ServerAdminBans.
	moderationBeforeID:    int,
	moderationFilter:      common.ModerationLogFilter,
	// MessageChange (protocol 30): which statement, the message, a DM's peer, and whether a
	// room delete is moderation (no signature). sessionID and targetUserID (the requester) say
	// who asked; roomID names the room.
	messageChangeAction:   common.DatabaseMessageChangeAction,
	messageID:             int,
	messageChangePeerID:   int,
	messageModeration:     bool,
	// MessageReport (protocol 48): which request, and what its answer echoes. messageID,
	// sessionID and targetUserID as for MessageChange.
	messageReport:         MessageReportPending,
	// PostChatMessage and PostDirectMessage (protocol 42): the send's own client message ID, for
	// the refusal that names it. Zero for every other request.
	clientMessageID:       common.ClientMessageID,
	// #329: the first answer was lost, and this asks what became of the request
	// (router_unknown_outcomes.odin). requesterUserID is whose it is.
	outcomeLookup:         bool,
	// RegistrationMode: the mode asked for.
	registrationMode:      common.RegistrationMode,
	// What a ServerSealRefused names (protocol 49): MessageChange's edit, and
	// StoreRoomKeyEnvelope's epoch and chain (roomID names the room).
	editClientMessageID:   common.ClientMessageID,
	sealEpoch:             int,
	sealChainID:           common.ChainID,
	// Register (#105): the applicant's address, and whether a sign-up request token was
	// reserved for it (router_registration_limits.odin).
	registrationAddress:         RegistrationAddress,
	registrationRequestReserved: bool,
	// RestrictedChanges and AccountChanges: the accounts and roles asked for (owned), so a read
	// that fails is asked again (DatabaseChangesRetry, router_database_changes.odin).
	changedUserIDs:              [dynamic]int,
	changedRoleIDs:              [dynamic]int,
	// Devices (protocol 50): which action.
	devicesAction:               common.DatabaseDevicesAction,
	// OwnDevices (protocol 59): which action, and the sender's number of the message.
	ownDevicesAction:            common.DatabaseOwnDevicesAction,
	ownDeviceMessage:            u64,
	// SyncMessages and ChangedDirects (protocol 53): what was asked after, which the answer
	// repeats, also when the database has none. roomID and targetUserID name the conversation.
	syncAfterChangeID:           int,
	// PublishEncryptionKey and Devices: the key change that was taken for it, which comes back if
	// nothing is stored (MainRouterState_settleEncryptionKeyChange).
	keyChange:                   EncryptionKeyChange,
}

PendingDBRequest_deinit :: proc(request: PendingDBRequest) {
	delete(request.name)
	delete(request.description)
	delete(request.recipientUserIDs)
	delete(request.changedUserIDs)
	delete(request.changedRoleIDs)
	visibility := request.visibility
	MainRouterVisibilityPayload_deinit(&visibility)
}

RouterPeerSession :: struct {
	transport:                 common.TransportState,
	clientNickname:            string,
	// Protocol 50 (#86): the device that signs in and the account it names. Like the name they come
	// with ClientAuthRequest: until then the session is nobody's (protocol 56, #290).
	clientDeviceKey:           common.DevicePublicKeyBytes,
	clientIdentityPublicKey:   common.IdentityPublicKeyBytes,
	// What opens the ClientAuthRequest, wiped by it (common/handshake.odin).
	handshake:                 common.ServerHandshake,
	sessionID:                 common.SessionID,
	isAuthenticated:           bool,
	authenticatedUserID:       int,
	// The account's effective server permissions (protocol 25 reads ApproveRegistrations for
	// D17 and D18), kept current with ServerAccountUpdated.
	permissions:               common.ServerPermissions,
	// Registration (protocol 25, router_registration.odin): the session got
	// ServerRegistrationRequired and may send only ClientRegister and Ping; when it started,
	// how many ClientRegisters it sent, and whether one is in the database now.
	isRegistering:             bool,
	registeringSince:          time.Tick,
	registerAttempts:          int,
	registerInFlight:          bool,
	// #105, #258 (router_registration_limits.odin): the peer address the sign-up and handshake
	// limits count against, set when ENet reports the connection, and the registration mode the
	// session was told when it started signing up.
	peerAddress:               RegistrationAddress,
	registrationMode:          common.RegistrationMode,
	// #419: when ENet reported the connection, which is what a sign-in's time runs from
	// (MainRouterState_expireSignIns). Like peerAddress it outlives a new ClientHello.
	connectedAt:               time.Tick,
	// The reason of an unencrypted refusal was logged for this connection already
	// (MainRouterState_logUnsealedRefusal). Like peerAddress it outlives a new ClientHello.
	unsealedRefusalLogged:     bool,
	// Protocol 34 (#78): ClientRejectRoomKeyEnvelope's limit, at most
	// common.ROOM_KEY_REJECTS_PER_MINUTE in the minute that started at roomKeyRejectWindow.
	roomKeyRejectWindow:       time.Tick,
	roomKeyRejects:            int,
	// Protocol 47 (#113): the same for kicks, bans and unbans, at most
	// common.ADMIN_REMOVALS_PER_MINUTE.
	adminRemovalWindow:        time.Tick,
	adminRemovals:             int,
	// Protocol 48 (#267): the requests about message reports this session may still send
	// (MainRouterState_takeMessageReportRequest).
	messageReportRequests:     RequestBucket,
	// Protocol 53 (#85): the ClientSyncMarks this session may still send
	// (MainRouterState_takeSyncMarksRequest).
	syncMarksRequests:         RequestBucket,
	// Protocol 50 (#86, router_devices.odin): the rest of ClientAuthRequest's claims, and the
	// device lists that the session brought to sign in (owned), which are stored with an account
	// that it creates later.
	registering:               bool,
	renameAccount:             bool,
	deviceLists:               [dynamic][]u8,
	// The session got ServerDeviceListRequired and may send only ClientStoreDeviceLists and Ping:
	// since when, and whether some are in the database now.
	isBringingLists:           bool,
	bringingListsSince:        time.Tick,
	deviceListsInFlight:       bool,
	// How many ClientStoreDeviceLists it sent: until it signed in all of them, and then those in
	// the minute that started at deviceListWindow.
	deviceListPackets:         int,
	deviceListWindow:          time.Tick,
	// Its ClientFetchDeviceLists, and whether it confirmed its sign-in number: once.
	deviceListFetches:         RequestBucket,
	signInConfirmed:           bool,
	// Protocol 57: the account has other devices, which hear when this one leaves.
	sharesAccount:             bool,
	// Protocol 59 (router_own_devices.odin): the messages for the account's other devices that this
	// session may still send, and its questions and confirmations about those for itself.
	ownDeviceMessages:         RequestBucket,
	ownDeviceRequests:         RequestBucket,
	// Protocol 60 (router_lost_device.odin): the ClientRemoveAddedByLost that it may still send.
	lostDeviceHelpRequests:    RequestBucket,
	// Protocol 54: the older encryption keys that the device says it still has (ClientHeldKeys).
	heldKeys:                  [common.HELD_KEYS_MAX]common.EncryptionKeyID,
	heldKeyCount:              int,
	// Protocol 55: the name of the encryption key that the device published in this session (zero
	// until the database has it), and its upload in parts.
	encryptionKeyID:           common.EncryptionKeyID,
	upload:                    EnvelopeUpload,
}

@(private)
mainInterruptContext: runtime.Context

@(private)
mainInterruptRequested := false

@(private)
mainInterruptShutdownQueued := false

registerMainInterruptHandler :: proc() {
	mainInterruptContext = context
	libc.signal(libc.SIGINT, proc "cdecl" (_: i32) {
		context = mainInterruptContext
		mainInterruptRequested = true
		fmt.println("[Main] SIGINT received, requesting shutdown")
	})
}

queueMainInterruptShutdown :: proc(pm: ^ProcessManager) {
	if mainInterruptShutdownQueued {
		return
	}

	mainInterruptRequested = false
	mainInterruptShutdownQueued = true
	fmt.println("[Main] Received SIGINT (Ctrl+C), starting graceful shutdown")

	mainContext := IPC_Server_Context{}
	IPC_Server_send(&mainContext, pm.config.mainEndpoint, ProcessShutdown{})
}

// What the database worker's start may take without its migrations, which have no limit (#327):
// connecting, after a wait for another server's lock on the database to go (#74), and once more
// what is left to do after the migrations.
DATABASE_STARTUP_ACK_TIMEOUT :: 6 * time.Second + DATABASE_SERVER_LOCK_START_WAIT

// When the log says that a migration is still running: after the first of these, and then each time
// it has taken twice as long as at the last report, or the second one longer.
DATABASE_MIGRATION_REPORT_FIRST :: 10 * time.Second
DATABASE_MIGRATION_REPORT_MAX :: 5 * time.Minute

// The next report of a migration whose last one was after reported; 0 before the first.
databaseMigrationNextReport :: proc(reported: time.Duration) -> time.Duration {
	return(
		reported +
		clamp(reported, DATABASE_MIGRATION_REPORT_FIRST, DATABASE_MIGRATION_REPORT_MAX) \
	)
}

RouterPeerSession_init :: proc() -> RouterPeerSession {
	return RouterPeerSession{transport = common.TransportState_init(.Server)}
}

RouterPeerSession_deinit :: proc(session: ^RouterPeerSession) {
	EnvelopeUpload_deinit(&session.upload)
	delete(session.clientNickname)
	common.deviceListsDelete(&session.deviceLists)
	common.TransportState_deinit(&session.transport)
	common.ServerHandshake_wipe(&session.handshake)
	session^ = {}
}

MainRouterState :: struct {
	connectedPeers:           map[u32]bool,
	peerSessions:             map[u32]RouterPeerSession,
	pendingDatabaseRequests:  map[u64]PendingDBRequest,
	// #329: requests whose answer was lost, until the database is back and they are asked for
	// (router_unknown_outcomes.odin). They own no memory.
	unknownOutcomes:          [dynamic]PendingDBRequest,
	nextRequestID:            u64,
	serverIdentityPrivateKey: common.IdentityPrivateKeyBytes,
	serverIdentityPublicKey:  common.IdentityPublicKeyBytes,
	adminPublicKey:           common.IdentityPublicKeyBytes,
	hasAdminPublicKey:        bool,
	// Voice control plane (voice.odin): roomID -> its voice session, removed when empty, and
	// peerID -> the room that session is in.
	voiceRooms:               map[int]VoiceRoomState,
	peerVoiceRoom:            map[u32]int,
	// When voice key wraps were last dropped to stay below VOICE_KEY_WRAPS_MAX_BYTES.
	voiceWrapsDroppedAt:      time.Tick,
	// roomID -> the newest member log head the router has seen applied (ServerRoomLog
	// fan-out), kept whether or not the room has a voice session. A room's first voice join
	// seeds its log head from the newer of this and the join check's, so an append that
	// lands while that check is in the database is not lost (#77). Removed when a room is
	// deleted.
	roomLogHeads:             map[int]common.RoomLogHead,
	// Voice datagrams that reached the router. The network thread's relay consumes channel 2,
	// so this stays 0 unless something routes voice here by mistake.
	unexpectedVoiceDatagrams: u64,
	// Protocol 25 (router_registration.odin): every restricted account (loaded at start, kept
	// current by the router), and the invite code each pending ClientCreateInvite generated,
	// by request ID, wiped once answered.
	restrictedUserIDs:        map[int]bool,
	pendingInviteCodes:       map[u64]common.InviteCodeBytes,
	// #116: restrictedUserIDs was loaded once, so a later load (a resync after the database
	// change listener connected) applies what differs instead of replacing it.
	restrictedUsersLoaded:    bool,
	// #75 (router_known_accounts.odin): what clients were last told of every account and role
	// (owned entries), and whether it was loaded once, as for restrictedUsersLoaded.
	knownAccounts:            map[int]common.DatabaseAccountState,
	knownRoles:               map[int]common.RoleSummary,
	knownAccountsLoaded:      bool,
	// Reads of changes made in the database that failed (router_database_changes.odin).
	databaseChangesRetry:     DatabaseChangesRetry,
	// #276: the database worker has no connection and refuses every request
	// (router_database_connection.odin).
	databaseDisconnected:     bool,
	// Protocol 55 (#86): since when, until the router has read again which devices accounts have
	// (MainRouterState_repairDevices). Zero otherwise.
	databaseLostAt:           time.Tick,
	// The log's lines about sign-ins that met an error which passes by itself (#328).
	passingSignInErrors:      LogRepeats,
	// Protocol 26 (router_attachments.odin): uploads, downloads and storage steps.
	attachments:              RouterAttachmentState,
	// When the next retention pass over closed message reports is due (protocol 48).
	nextMessageReportSweep:   time.Tick,
	// The same for old messages between an account's computers (protocol 59).
	nextOwnDevicesExpiry:     time.Tick,
	// #105, #258 (router_registration_limits.odin): each address's sign-up and handshake
	// buckets, in memory only.
	registrationAddresses:    map[RegistrationAddress]RegistrationAddressEntry,
	// Protocol 49 (router_encryption_keys.odin): what each device published last and how many
	// changes it has left, in memory only.
	encryptionKeyChanges:     map[EncryptionKeyDevice]EncryptionKeyChanges,
	// Protocol 36 (video.odin): the video settings, streams, subscriptions and the allocator.
	video:                    VideoRouterState,
	// Video datagrams that reached the router. The network thread's relay consumes channel 3,
	// so this stays 0 unless something routes video here by mistake.
	unexpectedVideoDatagrams: u64,
}

MainRouterState_init :: proc(pm: ^ProcessManager) -> MainRouterState {
	state := MainRouterState {
		connectedPeers          = make(map[u32]bool),
		peerSessions            = make(map[u32]RouterPeerSession),
		pendingDatabaseRequests = make(map[u64]PendingDBRequest),
		nextRequestID           = 1,
		voiceRooms              = make(map[int]VoiceRoomState),
		peerVoiceRoom           = make(map[u32]int),
		roomLogHeads            = make(map[int]common.RoomLogHead),
		restrictedUserIDs       = make(map[int]bool),
		knownAccounts           = make(map[int]common.DatabaseAccountState),
		knownRoles              = make(map[int]common.RoleSummary),
		pendingInviteCodes      = make(map[u64]common.InviteCodeBytes),
		attachments             = RouterAttachmentState_init(),
		registrationAddresses   = make(map[RegistrationAddress]RegistrationAddressEntry),
		encryptionKeyChanges    = make(map[EncryptionKeyDevice]EncryptionKeyChanges),
		video                   = VideoRouterState_init(),
	}

	serverPrivateKey, privateKeyOK := common.identityPrivateKeyFromHex(pm.config.serverPrivateKey)
	if privateKeyOK {
		state.serverIdentityPrivateKey = serverPrivateKey
	}

	serverPublicKey, publicKeyOK := common.identityPublicKeyFromHex(pm.config.serverPublicKey)
	if publicKeyOK {
		state.serverIdentityPublicKey = serverPublicKey
	}

	if len(pm.config.adminPublicKey) > 0 {
		state.adminPublicKey, state.hasAdminPublicKey = common.identityPublicKeyFromHex(
			pm.config.adminPublicKey,
		)
	}

	return state
}

MainRouterState_deinit :: proc(state: ^MainRouterState) {
	// By reference, so each stored transport is wiped, not a copy of it.
	for _, &session in state.peerSessions {
		RouterPeerSession_deinit(&session)
	}
	for _, request in state.pendingDatabaseRequests {
		PendingDBRequest_deinit(request)
	}
	delete(state.connectedPeers)
	delete(state.peerSessions)
	delete(state.pendingDatabaseRequests)
	delete(state.unknownOutcomes)
	delete(state.roomLogHeads)
	delete(state.restrictedUserIDs)
	MainRouterState_clearKnownAccounts(state)
	delete(state.knownAccounts)
	delete(state.knownRoles)
	DatabaseChangesRetry_deinit(&state.databaseChangesRetry)
	MainRouterState_wipeInviteCodes(state)
	delete(state.pendingInviteCodes)
	delete(state.registrationAddresses)
	delete(state.encryptionKeyChanges)
	MainRouterState_voiceFreeState(state)
	VideoRouterState_deinit(&state.video)
	RouterAttachmentState_deinit(&state.attachments)
}

// Wipes and forgets every pending invite code.
MainRouterState_wipeInviteCodes :: proc(state: ^MainRouterState) {
	for _, &code in state.pendingInviteCodes {
		crypto.zero_explicit(&code, size_of(code))
	}
	clear(&state.pendingInviteCodes)
}

MainRouterState_generateRequestID :: proc(state: ^MainRouterState) -> u64 {
	id := state.nextRequestID
	state.nextRequestID += 1
	return id
}

MainRouterState_setPeerSession :: proc(
	state: ^MainRouterState,
	peerID: u32,
	session: RouterPeerSession,
) {
	state.peerSessions[peerID] = session
}

MainRouterState_getPeerSession :: proc(
	state: ^MainRouterState,
	peerID: u32,
) -> (
	RouterPeerSession,
	bool,
) {
	session, ok := state.peerSessions[peerID]
	return session, ok
}

MainRouterState_ensurePeerSession :: proc(
	state: ^MainRouterState,
	peerID: u32,
) -> RouterPeerSession {
	session, ok := MainRouterState_getPeerSession(state, peerID)
	if ok {
		return session
	}

	session = RouterPeerSession_init()
	MainRouterState_setPeerSession(state, peerID, session)
	return session
}

MainRouterState_removePeerSession :: proc(state: ^MainRouterState, peerID: u32) {
	// Deinit the stored entry in place: deinit on a copy would leave the entry's transport
	// keys in the map's memory after delete_key.
	if session, ok := &state.peerSessions[peerID]; ok {
		RouterPeerSession_deinit(session)
	}
	delete_key(&state.peerSessions, peerID)
}

// The session at peerID when it is still the one with sessionID, the session that asked.
// Every pending request that outlives its peer's disconnect (removePendingRequestsForPeer)
// answers only through it: ENet reuses peer IDs, so by the time the answer comes a new
// connection, even one of the same key, may hold the peer ID (#165, #166, #188). An unset
// session ID never matches.
MainRouterState_askingSession :: proc(
	state: ^MainRouterState,
	peerID: u32,
	sessionID: common.SessionID,
) -> (
	^RouterPeerSession,
	bool,
) {
	session, ok := &state.peerSessions[peerID]
	if !ok || sessionID == {} {
		return nil, false
	}
	current := session.sessionID
	asked := sessionID
	if !common.constantTimeEqual(current[:], asked[:]) {
		return nil, false
	}
	return session, true
}

MainRouterState_removePendingRequestsForPeer :: proc(state: ^MainRouterState, peerID: u32) {
	requestIDs := make([dynamic]u64)
	defer delete(requestIDs)

	for requestID, request in state.pendingDatabaseRequests {
		// A ClientRegister stays: its answer still tells the approvers of a new request. So does
		// an attachment step, which must finish what the storage worker started, (#329) a
		// message, whose readers must hear of it, and a new registration mode, of which
		// everybody must, (protocol 30) a message edit or delete, whose readers must too, (#165,
		// #166) the identity statement, which may have created an account or declined a request
		// that others must hear of, (protocol 47, #113) an action on an account: a kick or a ban
		// that the moderation log lists must also end the account's sessions, (protocol 48, #267)
		// a message report, whose handlers must hear of it, (protocol 50, #86) a device
		// list, which must end the sessions of a removed device, (protocol 55) an entry of a
		// member log, which members may be waiting for, (protocol 59) a message for the account's
		// other devices, which must get it, (protocol 60) a removal that the server writes
		// for a member, which is an entry of a member log too, and (protocol 61) an account that
		// takes another's place, which is a ban. Each carries the
		// asking session's ID and answers only it (MainRouterState_askingSession, #188).
		// The router's own reads (no peer, peerID 0, which ENet also gives a peer) stay too.
		if request.peerID == peerID &&
		   request.requestType != .LoadRestrictedUsers &&
		   request.requestType != .LoadVideoSettings &&
		   request.requestType != .RestrictedChanges &&
		   request.requestType != .LoadKnownAccounts &&
		   request.requestType != .RepairDevices &&
		   request.requestType != .AccountChanges &&
		   request.requestType != .Register &&
		   request.requestType != .ResolveUserIdentity &&
		   request.requestType != .Attachment &&
		   request.requestType != .PostChatMessage &&
		   request.requestType != .PostDirectMessage &&
		   request.requestType != .MessageChange &&
		   request.requestType != .RegistrationMode &&
		   request.requestType != .AdminUserAction &&
		   request.requestType != .ReplaceAccount &&
		   request.requestType != .MessageReport &&
		   request.requestType != .RoomLogRepair &&
		   request.requestType != .AppendRoomLog &&
		   request.requestType != .OwnDevices &&
		   request.requestType != .RemoveAddedByLost &&
		   request.requestType != .Devices {
			append(&requestIDs, requestID)
		}
	}

	for requestID in requestIDs {
		request := state.pendingDatabaseRequests[requestID]
		PendingDBRequest_deinit(request)
		delete_key(&state.pendingDatabaseRequests, requestID)
		MainRouterState_forgetInviteCode(state, requestID)
	}
}

// How a packet for a peer leaves the router (protocol 46, #290).
RouterPacketForm :: enum u8 {
	Plaintext, // the handshake: the session has no keys yet
	Sealed, // the session has its keys, whether or not it is signed in
	Unsendable, // the session had keys and has ended, or lacks keys it should have
}

// The form follows from the session alone, never from the message: from the moment
// handleClientAuthRequest activates the transport, everything the peer hears is sealed, the
// sign-in's answer (ServerAuthSuccess, ServerRegistrationRequired, ServerAuthFailure) first. A
// session that ended keeps its keys until it is removed (phase Failed), and falls back to
// nothing at all: its peer has had its last words, and anything more could only go out
// readable. A session marked signed in, registering or bringing lists without keys is a bug, and
// sends nothing.
RouterPeerSession_packetForm :: proc(session: ^RouterPeerSession) -> RouterPacketForm {
	if common.TransportState_canEncrypt(&session.transport) {
		return .Sealed
	}
	if common.TransportState_hasKeys(&session.transport) ||
	   session.isAuthenticated ||
	   session.isRegistering ||
	   session.isBringingLists {
		return .Unsendable
	}
	return .Plaintext
}

// What a peer without keys may be told: the handshake's own message and a refusal, neither of
// which says anything about an account (the database is asked only once the keys exist). This
// list can only refuse. It never makes a message readable, so a type missing from it is not
// sent, and one that carries account data cannot go out readable by a mistake elsewhere.
MainRouterState_isHandshakeMessage :: proc(messageType: common.MessageType) -> bool {
	#partial switch messageType {
	case .ServerHello, .ServerAuthFailure, .ServerProtocolError:
		return true
	}
	return false
}

MainRouterState_sendPeerPacket :: proc(pm: ^ProcessManager, peerID: u32, packetBytes: []u8) {
	IPC_Server_send(
		&pm.config.networkContext,
		pm.config.networkEndpoint,
		NetworkSendData{peerId = peerID, channel = .Chat, data = packetBytes},
	)
}

MainRouterState_sendPeerMessage :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	messageType: common.MessageType,
	payload: any,
) -> bool {
	// A peer without a session has sent nothing the router could read, so it has no keys.
	session, ok := MainRouterState_getPeerSession(state, peerID)
	form := ok ? RouterPeerSession_packetForm(&session) : RouterPacketForm.Plaintext
	switch form {
	case .Unsendable:
		return false
	case .Sealed:
		// Whatever answers a sign-in is padded (protocol 56, #290), so that its size does not say
		// that it is a ban, or how long the reason is. A session is marked signed in after its
		// ServerAuthSuccess went out (MainRouterState_completeAuthentication).
		sealedPacket, sealOK := common.sealPacketForSession(
			&session.transport,
			messageType,
			payload,
			padded = !session.isAuthenticated,
		)
		if !sealOK {
			fmt.printfln("[Main] Failed to seal packet for peer %d\n", peerID)
			return false
		}
		defer delete(sealedPacket.payload)

		packetBytes, packetErr := cbor.marshal(sealedPacket)
		if packetErr != nil {
			fmt.printfln(
				"[Main] Failed to encode sealed packet for peer %d: %v\n",
				peerID,
				packetErr,
			)
			return false
		}

		MainRouterState_setPeerSession(state, peerID, session)
		MainRouterState_sendPeerPacket(pm, peerID, packetBytes)
		return true
	case .Plaintext:
	}

	if !MainRouterState_isHandshakeMessage(messageType) {
		fmt.printfln("[Main] Not sending %v unencrypted to peer %d", messageType, peerID)
		return false
	}
	payloadBytes, payloadErr := cbor.marshal(payload)
	if payloadErr != nil {
		fmt.printfln("[Main] Failed to encode payload for peer %d: %v\n", peerID, payloadErr)
		return false
	}
	defer delete(payloadBytes)

	packet := common.Packet {
		messageType = messageType,
		payload     = payloadBytes,
	}

	packetBytes, packetErr := cbor.marshal(packet)
	if packetErr != nil {
		fmt.printfln("[Main] Failed to encode packet for peer %d: %v\n", peerID, packetErr)
		return false
	}

	MainRouterState_sendPeerPacket(pm, peerID, packetBytes)
	return true
}

// clientMessageID names the message send refused (protocol 42, #137), so the client knows which
// of the messages it is waiting for is not coming. It is only ever the ID the same session sent
// with the request being refused, from the decoded payload or its PendingDBRequest: never one
// from the database or another session. Zero, the default, for a refusal that answers no
// message send.
MainRouterState_sendProtocolError :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	message: string,
	clientMessageID := common.ClientMessageID{},
) {
	MainRouterState_logUnsealedRefusal(state, peerID, message)
	MainRouterState_sendPeerMessage(
		pm,
		state,
		peerID,
		common.MessageType.ServerProtocolError,
		common.ProtocolErrorResponse{message = message, clientMessageId = clientMessageID},
	)
}

// Logs why a peer without keys is refused (protocol 46, #290). Its client shows a sentence of
// its own instead of the reason, because it cannot tell who sent an unencrypted packet, so the
// log is the only place that says it, and says that this server refused at all. message is one
// of the router's fixed sentences: before the keys exist none carries anything of the client's.
//
// Once per connection, however many packets the peer sends before its disconnect is through:
// the network thread logs each connection too, so this never makes a flood of its own. The
// handshake rate limit's refusal is not logged here, but with the address and at debug level
// where it is decided (MainRouterState_handshakeAddressAdmits), and its client shows it.
MainRouterState_logUnsealedRefusal :: proc(state: ^MainRouterState, peerID: u32, message: string) {
	session, ok := &state.peerSessions[peerID]
	if !ok ||
	   session.unsealedRefusalLogged ||
	   message == common.HANDSHAKE_ADDRESS_RATE_MESSAGE ||
	   RouterPeerSession_packetForm(session) != .Plaintext {
		return
	}
	session.unsealedRefusalLogged = true
	fmt.printfln("[Main] Refused a sign-in on peer %d before it had keys: %s", peerID, message)
}

MainRouterState_disconnectPeer :: proc(pm: ^ProcessManager, peerID: u32) {
	IPC_Server_send(
		&pm.config.networkContext,
		pm.config.networkEndpoint,
		NetworkDisconnectPeer{peerId = peerID},
	)
}

MainRouterState_protocolViolation :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	message: string,
) {
	MainRouterState_sendProtocolError(pm, state, peerID, message)
	if session, ok := MainRouterState_getPeerSession(state, peerID); ok {
		wasAuthenticated := session.isAuthenticated
		session.transport.phase = .Failed
		session.isAuthenticated = false
		session.isRegistering = false
		session.isBringingLists = false
		MainRouterState_setPeerSession(state, peerID, session)
		// The session no longer counts as online, and its later disconnect event will not
		// see it as authenticated, so presence, voice and transfers must be settled here.
		MainRouterState_voiceLeave(pm, state, peerID, skipSelf = true)
		MainRouterState_attachmentsEndSession(pm, state, peerID)
		if wasAuthenticated {
			MainRouterState_noteSessionEnded(
				pm,
				state,
				peerID,
				session.authenticatedUserID,
				session.clientNickname,
			)
			MainRouterState_noteDeviceLeft(pm, state, session)
		}
	}
	MainRouterState_disconnectPeer(pm, peerID)
}

MainRouterAuthSuccessSender :: #type proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: common.ServerAuthSuccessPayload,
) -> bool

MainRouterState_sendAuthSuccess :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: common.ServerAuthSuccessPayload,
) -> bool {
	return MainRouterState_sendPeerMessage(
		pm,
		state,
		peerID,
		common.MessageType.ServerAuthSuccess,
		payload,
	)
}

// Finishes a handshake whose identity resolved to userID. The session counts as authenticated
// only once ServerAuthSuccess is out (it is sealed because the session has keys, so it does not
// need the flag). Marking it first would let a failed send reach MainRouterState_protocolViolation
// as an authenticated session, which announces offline a user nobody heard come online.
// sendAuthSuccess exists so router tests can make the send fail.
//
// renamed means this login gave the account a new nickname. Presence normally goes out only
// for a user's first session, but a rename must reach everyone who already sees the user
// online, so it is announced even when another session of the user is authenticated.
//
// isAdmin comes from the identity statement and only tells the client to offer room
// management; every admin request still checks the role in the database.
//
// nickname (borrowed) is the account's name after this login (protocol 14). It differs from
// the session's requested nickname when an admin locked the name; the session takes the
// account's name then, so presence, voice lists, and ServerAuthSuccess carry it. Empty keeps
// the requested one.
//
// created (#102) means this sign-in created the account (or claimed a keyless one), which holds
// roleIDs (borrowed): other sessions get its full UserSummary before its presence
// (MainRouterState_announceNewAccount), so no directory holds a stub without its restriction,
// identity key or roles.
//
// device (borrowed, protocol 50) is what the sign-in's answer says about the device, historyID
// (protocol 53) names the database's history, and seen (borrowed, protocol 57) is the account's
// devices (MainRouterState_tellAccountDevices).
MainRouterState_completeAuthentication :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	userID: int,
	renamed := false,
	isAdmin := false,
	nickname := "",
	nicknameLocked := false,
	permissions := common.ServerPermissions{},
	registrationMode := common.RegistrationMode.Open,
	isRestricted := false,
	attachmentUsedBytes := u64(0),
	created := false,
	roleIDs: []int = nil,
	device := common.SignInDevice{},
	historyID := common.HistoryID{},
	seen: [dynamic]common.AccountDevice = nil,
	sendAuthSuccess: MainRouterAuthSuccessSender = MainRouterState_sendAuthSuccess,
) {
	if session, sessionOK := &state.peerSessions[peerID]; !sessionOK || session.isAuthenticated {
		return
	} else if len(nickname) > 0 && session.clientNickname != nickname {
		delete(session.clientNickname)
		session.clientNickname = strings.clone(nickname)
	}
	stored, _ := MainRouterState_getPeerSession(state, peerID)
	if !sendAuthSuccess(
		pm,
		state,
		peerID,
		common.ServerAuthSuccessPayload {
			userId = userID,
			message = "ok",
			isAdmin = isAdmin,
			nickname = stored.clientNickname,
			nicknameLocked = nicknameLocked,
			permissions = permissions,
			registrationMode = registrationMode,
			isRestricted = isRestricted,
			attachments = MainRouterState_attachmentLimits(pm, attachmentUsedBytes),
			video = MainRouterState_videoSettings(state),
			videoSession = common.VideoSessionLimits {
				maxPacketsPerSecond = pm.config.videoMaxPacketsPerSecond,
				maxKbps = pm.config.videoMaxKbpsPerSession,
			},
			device = device,
			historyId = historyID,
		},
	) {
		MainRouterState_protocolViolation(pm, state, peerID, "Failed to send auth success")
		if created {
			// #166: the account exists whether or not this session does.
			MainRouterState_announceAccountWithoutSession(
				pm,
				state,
				peerID,
				userID,
				stored.clientNickname,
				isAdmin,
				isRestricted,
				stored.clientIdentityPublicKey,
				roleIDs,
				nicknameLocked,
				permissions,
			)
		}
		return
	}
	MainRouterState_setUserRestricted(state, userID, isRestricted)

	session, _ := MainRouterState_getPeerSession(state, peerID)
	// Counted before this session joins, so only a user's first session announces them.
	wasOnline := MainRouterState_isUserOnline(state, userID)
	session.isAuthenticated = true
	session.isBringingLists = false
	session.deviceListPackets = 0
	common.deviceListsDelete(&session.deviceLists)
	session.authenticatedUserID = userID
	session.permissions = permissions
	// The voice halves move to the network thread's relay (Q8). Taken from this copy before it
	// is stored, so the stored session holds zeros and the router never touches voice crypto.
	voiceSend, voiceReceive := common.TransportState_takeVoiceState(&session.transport)
	// Protocol 36: the video halves go to the network thread the same way (VideoRelay).
	videoSend, videoReceive := common.TransportState_takeVideoState(&session.transport)
	// Protocol 26: the file halves move to the router's attachment state the same way.
	MainRouterState_attachmentsOpenChannel(state, peerID, &session.transport)
	MainRouterState_setPeerSession(state, peerID, session)
	MainRouterState_sendVoiceSessionOpen(
		pm,
		peerID,
		userID,
		session.transport.sessionID,
		&voiceSend,
		&voiceReceive,
	)
	MainRouterState_sendVideoSessionOpen(
		pm,
		peerID,
		userID,
		session.transport.sessionID,
		&videoSend,
		&videoReceive,
	)
	if renamed {
		MainRouterState_noteKnownNickname(state, userID, session.clientNickname)
		MainRouterState_renameUserSessions(state, userID, session.clientNickname)
	}
	if created {
		MainRouterState_announceNewAccount(
			pm,
			state,
			peerID,
			userID,
			session.clientNickname,
			isAdmin,
			isRestricted,
			session.clientIdentityPublicKey,
			roleIDs,
			nicknameLocked,
			permissions,
		)
	}
	if !wasOnline || renamed {
		MainRouterState_broadcastPresence(
			pm,
			state,
			userID,
			session.clientNickname,
			true,
			peerID,
		)
	}
	MainRouterState_tellAccountDevices(pm, state, userID, seen)
}

// Gives every authenticated session of userID the account's new nickname, so the offline
// notice sent when the last of them ends carries the current name rather than the old one.
MainRouterState_renameUserSessions :: proc(
	state: ^MainRouterState,
	userID: int,
	nickname: string,
) {
	for _, &session in state.peerSessions {
		if session.isAuthenticated &&
		   session.authenticatedUserID == userID &&
		   session.clientNickname != nickname {
			delete(session.clientNickname)
			session.clientNickname = strings.clone(nickname)
		}
	}
}

MainRouterState_sendAuthFailure :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	message: string,
) {
	MainRouterState_logUnsealedRefusal(state, peerID, message)
	MainRouterState_sendPeerMessage(
		pm,
		state,
		peerID,
		common.MessageType.ServerAuthFailure,
		common.ServerAuthFailurePayload{message = message},
	)
}

MainRouterState_enqueueChannelDatabaseRequest :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	request: common.DatabaseQueryRequest,
	pending: PendingDBRequest,
) {
	pendingRequest := pending
	pendingRequest.requestID = MainRouterState_generateRequestID(state)
	pendingRequest.peerID = peerID
	state.pendingDatabaseRequests[pendingRequest.requestID] = pendingRequest
	IPC_Server_send(
		&pm.config.databaseContext,
		pm.config.databaseEndpoint,
		DatabaseQuery{request_id = pendingRequest.requestID, request = request},
	)
}

MainRouterState_getDatabaseRequest :: proc(
	state: ^MainRouterState,
	requestID: u64,
) -> (
	PendingDBRequest,
	bool,
) {
	request, ok := state.pendingDatabaseRequests[requestID]
	if ok {
		delete_key(&state.pendingDatabaseRequests, requestID)
	}
	return request, ok
}

MainRouterState_clearTransientRuntimeState :: proc(state: ^MainRouterState) {
	for _, request in state.pendingDatabaseRequests {
		PendingDBRequest_deinit(request)
	}
	// By reference, so each stored transport is wiped, not a copy of it.
	for _, &session in state.peerSessions {
		RouterPeerSession_deinit(&session)
	}
	delete(state.connectedPeers)
	delete(state.peerSessions)
	delete(state.pendingDatabaseRequests)
	// Nobody is left who is waiting for one: clients read the history when they are back.
	clear(&state.unknownOutcomes)
	MainRouterState_wipeInviteCodes(state)
	state.connectedPeers = make(map[u32]bool)
	state.peerSessions = make(map[u32]RouterPeerSession)
	state.pendingDatabaseRequests = make(map[u64]PendingDBRequest)
}

MainRouterState_failPendingDatabaseRequests :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	message: string,
) {
	requestIDs := make([dynamic]u64)
	defer delete(requestIDs)

	for requestID in state.pendingDatabaseRequests {
		append(&requestIDs, requestID)
	}

	for requestID in requestIDs {
		request, ok := MainRouterState_getDatabaseRequest(state, requestID)
		if !ok {
			continue
		}
		MainRouterState_settleEncryptionKeyChange(state, request.keyChange, stored = false)
		// #329: the worker may have stored a message before it stopped, and may even now. Its
		// sender must not hear that it was refused.
		if MainRouterState_outcomeLost(pm, state, request) {
			PendingDBRequest_deinit(request)
			continue
		}

		switch request.requestType {
		case .ResolveUserIdentity:
			if MainRouterState_identityRequestIsLive(state, request) {
				MainRouterState_sendAuthFailure(pm, state, request.peerID, message)
				MainRouterState_disconnectPeer(pm, request.peerID)
			}
		case .ListRooms,
		     .GetRoomHistory,
		     .CreateRoom,
		     .EditRoom,
		     .ListEditRoomRecipients,
		     .DeleteRoom,
		     .ListRoles,
		     .RoleAction,
		     .RoomPermissions,
		     .RoomMemberAction,
		     .AdminListRooms,
		     .GetDirectHistory,
		     .ListDirectConversations,
		     .ListUsers,
		     .MarkRead,
		     .PublishEncryptionKey,
		     .FetchUserKeys,
		     .FetchUserKeyDigests,
		     .FetchRoomLog,
		     .StoreRoomKeyEnvelope,
		     .FetchRoomKeys,
		     .InviteAction,
		     .RegistrationRequests,
		     .ModerationLog,
		     .ListBans,
		     .NewAccounts,
		     .VideoSettings:
			MainRouterState_sendProtocolError(pm, state, request.peerID, message)
			MainRouterState_forgetInviteCode(state, requestID)
		case .PostChatMessage, .PostDirectMessage:
			// Past the limits of router_unknown_outcomes.odin.
			MainRouterState_refusePost(pm, state, request, databaseAnswerLostMessage(pm))
		case .Register:
			// #105: a request that never reached the database made no sign-up request.
			MainRouterState_registrationSettleRequest(pm, state, request, false, time.tick_now())
			if session, sessionOK := MainRouterState_askingSession(
				state,
				request.peerID,
				request.sessionID,
			); sessionOK && session.isRegistering {
				session.registerInFlight = false
				MainRouterState_sendRegisterResponse(
					pm,
					state,
					request.peerID,
					.Refused,
					message,
				)
			}
		case .VisibleRecipients, .InviteListUpdate:
		case .LoadRestrictedUsers,
		     .RestrictedChanges,
		     .LoadKnownAccounts,
		     .AccountChanges,
		     .RepairDevices:
			// A server that shuts down has nobody left to announce a change to.
			if !pm.shouldShutdown {
				MainRouterState_databaseChangesFailed(state, request, message)
			}
		case .LoadVideoSettings:
			// The video tick asks again (MainRouterState_videoTick).
			state.video.loadPending = false
		case .Attachment:
			MainRouterState_attachmentDatabaseFailed(pm, state, request)
		case .MessageChange,
		     .RegistrationMode,
		     .RoomLogRepair,
		     .AppendRoomLog,
		     .AdminUserAction,
		     .ReplaceAccount,
		     .MessageReport,
		     .Devices:
			// Two of these are never answered (MainRouterState_handleDevicesResult).
			isAnswered :=
				request.devicesAction != .ConfirmSignIn && request.devicesAction != .Left
			_, live := attachmentSession(state, request.peerID, request.sessionID)
			if live && isAnswered {
				MainRouterState_sendProtocolError(pm, state, request.peerID, message)
			}
		case .OwnDevices:
			MainRouterState_ownDevicesFailed(pm, state, request)
		case .RemoveAddedByLost:
			MainRouterState_removeAddedByLostFailed(pm, state, request)
		case .SyncMessages:
			MainRouterState_sendSyncMessagesFailed(pm, state, request)
		case .ChangedDirects:
			MainRouterState_sendChangedDirectsFailed(pm, state, request)
		case .RoomKeyRequestCheck, .RejectRoomKeyEnvelope, .SyncMarks:
		// Never answered (router_room_keys.odin, router_message_sync.odin).
		case .JoinVoiceMemberCheck:
			MainRouterState_sendVoiceJoinRejected(
				pm,
				state,
				request.peerID,
				request.roomID,
				message,
			)
		case:
		}
		PendingDBRequest_deinit(request)
	}
}

MainRouterState_prepareForProcessStop :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	procType: ProcessType,
	message: string,
) {
	switch procType {
	case .Network:
		MainRouterState_failPendingDatabaseRequests(pm, state, message)
		// Every session goes with the network service: their transfers end first.
		for peerID in state.peerSessions {
			MainRouterState_attachmentsEndSession(pm, state, peerID)
		}
		MainRouterState_clearTransientRuntimeState(state)
		MainRouterState_voiceReset(pm, state)
	case .Database:
		MainRouterState_failPendingDatabaseRequests(pm, state, message)
	case .Storage:
		MainRouterState_attachmentsStorageStopped(pm, state)
	}
}

MainRouterState_handleClientHello :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	// #258: past its address's handshake limit a hello is refused before anything of it is
	// decoded, parsed or encapsulated. Clients know this sentence as the first answer to their
	// hello, show it and retry with their usual back-off (unsealedRefusalText).
	if !MainRouterState_handshakeAddressAdmits(pm, state, peerID, time.tick_now()) {
		MainRouterState_sendAuthFailure(
			pm,
			state,
			peerID,
			common.HANDSHAKE_ADDRESS_RATE_MESSAGE,
		)
		if stored, storedOK := &state.peerSessions[peerID]; storedOK {
			stored.transport.phase = .Failed
		}
		MainRouterState_disconnectPeer(pm, peerID)
		return
	}

	// The version alone first: what else a hello of another version has, and in which form, is not
	// for this server to know, and its client has to hear that it is the version.
	hello: struct {
		version: common.ProtocolVersion,
	}
	if !routerDecode(payload, &hello) {
		MainRouterState_protocolViolation(pm, state, peerID, "Invalid ClientHello payload")
		return
	}
	if hello.version != common.protocolVersion {
		MainRouterState_protocolViolation(pm, state, peerID, "Unsupported protocol version")
		return
	}
	req: common.ClientHello
	if !routerDecode(payload, &req) {
		MainRouterState_protocolViolation(pm, state, peerID, "Invalid ClientHello payload")
		return
	}

	session := MainRouterState_ensurePeerSession(state, peerID)
	if session.isAuthenticated ||
	   (session.transport.phase != .Disconnected && session.transport.phase != .Failed) {
		MainRouterState_protocolViolation(pm, state, peerID, "Unexpected ClientHello")
		return
	}

	// Reset the stored entry in place, so its keys are wiped and it never keeps a pointer to
	// the nickname freed here if the handshake stops below. The peer address (#105), when it
	// connected (#419) and whether a refusal was logged belong to the connection, not the
	// handshake, and stay.
	fresh := RouterPeerSession_init()
	fresh.peerAddress = session.peerAddress
	fresh.connectedAt = session.connectedAt
	fresh.unsealedRefusalLogged = session.unsealedRefusalLogged
	if stored, storedOK := &state.peerSessions[peerID]; storedOK {
		RouterPeerSession_deinit(stored)
		stored^ = fresh
	}
	session = fresh
	// The map keeps its own copy (MainRouterState_setPeerSession); this one is wiped on return.
	defer common.ServerHandshake_wipe(&session.handshake)

	serverHello, handshake, helloError := common.answerClientHello(
		req,
		state.serverIdentityPrivateKey,
		state.serverIdentityPublicKey,
	)
	defer common.ServerHandshake_wipe(&handshake)
	switch helloError {
	case .None:
	case .BadKeyExchangeKey:
		MainRouterState_protocolViolation(pm, state, peerID, "Invalid key exchange key")
		return
	case .Failed:
		MainRouterState_protocolViolation(pm, state, peerID, "Failed to answer ClientHello")
		return
	}
	session.handshake = handshake
	session.sessionID = serverHello.sessionID
	session.transport.phase = .AwaitingClientIdentity

	MainRouterState_setPeerSession(state, peerID, session)
	if !MainRouterState_sendPeerMessage(
		pm,
		state,
		peerID,
		common.MessageType.ServerHello,
		serverHello,
	) {
		MainRouterState_protocolViolation(pm, state, peerID, "Failed to send ServerHello")
		return
	}
}

// #419: ends the connections that have not signed in after HAYCHAT_SIGN_IN_SECONDS, whether they
// sent nothing, stopped after their hello, or still wait for the database. A session that is
// signing up or bringing its device lists waits for a person or for a list, and has a time of its
// own (MainRouterState_expireRegisteringSessions, MainRouterState_expireBringingLists). One that
// failed was told to leave already. now is a parameter so tests need no clock.
MainRouterState_expireSignIns :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	now: time.Tick,
) {
	expired := make([dynamic]u32)
	defer delete(expired)
	for peerID, session in state.peerSessions {
		if !session.isAuthenticated &&
		   !session.isRegistering &&
		   !session.isBringingLists &&
		   session.transport.phase != .Failed &&
		   session.connectedAt != {} &&
		   time.tick_diff(session.connectedAt, now) >= pm.config.signInLimit {
			append(&expired, peerID)
		}
	}
	for peerID in expired {
		session := &state.peerSessions[peerID]
		if RouterPeerSession_packetForm(session) == .Sealed {
			// The client said who it is, so only the account is missing. Its refusal is not one of
			// those that MainRouterState_logUnsealedRefusal logs.
			fmt.printfln(
				"[Main] Refused a sign-in on peer %d that still waited for the database: %s",
				peerID,
				common.SIGN_IN_TIMED_OUT_MESSAGE,
			)
		}
		MainRouterState_sendAuthFailure(pm, state, peerID, common.SIGN_IN_TIMED_OUT_MESSAGE)
		session.transport.phase = .Failed
		MainRouterState_disconnectPeer(pm, peerID)
	}
}

// Who signs in (protocol 56, #290): the first thing the server learns about a peer. It is opened,
// its signature checked and the session's keys derived in one step (openClientAuthRequest), which
// allows one try per hello.
MainRouterState_handleClientAuthRequest :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientAuthRequestPayload
	if !routerDecode(payload, &req) {
		MainRouterState_protocolViolation(pm, state, peerID, "Invalid ClientAuthRequest payload")
		return
	}

	session, ok := MainRouterState_getPeerSession(state, peerID)
	if !ok || session.transport.phase != .AwaitingClientIdentity || session.isAuthenticated {
		MainRouterState_protocolViolation(pm, state, peerID, "Unexpected ClientAuthRequest")
		return
	}

	identity, keys, openError := common.openClientAuthRequest(&session.handshake, req)
	defer common.DirectionalTransportKeys_wipe(&keys)
	if openError != .None {
		// Readable, since the session has no keys. It names nobody, and a client shows its own
		// sentence for it (MainRouterState_logUnsealedRefusal).
		session.transport.phase = .Failed
		MainRouterState_setPeerSession(state, peerID, session)
		MainRouterState_sendAuthFailure(
			pm,
			state,
			peerID,
			MainRouterState_authRequestRefusal(openError),
		)
		MainRouterState_disconnectPeer(pm, peerID)
		return
	}

	common.TransportState_activate(&session.transport, session.sessionID, keys, .Trusted)
	// The device signed them (protocol 50).
	session.clientNickname = identity.nickname
	session.clientDeviceKey = identity.clientDeviceKey
	session.clientIdentityPublicKey = identity.claims.accountKey
	session.registering = identity.claims.registering
	session.renameAccount = identity.claims.renameAccount
	// Stored before anything can be sent: from here on every answer is sealed (protocol 46),
	// the first of them with sequence 0.
	MainRouterState_setPeerSession(state, peerID, session)
	if len(identity.nickname) < common.NICKNAME_MIN_BYTES ||
	   len(identity.nickname) > common.NICKNAME_MAX_BYTES {
		MainRouterState_protocolViolation(pm, state, peerID, "Invalid nickname length")
		return
	}
	MainRouterState_askForAccount(pm, state, peerID, session.registering)
}

MainRouterState_authRequestRefusal :: proc(error: common.ClientAuthRequestError) -> string {
	switch error {
	case .None:
	case .BadKeyExchangeKey:
		return "failed to derive transport keys"
	case .NotOpened:
		return "the client's identity does not open"
	case .Malformed:
		return "invalid client identity"
	case .BadSignature:
		return "invalid client auth signature"
	}
	return ""
}

// The refusal for a chat message to a voice-only room (protocol 14). The post statement checks
// the room type in the same statement as membership and the insert.
CHAT_DISABLED_MESSAGE :: "Chat is disabled in this room"

// Protocol 22 (#90): a plaintext message must carry a set client message ID and a signature by
// the session's identity key over this server, the room, the session's account, that ID and
// the content (ROOM_MESSAGE_SIGNATURE_INVALID_MESSAGE otherwise); the database refuses a reused
// ID.
//
// Protocol 19 (e2ee-design.md 6.5): a sealed message is checked here for what needs no database:
// its shape, its structure (decodeSealedRoomMessage) and its signature against the session's
// identity key, which is the account's users.public_key, with every AAD field known (this
// server, the room, the session's account, the chain position and the client message ID). The
// database statement then checks membership, that the room is encrypted and that the epoch is
// its current log version, and stores the bytes unchanged. Fixed-size byte fields decode through
// CBOR's temporary allocator, so it is the heap here.
//
// Protocol 27: attachments are checked for shape here (ATTACHMENT_REFS_INVALID_MESSAGE): up to
// ATTACHMENTS_PER_MESSAGE_MAX, complete and covered by the signature for plaintext, blob IDs and
// sizes only for a sealed message; the database binds them in the insert.
MainRouterState_handleClientChatMessage :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientChatMessagePayload
	decoded := routerDecode(payload, &req)
	defer common.ClientChatMessagePayload_deinit(&req)
	if !decoded {
		MainRouterState_sendProtocolError(pm, state, peerID, "Invalid ClientChatMessage payload")
		return
	}

	session, ok := MainRouterState_getPeerSession(state, peerID)
	if !ok || !session.isAuthenticated {
		MainRouterState_sendProtocolError(
			pm,
			state,
			peerID,
			"Unauthenticated chat message",
			req.clientMessageId,
		)
		return
	}

	if !common.attachmentRefsAreValid(req.attachments[:], sealed = len(req.sealed) > 0) {
		MainRouterState_sendProtocolError(
			pm,
			state,
			peerID,
			common.ATTACHMENT_REFS_INVALID_MESSAGE,
			req.clientMessageId,
		)
		return
	}
	if len(req.sealed) > 0 {
		message, valid := MainRouterState_checkSealedRoomMessage(
			state,
			req,
			session,
		)
		if !valid {
			MainRouterState_sendProtocolError(
				pm,
				state,
				peerID,
				common.SEALED_ROOM_MESSAGE_INVALID_MESSAGE,
				req.clientMessageId,
			)
			return
		}
		request := common.DatabasePostRoomChatMessageRequest {
			roomId          = req.roomId,
			senderId        = session.authenticatedUserID,
			content         = strings.clone(""),
			clientMessageId = req.clientMessageId,
			sealed          = req.sealed,
			epoch           = message.header.epoch,
			chainId         = message.header.chainID,
			chainIndex      = int(message.header.index),
			attachments     = req.attachments,
			deviceKey       = session.clientDeviceKey,
			signer          = req.signer,
		}
		// The request takes the decoded bytes and references; the database side frees them.
		req.sealed = nil
		req.attachments = nil
		MainRouterState_enqueueChannelDatabaseRequest(
			pm,
			state,
			peerID,
			request,
			PendingDBRequest {
				requestType = .PostChatMessage,
				sessionID = session.transport.sessionID,
				requesterUserID = session.authenticatedUserID,
				roomID = req.roomId,
				clientMessageID = req.clientMessageId,
			},
		)
		return
	}

	if req.roomId <= 0 ||
	   !common.messageContentLengthIsValid(len(req.content), len(req.attachments)) {
		MainRouterState_sendProtocolError(
			pm,
			state,
			peerID,
			"Invalid room chat message",
			req.clientMessageId,
		)
		return
	}
	// Protocol 22 (#90): a plaintext message is signed, since protocol 54 by the session's device,
	// so no one, the server included, can write one in another account's name.
	signer, signerOK := RouterPeerSession_signerKey(session, req.signer)
	if !signerOK || !common.verifyPlaintextRoomMessage(
		common.PlaintextRoomMessageFields {
			serverIdentityPublicKey = state.serverIdentityPublicKey,
			roomID = req.roomId,
			senderUserID = session.authenticatedUserID,
			clientMessageID = req.clientMessageId,
		},
		req.content,
		signer,
		req.signature,
		req.attachments[:],
	) {
		MainRouterState_sendProtocolError(
			pm,
			state,
			peerID,
			common.ROOM_MESSAGE_SIGNATURE_INVALID_MESSAGE,
			req.clientMessageId,
		)
		return
	}

	request := common.DatabasePostRoomChatMessageRequest {
		roomId          = req.roomId,
		senderId        = session.authenticatedUserID,
		content         = strings.clone(req.content),
		clientMessageId = req.clientMessageId,
		signature       = req.signature,
		attachments     = req.attachments,
		deviceKey       = session.clientDeviceKey,
		signer          = req.signer,
	}
	req.attachments = nil
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		peerID,
		request,
		PendingDBRequest {
			requestType = .PostChatMessage,
			sessionID = session.transport.sessionID,
			requesterUserID = session.authenticatedUserID,
			roomID = req.roomId,
			clientMessageID = req.clientMessageId,
		},
	)
}

// The router's check of a sealed room message (pure but for the server key): no content, a
// set client message ID, at most SEALED_ROOM_MESSAGE_MAX_BYTES of valid structure in the version
// clients seal today (protocol 49: only it commits to the message key; stored version 1 messages
// are still delivered), and a signature by the session's device over this server, the room, the
// account, its chain position and the client message ID. The result borrows req.sealed.
MainRouterState_checkSealedRoomMessage :: proc(
	state: ^MainRouterState,
	req: common.ClientChatMessagePayload,
	session: RouterPeerSession,
) -> (
	message: common.SealedRoomMessage,
	valid: bool,
) {
	if req.roomId <= 0 ||
	   len(req.content) != 0 ||
	   !common.clientMessageIDIsSet(req.clientMessageId) ||
	   len(req.sealed) > common.SEALED_ROOM_MESSAGE_MAX_BYTES {
		return {}, false
	}
	decoded, decodeErr := common.decodeSealedRoomMessage(req.sealed)
	if decodeErr != .None || decoded.version != common.SEALED_ROOM_MESSAGE_VERSION {
		return {}, false
	}
	signer, signerOK := RouterPeerSession_signerKey(session, req.signer)
	if !signerOK {
		return {}, false
	}
	verifyErr := common.verifyRoomMessageSignature(
		decoded,
		common.RoomMessageContext {
			serverIdentityPublicKey = state.serverIdentityPublicKey,
			roomID = req.roomId,
			senderUserID = session.authenticatedUserID,
			clientMessageID = req.clientMessageId,
		},
		signer,
	)
	return decoded, verifyErr == .None
}

MainRouterState_handleClientListRooms :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientListRoomsPayload
	if !routerDecode(payload, &req) {
		MainRouterState_sendProtocolError(pm, state, peerID, "Invalid ClientListRooms payload")
		return
	}
	session, ok := MainRouterState_getPeerSession(state, peerID)
	if !ok || !session.isAuthenticated {
		MainRouterState_sendProtocolError(pm, state, peerID, "Unauthenticated room list request")
		return
	}
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		peerID,
		common.DatabaseRoomListRequest{userId = session.authenticatedUserID},
		PendingDBRequest{requestType = .ListRooms},
	)
}

MainRouterState_handleClientFetchRoomHistory :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientFetchRoomHistoryPayload
	if !routerDecode(payload, &req) ||
	   req.roomId <= 0 ||
	   req.beforeMessageID < 0 ||
	   req.limit < 1 ||
	   req.limit > common.HISTORY_PAGE_MAX_MESSAGES {
		MainRouterState_sendProtocolError(pm, state, peerID, "Invalid room history request")
		return
	}
	session, ok := MainRouterState_getPeerSession(state, peerID)
	if !ok || !session.isAuthenticated {
		MainRouterState_sendProtocolError(
			pm,
			state,
			peerID,
			"Unauthenticated room history request",
		)
		return
	}
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		peerID,
		common.DatabaseRoomHistoryRequest {
			roomId = req.roomId,
			userId = session.authenticatedUserID,
			beforeMessageID = req.beforeMessageID,
			limit = req.limit,
			omitSealed = req.omitSealed,
		},
		PendingDBRequest{requestType = .GetRoomHistory, roomID = req.roomId},
	)
}

MainRouterState_authenticatedUserForAdminRequest :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
) -> (
	int,
	bool,
) {
	session, ok := MainRouterState_getPeerSession(state, peerID)
	if !ok || !session.isAuthenticated {
		MainRouterState_sendProtocolError(pm, state, peerID, "Unauthenticated admin request")
		return 0, false
	}
	return session.authenticatedUserID, true
}

// The name's characters are common.nameProblem's. Cleaning a description that is not UTF-8 would
// make three bytes of each wrong one, past the limit.
MainRouterState_hasValidRoomMetadata :: proc(name: string, description: string) -> bool {
	return(
		len(name) >= 1 &&
		len(name) <= common.ROOM_NAME_MAX_BYTES &&
		len(description) <= common.ROOM_DESCRIPTION_MAX_BYTES &&
		utf8.valid_string(description) \
	)
}

MainRouterState_handleClientCreateRoom :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientCreateRoomPayload
	defer common.ClientCreateRoomPayload_deinit(&req)
	if !routerDecode(payload, &req) ||
	   !MainRouterState_hasValidRoomMetadata(req.name, req.description) ||
	   !common.roomTypeIsSupported(req.roomType) ||
	   !common.roomAccessIsSupported(req.access) ||
	   !common.roomHistoryVisibilityIsSupported(req.historyVisibility) ||
	   !common.roomAccessRolesAreValid(req.access, req.accessRoleIds[:]) {
		MainRouterState_sendProtocolError(pm, state, peerID, "Invalid room metadata")
		return
	}
	if problem := common.nameProblem(req.name); len(problem) > 0 {
		MainRouterState_sendProtocolError(pm, state, peerID, problem)
		return
	}
	common.normalizeReason(&req.description)
	// Protocol 18: encrypting a room anyone joins protects nothing (e2ee-design.md 6.1).
	if req.encrypted && req.access == .Public {
		MainRouterState_sendProtocolError(pm, state, peerID, common.ENCRYPTED_ROOM_PUBLIC_MESSAGE)
		return
	}
	// Protocol 24: an encrypted room's adds must be signed in its member log, which a role
	// change cannot do.
	if req.encrypted && req.access == .Role {
		MainRouterState_sendProtocolError(pm, state, peerID, common.ROOM_ENCRYPTED_ROLE_MESSAGE)
		return
	}
	userID, ok := MainRouterState_authenticatedUserForAdminRequest(pm, state, peerID)
	if !ok {
		return
	}
	// The statement checks ManageRooms itself (protocol 23).
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		peerID,
		common.DatabaseCreateRoomRequest {
			creatorUserId = userID,
			name = strings.clone(req.name),
			description = strings.clone(req.description),
			roomType = req.roomType,
			access = req.access,
			historyVisibility = req.historyVisibility,
			creatorJoins = req.creatorJoins,
			encrypted = req.encrypted,
			accessRoleIds = MainRouterState_sortedRoleIDs(req.accessRoleIds[:]),
		},
		PendingDBRequest{requestType = .CreateRoom, targetUserID = userID},
	)
}

MainRouterState_handleClientEditRoom :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientEditRoomPayload
	defer common.ClientEditRoomPayload_deinit(&req)
	if !routerDecode(payload, &req) ||
	   req.roomId <= 0 ||
	   !MainRouterState_hasValidRoomMetadata(req.name, req.description) ||
	   !common.roomTypeIsSupported(req.roomType) ||
	   !common.roomAccessIsSupported(req.access) ||
	   !common.roomAccessRolesAreValid(req.access, req.accessRoleIds[:]) {
		MainRouterState_sendProtocolError(pm, state, peerID, "Invalid room edit")
		return
	}
	if problem := common.nameProblem(req.name); len(problem) > 0 {
		MainRouterState_sendProtocolError(pm, state, peerID, problem)
		return
	}
	common.normalizeReason(&req.description)
	userID, ok := MainRouterState_authenticatedUserForAdminRequest(pm, state, peerID)
	if !ok {
		return
	}
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		peerID,
		common.DatabaseEditRoomRequest {
			actorUserId = userID,
			roomId = req.roomId,
			name = strings.clone(req.name),
			description = strings.clone(req.description),
			roomType = req.roomType,
			access = req.access,
			encrypted = req.encrypted,
			accessRoleIds = MainRouterState_sortedRoleIDs(req.accessRoleIds[:]),
		},
		PendingDBRequest{requestType = .EditRoom, roomID = req.roomId},
	)
}

MainRouterState_handleClientDeleteRoom :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientDeleteRoomPayload
	if !routerDecode(payload, &req) || req.roomId <= 0 {
		MainRouterState_sendProtocolError(pm, state, peerID, "Invalid room delete")
		return
	}
	userID, ok := MainRouterState_authenticatedUserForAdminRequest(pm, state, peerID)
	if !ok {
		return
	}
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		peerID,
		common.DatabaseDeleteRoomRequest{actorUserId = userID, roomId = req.roomId},
		PendingDBRequest{requestType = .DeleteRoom, roomID = req.roomId},
	)
}

// An owned, ascending copy of role IDs, the order the edit statement compares a room's access
// roles in.
MainRouterState_sortedRoleIDs :: proc(roleIDs: []int) -> [dynamic]int {
	sorted := make([dynamic]int, 0, len(roleIDs))
	append(&sorted, ..roleIDs)
	slice.sort(sorted[:])
	return sorted
}

MainRouterState_hasRecipientUserID :: proc(userIDs: []int, userID: int) -> bool {
	for candidateUserID in userIDs {
		if candidateUserID == userID {
			return true
		}
	}
	return false
}

MainRouterState_sendMessageToUserID :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	userID: int,
	messageType: common.MessageType,
	payload: any,
) {
	for recipientPeerID, recipientSession in state.peerSessions {
		if recipientSession.isAuthenticated && recipientSession.authenticatedUserID == userID {
			MainRouterState_sendPeerMessage(pm, state, recipientPeerID, messageType, payload)
		}
	}
}

MainRouterState_dispatchApplicationPacket :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	packet: common.Packet,
) {
	#partial switch packet.messageType {
	case .Ping:
	// A keepalive with any payload, accepted and never answered, as in a registering session
	// (#106): ENet measures latency. Pong, a retired placeholder, falls to the default.
	case .ClientChatMessage:
		MainRouterState_handleClientChatMessage(pm, state, peerID, packet.payload)
	case .ClientListRooms:
		MainRouterState_handleClientListRooms(pm, state, peerID, packet.payload)
	case .ClientFetchRoomHistory:
		MainRouterState_handleClientFetchRoomHistory(pm, state, peerID, packet.payload)
	case .ClientCreateRoom:
		MainRouterState_handleClientCreateRoom(pm, state, peerID, packet.payload)
	case .ClientEditRoom:
		MainRouterState_handleClientEditRoom(pm, state, peerID, packet.payload)
	case .ClientDeleteRoom:
		MainRouterState_handleClientDeleteRoom(pm, state, peerID, packet.payload)
	case .ClientAddRoomMember:
		MainRouterState_handleClientRoomMembershipMutation(pm, state, peerID, packet.payload, .Add)
	case .ClientRemoveRoomMember:
		MainRouterState_handleClientRoomMembershipMutation(
			pm,
			state,
			peerID,
			packet.payload,
			.Remove,
		)
	case .ClientLeaveRoom:
		MainRouterState_handleClientLeaveRoom(pm, state, peerID, packet.payload)
	case .ClientFetchRoomMembers:
		MainRouterState_handleClientFetchRoomMembers(pm, state, peerID, packet.payload)
	case .ClientAdminListRooms:
		MainRouterState_handleClientAdminListRooms(pm, state, peerID, packet.payload)
	case .ClientDirectMessage:
		MainRouterState_handleClientDirectMessage(pm, state, peerID, packet.payload)
	case .ClientSealedDirectMessage:
		MainRouterState_handleClientSealedDirectMessage(pm, state, peerID, packet.payload)
	case .ClientFetchDirectHistory:
		MainRouterState_handleClientFetchDirectHistory(pm, state, peerID, packet.payload)
	case .ClientListDirectConversations:
		MainRouterState_handleClientListDirectConversations(pm, state, peerID, packet.payload)
	case .ClientUserList:
		MainRouterState_handleClientListUsers(pm, state, peerID, packet.payload)
	case .ClientJoinVoice:
		MainRouterState_handleClientJoinVoice(pm, state, peerID, packet.payload)
	case .ClientLeaveVoice:
		MainRouterState_handleClientLeaveVoice(pm, state, peerID, packet.payload)
	case .ClientVoiceState:
		MainRouterState_handleClientVoiceState(pm, state, peerID, packet.payload)
	case .ClientMarkRead:
		MainRouterState_handleClientMarkRead(pm, state, peerID, packet.payload)
	case .ClientSyncMessages:
		MainRouterState_handleClientSyncMessages(pm, state, peerID, packet.payload)
	case .ClientFetchChangedDirects:
		MainRouterState_handleClientFetchChangedDirects(pm, state, peerID, packet.payload)
	case .ClientSyncMarks:
		MainRouterState_handleClientSyncMarks(pm, state, peerID, packet.payload)
	case .ClientOwnDeviceMessage:
		MainRouterState_handleClientOwnDeviceMessage(pm, state, peerID, packet.payload)
	case .ClientRemoveAddedByLost:
		MainRouterState_handleClientRemoveAddedByLost(pm, state, peerID, packet.payload)
	case .ClientFetchOwnDeviceMessages:
		MainRouterState_handleClientFetchOwnDeviceMessages(pm, state, peerID, packet.payload)
	case .ClientConfirmOwnDeviceMessages:
		MainRouterState_handleClientConfirmOwnDeviceMessages(pm, state, peerID, packet.payload)
	case .ClientHeldKeys:
		MainRouterState_handleClientHeldKeys(pm, state, peerID, packet.payload)
	case .ClientAdminSetRole:
		MainRouterState_handleClientAdminSetRole(pm, state, peerID, packet.payload)
	case .ClientAdminRenameUser:
		MainRouterState_handleClientAdminRenameUser(pm, state, peerID, packet.payload)
	case .ClientAdminKickUser:
		MainRouterState_handleClientAdminKickUser(pm, state, peerID, packet.payload)
	case .ClientAdminStopVideo:
		MainRouterState_handleClientAdminStopVideo(pm, state, peerID, packet.payload)
	case .ClientAdminBanUser:
		MainRouterState_handleClientAdminBanUser(pm, state, peerID, packet.payload)
	case .ClientAdminListRoles:
		MainRouterState_handleClientAdminListRoles(pm, state, peerID, packet.payload)
	case .ClientAdminSaveRole:
		MainRouterState_handleClientAdminSaveRole(pm, state, peerID, packet.payload)
	case .ClientAdminDeleteRole:
		MainRouterState_handleClientAdminDeleteRole(pm, state, peerID, packet.payload)
	case .ClientAdminMoveRole:
		MainRouterState_handleClientAdminMoveRole(pm, state, peerID, packet.payload)
	case .ClientAdminListNewAccounts:
		MainRouterState_handleClientAdminListNewAccounts(pm, state, peerID)
	case .ClientAdminReplaceAccount:
		MainRouterState_handleClientAdminReplaceAccount(pm, state, peerID, packet.payload)
	case .ClientAdminListModerationLog:
		MainRouterState_handleClientAdminListModerationLog(pm, state, peerID, packet.payload)
	case .ClientAdminListBans:
		MainRouterState_handleClientAdminListBans(pm, state, peerID, packet.payload)
	case .ClientAdminSetRoomPermissions:
		MainRouterState_handleClientAdminSetRoomPermissions(pm, state, peerID, packet.payload)
	case .ClientAdminFetchRoomPermissions:
		MainRouterState_handleClientAdminFetchRoomPermissions(pm, state, peerID, packet.payload)
	case .ClientAdminSetUserRoles:
		MainRouterState_handleClientAdminSetUserRoles(pm, state, peerID, packet.payload)
	case .ClientPublishEncryptionKey:
		MainRouterState_handleClientPublishEncryptionKey(pm, state, peerID, packet.payload)
	case .ClientConfirmSignIn:
		MainRouterState_handleClientConfirmSignIn(pm, state, peerID, packet.payload)
	case .ClientStoreDeviceLists:
		MainRouterState_handleClientStoreDeviceLists(pm, state, peerID, packet.payload)
	case .ClientFetchDeviceLists:
		MainRouterState_handleClientFetchDeviceLists(pm, state, peerID, packet.payload)
	case .ClientFetchUserKeys:
		MainRouterState_handleClientFetchUserKeys(pm, state, peerID, packet.payload)
	case .ClientFetchUserKeyDigests:
		MainRouterState_handleClientFetchUserKeyDigests(pm, state, peerID, packet.payload)
	case .ClientAppendRoomLog:
		MainRouterState_handleClientAppendRoomLog(pm, state, peerID, packet.payload)
	case .ClientFetchRoomLog:
		MainRouterState_handleClientFetchRoomLog(pm, state, peerID, packet.payload)
	case .ClientRoomKeyEnvelope:
		MainRouterState_handleClientRoomKeyEnvelope(pm, state, peerID, packet.payload)
	case .ClientFetchRoomKeys:
		MainRouterState_handleClientFetchRoomKeys(pm, state, peerID, packet.payload)
	case .ClientRequestRoomKey:
		MainRouterState_handleClientRequestRoomKey(pm, state, peerID, packet.payload)
	case .ClientRejectRoomKeyEnvelope:
		MainRouterState_handleClientRejectRoomKeyEnvelope(pm, state, peerID, packet.payload)
	case .ClientVoiceKey:
		MainRouterState_handleClientVoiceKey(pm, state, peerID, packet.payload)
	case .ClientEnvelopeWraps:
		MainRouterState_handleClientEnvelopeWraps(pm, state, peerID, packet.payload)
	case .ClientRequestVoiceKey:
		MainRouterState_handleClientRequestVoiceKey(pm, state, peerID, packet.payload)
	case .ClientAdminSetRegistrationMode:
		MainRouterState_handleClientAdminSetRegistrationMode(pm, state, peerID, packet.payload)
	case .ClientCreateInvite:
		MainRouterState_handleClientCreateInvite(pm, state, peerID, packet.payload)
	case .ClientListInvites:
		MainRouterState_handleClientListInvites(pm, state, peerID, packet.payload)
	case .ClientRevokeInvite:
		MainRouterState_handleClientRevokeInvite(pm, state, peerID, packet.payload)
	case .ClientListRegistrationRequests:
		MainRouterState_handleClientListRegistrationRequests(pm, state, peerID, packet.payload)
	case .ClientDecideRegistration:
		MainRouterState_handleClientDecideRegistration(pm, state, peerID, packet.payload)
	case .ClientAdminSetRestricted:
		MainRouterState_handleClientAdminSetRestricted(pm, state, peerID, packet.payload)
	case .ClientAttachmentUploadBegin:
		MainRouterState_handleClientAttachmentUploadBegin(pm, state, peerID, packet.payload)
	case .ClientAttachmentUploadResume:
		MainRouterState_handleClientAttachmentUploadResume(pm, state, peerID, packet.payload)
	case .ClientAttachmentUploadFinish:
		MainRouterState_handleClientAttachmentUploadFinish(pm, state, peerID, packet.payload)
	case .ClientAttachmentDownload:
		MainRouterState_handleClientAttachmentDownload(pm, state, peerID, packet.payload)
	case .ClientAttachmentCancel:
		MainRouterState_handleClientAttachmentCancel(pm, state, peerID, packet.payload)
	case .ClientAdminRemoveAttachment:
		MainRouterState_handleClientAdminRemoveAttachment(pm, state, peerID, packet.payload)
	case .ClientAdminAttachmentUsage:
		MainRouterState_handleClientAdminAttachmentUsage(pm, state, peerID, packet.payload)
	case .ClientAdminListAttachmentRemovals:
		MainRouterState_handleClientAdminListAttachmentRemovals(pm, state, peerID, packet.payload)
	case .ClientEditRoomMessage:
		MainRouterState_handleClientEditRoomMessage(pm, state, peerID, packet.payload)
	case .ClientDeleteRoomMessage:
		MainRouterState_handleClientDeleteRoomMessage(pm, state, peerID, packet.payload)
	case .ClientEditDirectMessage:
		MainRouterState_handleClientEditDirectMessage(pm, state, peerID, packet.payload)
	case .ClientDeleteDirectMessage:
		MainRouterState_handleClientDeleteDirectMessage(pm, state, peerID, packet.payload)
	case .ClientFetchMessageEdits:
		MainRouterState_handleClientFetchMessageEdits(pm, state, peerID, packet.payload)
	case .ClientReportMessage:
		MainRouterState_handleClientReportMessage(pm, state, peerID, packet.payload)
	case .ClientListMessageReports:
		MainRouterState_handleClientListMessageReports(pm, state, peerID, packet.payload)
	case .ClientCloseMessageReport:
		MainRouterState_handleClientCloseMessageReport(pm, state, peerID, packet.payload)
	case .ClientAdminRoomLogStatus:
		MainRouterState_handleClientAdminRoomLogStatus(pm, state, peerID, packet.payload)
	case .ClientAdminTruncateRoomLog:
		MainRouterState_handleClientAdminTruncateRoomLog(pm, state, peerID, packet.payload)
	case .ClientVideoStart:
		MainRouterState_handleClientVideoStart(pm, state, peerID, packet.payload)
	case .ClientVideoStop:
		MainRouterState_handleClientVideoStop(pm, state, peerID, packet.payload)
	case .ClientVideoSubscribe:
		MainRouterState_handleClientVideoSubscribe(pm, state, peerID, packet.payload)
	case .ClientVideoKeyframeRequest:
		MainRouterState_handleClientVideoKeyframeRequest(pm, state, peerID, packet.payload)
	case .ClientVideoReceiverReport:
		MainRouterState_handleClientVideoReceiverReport(pm, state, peerID, packet.payload)
	case .ClientAdminSetVideoSettings:
		MainRouterState_handleClientAdminSetVideoSettings(pm, state, peerID, packet.payload)
	case .ClientAdminVideoLoad:
		MainRouterState_handleClientAdminVideoLoad(pm, state, peerID, packet.payload)
	case:
		MainRouterState_sendProtocolError(pm, state, peerID, "Unsupported message type")
	}
}

MainRouterState_handleEncryptedPacket :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	packet: common.Packet,
) {
	if packet.messageType != .EncryptedPacket {
		MainRouterState_protocolViolation(
			pm,
			state,
			peerID,
			"Encrypted transport required after authentication",
		)
		return
	}

	session, ok := MainRouterState_getPeerSession(state, peerID)
	if !ok || !session.isAuthenticated || !common.TransportState_canEncrypt(&session.transport) {
		MainRouterState_protocolViolation(pm, state, peerID, "Unauthenticated encrypted packet")
		return
	}

	innerPacket, openOK := common.openPacketForSession(&session.transport, packet)
	if !openOK {
		MainRouterState_protocolViolation(pm, state, peerID, "Failed to open encrypted packet")
		return
	}
	// The decrypted payload is wiped once its handler is done (#189).
	defer common.wipeAndDeleteBytes(&innerPacket.payload)

	MainRouterState_setPeerSession(state, peerID, session)
	MainRouterState_dispatchApplicationPacket(pm, state, peerID, innerPacket)
}

MainRouterState_handlePlaintextPacket :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	packet: common.Packet,
) {
	#partial switch packet.messageType {
	case .ClientHello:
		MainRouterState_handleClientHello(pm, state, peerID, packet.payload)
	case .ClientRegister:
		// Protocol 25 (D12): only encrypted, from a registering session.
		MainRouterState_protocolViolation(pm, state, peerID, "Unexpected ClientRegister")
	case .ClientAuthRequest:
		MainRouterState_handleClientAuthRequest(pm, state, peerID, packet.payload)
	case .EncryptedPacket:
		MainRouterState_protocolViolation(
			pm,
			state,
			peerID,
			"Encrypted packet received before auth",
		)
	case:
		MainRouterState_protocolViolation(pm, state, peerID, "Unexpected plaintext message")
	}
}

MainRouterState_handleNetworkDataReceived :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	msg: NetworkDataReceived,
) {
	// The control channel and the file channel (protocol 26) reach the router. Anything else is
	// dropped without a protocol violation: datagrams on other channels (voice is channel 2)
	// are not authenticated by ENet, so letting them end a session would hand any spoofer a
	// way to disconnect people. Channel 5 is reliable and sequenced like channel 1.
	switch msg.channel {
	case .Chat:
	case .FileTransfer:
		MainRouterState_handleFilePacket(pm, state, msg.peerId, msg.data)
		return
	case .Voice:
		// The network thread's VoiceRelay consumes channel 2; count anything that slips by.
		state.unexpectedVoiceDatagrams += 1
		return
	case .Video:
		// Protocol 36: the network thread's VideoRelay consumes channel 3; count what slips by.
		state.unexpectedVideoDatagrams += 1
		return
	case .None, .Screenshare:
		return
	}
	if len(msg.data) == 0 {
		return
	}

	// A peer still in the handshake (ClientHello, ClientAuthRequest: no session keys yet)
	// sends nothing larger than PRE_AUTH_PACKET_MAX_BYTES; refuse more before decoding it.
	// ENet reassembles fragments up to its own much larger limit, so this is the bound.
	session, ok := MainRouterState_getPeerSession(state, msg.peerId)
	// One that was asked for its device lists (protocol 50) sends a few of those.
	inHandshake := !ok || (!session.isAuthenticated && !session.isRegistering)
	sizeMax := common.PRE_AUTH_PACKET_MAX_BYTES
	if ok && session.isBringingLists {
		sizeMax = common.DEVICE_LIST_SIGN_IN_PACKET_MAX_BYTES
	}
	if inHandshake && len(msg.data) > sizeMax {
		MainRouterState_protocolViolation(pm, state, msg.peerId, "Handshake packet too large")
		return
	}

	packet: common.Packet
	decoded := routerDecode(msg.data, &packet)
	if !decoded {
		MainRouterState_protocolViolation(pm, state, msg.peerId, "Invalid CBOR packet")
		return
	}
	defer delete(packet.payload)

	if !ok {
		session = MainRouterState_ensurePeerSession(state, msg.peerId)
	}

	if session.isAuthenticated {
		MainRouterState_handleEncryptedPacket(pm, state, msg.peerId, packet)
		return
	}
	if session.isRegistering {
		MainRouterState_handleRegisteringPacket(pm, state, msg.peerId, packet)
		return
	}
	if session.isBringingLists {
		MainRouterState_handleBringingListsPacket(pm, state, msg.peerId, packet)
		return
	}

	MainRouterState_handlePlaintextPacket(pm, state, msg.peerId, packet)
}

// Reports a failed database response to the peer and returns true. A successful response with
// the wrong result variant is a router bug, reported the same way rather than crashing.
MainRouterState_databaseFailed :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	response: common.DatabaseQueryResponse,
	resultOK: bool,
) -> bool {
	if !response.success {
		MainRouterState_sendProtocolError(pm, state, peerID, response.message)
		return true
	}
	if !resultOK {
		MainRouterState_sendProtocolError(pm, state, peerID, "Unexpected database result")
		return true
	}
	return false
}

// Refuses the new message request asked to store, by its client message ID (protocol 42), if the
// session that sent it is still there.
MainRouterState_refusePost :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
	refusal: string,
) {
	if _, live := attachmentSession(state, request.peerID, request.sessionID); live {
		MainRouterState_sendProtocolError(
			pm,
			state,
			request.peerID,
			refusal,
			request.clientMessageID,
		)
	}
}

// Why the database could not say what it did with a new message; "" when it did.
MainRouterState_postFailure :: proc(
	response: common.DatabaseQueryResponse,
	resultOK: bool,
) -> string {
	if !response.success {
		return response.message
	}
	return resultOK ? "" : "Unexpected database result"
}

// The refusal of a room create, edit or delete by an account without ManageRooms (protocol 23).
ROOM_MANAGEMENT_REQUIRED_MESSAGE :: "Room management permission required"

MainRouterState_sendAdminRequired :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
) {
	MainRouterState_sendProtocolError(pm, state, peerID, "Admin permission required")
}

// Why a sign-in's identity statement let nobody in. Clients retry the outage on their own, which
// is right for a database that is away (#276) and for an error that passes by itself (#328), and
// wait for the user after the others: a name that is taken, and a statement PostgreSQL refused,
// which it would refuse again.
MainRouterState_identityFailureMessage :: proc(
	state: ^MainRouterState,
	peerID: u32,
	response: common.DatabaseQueryResponse,
) -> string {
	if response.success {
		return "user identity is unavailable"
	}
	// A sign-in whose answer was lost is as good as refused: the next one finds its account.
	if databaseFailedByOutage(response) {
		return DATABASE_UNAVAILABLE_MESSAGE
	}
	// The operator is the only one who can do something about it, also when it does not pass after
	// all, and the client of every such peer comes back until then.
	leftOut, write := 0, true
	if response.passing {
		leftOut, write = LogRepeats_next(&state.passingSignInErrors, time.tick_now())
	}
	if write {
		line := databaseErrorLine(response.message)
		defer delete(line)
		logAfterRepeats(leftOut, "[Main] Could not check the account of peer %d: %s", peerID, line)
	}
	return response.passing ? DATABASE_UNAVAILABLE_MESSAGE : common.ACCOUNT_CHECK_FAILED_MESSAGE
}

MainRouterState_handleDatabaseResult :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	requestID: u64,
	response: common.DatabaseQueryResponse,
) {
	defer IPC__database_query_response_deinit(response)
	request, ok := MainRouterState_getDatabaseRequest(state, requestID)
	if !ok {
		fmt.printfln("[Main] Received database response for unknown request ID %d", requestID)
		return
	}
	defer PendingDBRequest_deinit(request)
	if MainRouterState_outcomeStaysUnknown(pm, state, request, response) {
		return
	}

	switch request.requestType {
	case .ResolveUserIdentity:
		identity, identityOK := response.result.(common.DatabaseUserIdentityResult)
		if response.success && identityOK {
			// #165: approvers hear of a server decline whether or not the applicant stayed.
			MainRouterState_noteServerDeclinedRequest(pm, state, identity)
			// Protocol 50: so must others hear of the lists that it brought.
			MainRouterState_devicesChanged(pm, state, identity.device.changed)
		}
		if !MainRouterState_identityRequestIsLive(state, request) {
			// #166: the session that asked is gone; an account it created is still announced.
			if response.success && identityOK && identity.created && !identity.banned {
				MainRouterState_announceAccountWithoutSession(
					pm,
					state,
					0,
					identity.userId,
					identity.nickname,
					identity.isAdmin,
					identity.isRestricted,
					request.identityPublicKey,
					identity.roleIds[:],
					identity.nicknameLocked,
					identity.permissions,
				)
			}
			return
		}
		if response.success && identityOK && identity.device.status != .Accepted {
			MainRouterState_handleDeviceNotAccepted(pm, state, request.peerID, identity.device)
			return
		}
		if session, sessionOK := &state.peerSessions[request.peerID]; sessionOK {
			// The device is in, or the sign-in fails for another reason.
			session.isBringingLists = false
			session.deviceListsInFlight = false
		}
		if session, sessionOK := MainRouterState_getPeerSession(state, request.peerID);
		   sessionOK && session.isRegistering {
			// An approval re-ran the statement for a registering session (D14).
			MainRouterState_handleRegisteringIdentityResult(pm, state, request.peerID, response)
			return
		}
		if response.success && identityOK && identity.userId <= 0 && identity.needsRegistration {
			MainRouterState_beginRegistration(pm, state, request.peerID, identity)
			return
		}
		if !response.success || !identityOK || identity.userId <= 0 {
			MainRouterState_sendAuthFailure(
				pm,
				state,
				request.peerID,
				MainRouterState_identityFailureMessage(state, request.peerID, response),
			)
			if session, sessionOK := MainRouterState_getPeerSession(state, request.peerID);
			   sessionOK {
				session.transport.phase = .Failed
				MainRouterState_setPeerSession(state, request.peerID, session)
			}
			MainRouterState_disconnectPeer(pm, request.peerID)
			return
		}

		if identity.banned {
			MainRouterState_refuseBannedSignIn(pm, state, request.peerID, identity.banReason)
			return
		}
		if identity.renamed {
			fmt.printfln(
				"[Main] User %d renamed from %q on peer %d",
				identity.userId,
				identity.previousNickname,
				request.peerID,
			)
		}
		MainRouterState_completeAuthentication(
			pm,
			state,
			request.peerID,
			identity.userId,
			identity.renamed,
			identity.isAdmin,
			identity.nickname,
			identity.nicknameLocked,
			identity.permissions,
			identity.registrationMode,
			identity.isRestricted,
			identity.attachmentUsedBytes,
			identity.created,
			identity.roleIds[:],
			identity.device.signIn,
			identity.device.historyId,
			identity.device.seen,
		)
	case .Devices:
		MainRouterState_handleDevicesResult(pm, state, request, response)
	case .OwnDevices:
		MainRouterState_handleOwnDevicesResult(pm, state, request, response)
	case .RemoveAddedByLost:
		MainRouterState_handleRemoveAddedByLostResult(pm, state, request, response)
	case .ListRooms:
		roomList, roomListOK := response.result.(common.DatabaseRoomListResult)
		if MainRouterState_databaseFailed(pm, state, request.peerID, response, roomListOK) {
			return
		}
		session, sessionOK := MainRouterState_getPeerSession(state, request.peerID)
		// Voice first, as for an edit or a removal, so clients leave a room's voice before they
		// see that it is text-only or gone.
		if sessionOK && session.isAuthenticated {
			MainRouterState_voiceFollowRoomList(
				pm,
				state,
				session.authenticatedUserID,
				roomList.rooms[:],
			)
		}
		MainRouterState_sendPeerMessage(
			pm,
			state,
			request.peerID,
			.ServerListRooms,
			common.ServerListRoomsPayload{rooms = roomList.rooms},
		)
		if sessionOK && session.isAuthenticated {
			// Protocol 24: the account's voice sessions follow its SpeakInVoice in each room.
			MainRouterState_voiceUpdateSpeakPermissions(
				pm,
				state,
				session.authenticatedUserID,
				roomList.rooms[:],
			)
		}
		MainRouterState_voiceSendActiveParticipants(
			pm,
			state,
			request.peerID,
			roomList.rooms[:],
		)
	case .PostChatMessage:
		// Every refusal names the message it answers (protocol 42).
		posted, postedOK := response.result.(common.DatabasePostRoomChatMessageResult)
		refusal := MainRouterState_postFailure(response, postedOK)
		switch {
		case len(refusal) > 0:
		case !posted.isMember:
			refusal = "Not a room member"
		case posted.encryptedRoom:
			refusal = common.ENCRYPTED_ROOM_CHAT_MESSAGE
		case posted.chatDisabled:
			refusal = CHAT_DISABLED_MESSAGE
		case posted.sendDenied:
			refusal = common.ROOM_SEND_NOT_PERMITTED_MESSAGE
		case posted.notEncrypted:
			refusal = common.SEALED_ROOM_MESSAGE_NOT_ENCRYPTED_MESSAGE
		case posted.staleEpoch:
			refusal = common.ROOM_KEY_OUT_OF_DATE_MESSAGE
		case posted.attachDenied:
			refusal = common.ATTACHMENT_SEND_NOT_PERMITTED_MESSAGE
		case posted.attachmentsRefused:
			refusal = common.ATTACHMENT_BIND_REFUSED_MESSAGE
		case posted.signer != .Known:
			refusal = messageSignerRefusal(
				posted.signer,
				common.ROOM_MESSAGE_SIGNATURE_INVALID_MESSAGE,
			)
		case posted.chain == .UnknownDevice:
			refusal = common.ROOM_DEVICE_UNKNOWN_MESSAGE
		case posted.chain == .OtherDevice:
			refusal = common.SEALED_ROOM_MESSAGE_INVALID_MESSAGE
		case posted.duplicate:
			refusal = common.ROOM_MESSAGE_DUPLICATE_MESSAGE
		case posted.notStored:
			refusal = common.MESSAGE_NOT_STORED_MESSAGE
		case posted.storedMessage.deleted:
			// Before anybody heard of it (#329).
			refusal = common.MESSAGE_ALREADY_DELETED_MESSAGE
		}
		if len(refusal) > 0 {
			MainRouterState_refusePost(pm, state, request, refusal)
			return
		}
		chatPayload := common.ServerChatMessagePayload {
			id              = posted.storedMessage.id,
			senderId        = posted.storedMessage.senderId,
			senderNickname  = posted.storedMessage.senderNickname,
			roomId          = posted.storedMessage.roomId,
			timestamp       = posted.storedMessage.timestamp,
			content         = posted.storedMessage.content,
			clientMessageId = posted.storedMessage.clientMessageId,
			sealed          = posted.storedMessage.sealed,
			signature       = posted.storedMessage.signature,
			signer          = posted.storedMessage.signer,
			attachments     = posted.storedMessage.attachments,
		}
		for recipientPeerID, recipientSession in state.peerSessions {
			if recipientSession.isAuthenticated &&
			   MainRouterState_hasRecipientUserID(
				   posted.recipientUserIDs[:],
				   recipientSession.authenticatedUserID,
			   ) {
				chatPayload.change = messageChangeOf(
					posted.changeId,
					posted.recipientUserIDs[:],
					posted.previousChangeIds[:],
					recipientSession.authenticatedUserID,
				)
				MainRouterState_sendPeerMessage(
					pm,
					state,
					recipientPeerID,
					.ServerChatMessage,
					chatPayload,
				)
			}
		}
		if posted.storedMessage.editCount > 0 {
			MainRouterState_sendMissedEdit(
				pm,
				state,
				request,
				posted.storedMessage.id,
				posted.storedMessage.editCount,
				posted.storedMessage.lastEdit,
				posted.recipientUserIDs,
				posted.editChangeId,
				posted.previousEditChangeIds,
			)
		}
	case .GetRoomHistory:
		history, historyOK := response.result.(common.DatabaseRoomHistoryResult)
		if MainRouterState_databaseFailed(pm, state, request.peerID, response, historyOK) {
			return
		}
		if !history.isMember {
			MainRouterState_sendProtocolError(pm, state, request.peerID, "Not a room member")
			return
		}
		MainRouterState_sendPeerMessage(
			pm,
			state,
			request.peerID,
			.ServerRoomHistory,
			common.ServerRoomHistoryPayload {
				roomId = request.roomID,
				messages = history.messages,
				hasOlder = history.hasOlder,
			},
		)
	case .CreateRoom:
		mutation, mutationOK := response.result.(common.DatabaseRoomMutationResult)
		if MainRouterState_databaseFailed(pm, state, request.peerID, response, mutationOK) {
			return
		}
		if mutation.notPermitted {
			MainRouterState_sendProtocolError(
				pm,
				state,
				request.peerID,
				ROOM_MANAGEMENT_REQUIRED_MESSAGE,
			)
			return
		}
		if mutation.refusal == .UnknownAccessRole {
			MainRouterState_sendProtocolError(
				pm,
				state,
				request.peerID,
				common.ROOM_ACCESS_ROLE_UNKNOWN_MESSAGE,
			)
			return
		}
		MainRouterState_sendPeerMessage(
			pm,
			state,
			request.peerID,
			.ServerCreateRoom,
			common.ServerRoomMutationPayload {
				room = mutation.room,
				roomId = mutation.room.id,
				userId = request.targetUserID,
				changed = mutation.changed,
				isMember = mutation.isMember,
			},
		)
		// A Public room includes every account, so every connected session must refresh its
		// room list; an invite room only the creator's, and only when they joined; a Role room
		// (protocol 24) its access roles' holders.
		for recipientPeerID, recipientSession in state.peerSessions {
			if !recipientSession.isAuthenticated {
				continue
			}
			recipientUserID := recipientSession.authenticatedUserID
			if mutation.room.access != .Public &&
			   !(mutation.isMember && recipientUserID == request.targetUserID) &&
			   !MainRouterState_hasRecipientUserID(mutation.addedUserIDs[:], recipientUserID) {
				continue
			}
			MainRouterState_sendPeerMessage(
				pm,
				state,
				recipientPeerID,
				.ServerRoomMembershipChanged,
				common.ServerRoomMembershipChangedPayload {
					roomId = mutation.room.id,
					joined = true,
					userId = recipientUserID,
				},
			)
		}
		// Protocol 31 (#73): room managers list every room, joined or not.
		MainRouterState_sendAdminRoomChanged(pm, state, mutation.room.id, .Created)
	case .EditRoom:
		mutation, mutationOK := response.result.(common.DatabaseRoomMutationResult)
		if MainRouterState_databaseFailed(pm, state, request.peerID, response, mutationOK) {
			return
		}
		if mutation.notPermitted {
			MainRouterState_sendProtocolError(
				pm,
				state,
				request.peerID,
				ROOM_MANAGEMENT_REQUIRED_MESSAGE,
			)
			return
		}
		if !mutation.changed {
			message := "Room not found"
			switch mutation.refusal {
			case .EncryptionFlag:
				message = common.ENCRYPTED_ROOM_FLAG_MESSAGE
			case .EncryptedAccess:
				message = common.ENCRYPTED_ROOM_ACCESS_MESSAGE
			case .UnknownAccessRole:
				message = common.ROOM_ACCESS_ROLE_UNKNOWN_MESSAGE
			case .None:
			}
			MainRouterState_sendProtocolError(pm, state, request.peerID, message)
			return
		}
		// Voice first, as for a deletion, so clients leave the room's voice before they see it
		// become text-only.
		if !common.roomTypeAllowsVoice(mutation.room.roomType) {
			MainRouterState_voiceDisableRoom(pm, state, request.roomID, VOICE_LEFT_TEXT_ONLY)
		}
		MainRouterState_sendPeerMessage(
			pm,
			state,
			request.peerID,
			.ServerEditRoom,
			common.ServerRoomMutationPayload {
				room = mutation.room,
				roomId = request.roomID,
				changed = true,
			},
		)
		// A switch to Public added these accounts: each refreshes its room list. So does a Role
		// room's new holder (protocol 24), and its former members leave, voice first.
		MainRouterState_roomMembersAdded(pm, state, request.roomID, mutation.addedUserIDs[:])
		for removedUserID in mutation.removedUserIDs {
			MainRouterState_voiceEvictUser(
				pm,
				state,
				request.roomID,
				removedUserID,
				VOICE_LEFT_REMOVED_FROM_ROOM,
			)
			MainRouterState_sendRoomMembershipChange(
				pm,
				state,
				request.roomID,
				removedUserID,
				false,
				nil,
				request.peerID,
			)
		}
		MainRouterState_enqueueChannelDatabaseRequest(
			pm,
			state,
			request.peerID,
			common.DatabaseRoomMemberListRequest{roomId = request.roomID},
			PendingDBRequest {
				requestType = .ListEditRoomRecipients,
				roomID = request.roomID,
				name = strings.clone(mutation.room.name),
				description = strings.clone(mutation.room.description),
				roomType = mutation.room.roomType,
				roomAccess = mutation.room.access,
				roomHistory = mutation.room.historyVisibility,
				roomEncrypted = mutation.room.encrypted,
				// The room's log version travels in targetUserID's place.
				targetUserID = mutation.room.logVersion,
				// #104: the accounts the edit added, for the user lists (D17).
				recipientUserIDs = slice.clone_to_dynamic(mutation.addedUserIDs[:]),
			},
		)
		MainRouterState_sendAdminRoomChanged(pm, state, request.roomID, .Edited)
		MainRouterState_refreshInviteLists(pm, state, mutation.revokedInviteCreatorIDs[:])
	case .ListEditRoomRecipients:
		members, membersOK := response.result.(common.DatabaseRoomMemberListResult)
		if MainRouterState_databaseFailed(pm, state, request.peerID, response, membersOK) {
			return
		}
		editPayload := common.ServerRoomMutationPayload {
			room = {
				id = request.roomID,
				name = request.name,
				description = request.description,
				roomType = request.roomType,
				access = request.roomAccess,
				historyVisibility = request.roomHistory,
				encrypted = request.roomEncrypted,
				logVersion = request.targetUserID,
			},
			roomId = request.roomID,
			changed = true,
		}
		for recipientPeerID, recipientSession in state.peerSessions {
			if recipientSession.isAuthenticated &&
			   recipientPeerID != request.peerID &&
			   MainRouterState_hasRecipientUserID(
				   members.userIDs[:],
				   recipientSession.authenticatedUserID,
			   ) {
				MainRouterState_sendPeerMessage(
					pm,
					state,
					recipientPeerID,
					.ServerEditRoom,
					editPayload,
				)
			}
		}
		// #104 (D17): a switch to Public (or a Role room's new holders) may make a restricted
		// member share a room with accounts it did not see.
		MainRouterState_noteMembersAddedVisibility(
			pm,
			state,
			request.recipientUserIDs[:],
			members.userIDs[:],
		)
	case .DeleteRoom:
		mutation, mutationOK := response.result.(common.DatabaseRoomMutationResult)
		if MainRouterState_databaseFailed(pm, state, request.peerID, response, mutationOK) {
			return
		}
		if mutation.notPermitted {
			MainRouterState_sendProtocolError(
				pm,
				state,
				request.peerID,
				ROOM_MANAGEMENT_REQUIRED_MESSAGE,
			)
			return
		}
		if !mutation.changed {
			MainRouterState_sendProtocolError(pm, state, request.peerID, "Room not found")
			return
		}
		// Voice first, so a client leaves the room's voice session before it drops the room.
		MainRouterState_voiceEvictRoom(pm, state, request.roomID, VOICE_LEFT_ROOM_DELETED)
		delete_key(&state.roomLogHeads, request.roomID)
		deletePayload := common.ServerRoomMutationPayload {
			roomId  = request.roomID,
			changed = true,
		}
		for recipientPeerID, recipientSession in state.peerSessions {
			if recipientSession.isAuthenticated &&
			   (recipientPeerID == request.peerID ||
					   MainRouterState_hasRecipientUserID(
						   mutation.memberUserIDs[:],
						   recipientSession.authenticatedUserID,
					   )) {
				MainRouterState_sendPeerMessage(
					pm,
					state,
					recipientPeerID,
					.ServerDeleteRoom,
					deletePayload,
				)
			}
		}
		MainRouterState_sendAdminRoomChanged(pm, state, request.roomID, .Deleted)
		MainRouterState_refreshInviteLists(pm, state, mutation.revokedInviteCreatorIDs[:])
	case .RoomMemberAction:
		MainRouterState_handleRoomMemberActionResult(pm, state, request, response)
	case .AdminListRooms:
		MainRouterState_handleAdminRoomListResult(pm, state, request, response)
	case .PostDirectMessage:
		MainRouterState_handlePostDirectMessageResult(pm, state, request, response)
	case .GetDirectHistory:
		MainRouterState_handleDirectHistoryResult(pm, state, request, response)
	case .ListDirectConversations:
		MainRouterState_handleDirectConversationListResult(pm, state, request, response)
	case .ListUsers:
		MainRouterState_handleUserDirectoryResult(pm, state, request, response)
	case .JoinVoiceMemberCheck:
		MainRouterState_handleJoinVoiceMemberCheckResult(pm, state, request, response)
	case .MarkRead:
		MainRouterState_handleMarkReadResult(pm, state, request, response)
	case .SyncMessages:
		MainRouterState_handleSyncMessagesResult(pm, state, request, response)
	case .ChangedDirects:
		MainRouterState_handleChangedDirectsResult(pm, state, request, response)
	case .SyncMarks:
		MainRouterState_handleSyncMarksResult(request, response)
	case .AdminUserAction:
		MainRouterState_handleAdminUserResult(pm, state, request, response)
	case .ListRoles:
		MainRouterState_handleRoleListResult(pm, state, request, response)
	case .RoleAction:
		MainRouterState_handleRoleActionResult(pm, state, request, response)
	case .ModerationLog:
		MainRouterState_handleModerationLogResult(pm, state, request, response)
	case .ListBans:
		MainRouterState_handleListBansResult(pm, state, request, response)
	case .NewAccounts:
		MainRouterState_handleNewAccountsResult(pm, state, request, response)
	case .ReplaceAccount:
		MainRouterState_handleReplaceAccountResult(pm, state, request, response)
	case .RoomPermissions:
		MainRouterState_handleRoomPermissionsResult(pm, state, request, response)
	case .PublishEncryptionKey:
		MainRouterState_handlePublishEncryptionKeyResult(pm, state, request, response)
	case .FetchUserKeys:
		MainRouterState_handleFetchUserKeysResult(pm, state, request, response)
	case .FetchUserKeyDigests:
		MainRouterState_handleFetchUserKeyDigestsResult(pm, state, request, response)
	case .AppendRoomLog:
		MainRouterState_handleAppendRoomLogResult(pm, state, request, response)
	case .FetchRoomLog:
		MainRouterState_handleFetchRoomLogResult(pm, state, request, response)
	case .StoreRoomKeyEnvelope:
		MainRouterState_handleStoreRoomKeyEnvelopeResult(pm, state, request, response)
	case .FetchRoomKeys:
		MainRouterState_handleFetchRoomKeysResult(pm, state, request, response)
	case .RoomKeyRequestCheck:
		MainRouterState_handleRoomKeyRequestCheckResult(pm, state, request, response)
	case .RejectRoomKeyEnvelope:
		MainRouterState_handleRejectRoomKeyEnvelopeResult(pm, state, request, response)
	case .VisibleRecipients:
		MainRouterState_handleVisibleRecipientsResult(pm, state, request, response)
	case .LoadRestrictedUsers:
		MainRouterState_handleRestrictedUsersResult(pm, state, request, response)
	case .RestrictedChanges:
		MainRouterState_handleRestrictedChangesResult(pm, state, request, response)
	case .LoadKnownAccounts:
		MainRouterState_handleKnownAccountsResult(pm, state, request, response)
	case .RepairDevices:
		MainRouterState_handleRepairDevicesResult(pm, state, request, response)
	case .AccountChanges:
		MainRouterState_handleAccountChangesResult(pm, state, request, response)
	case .Register:
		MainRouterState_handleRegisterResult(pm, state, request, response)
	case .InviteAction:
		MainRouterState_handleInviteResult(pm, state, request, response)
	case .InviteListUpdate:
		MainRouterState_handleInviteListUpdateResult(pm, state, request, response)
	case .RegistrationRequests:
		MainRouterState_handleRegistrationRequestsResult(pm, state, request, response)
	case .RegistrationMode:
		MainRouterState_handleRegistrationModeResult(pm, state, request, response)
	case .Attachment:
		MainRouterState_handleAttachmentResult(pm, state, request, response)
	case .MessageChange:
		MainRouterState_handleMessageChangeResult(pm, state, request, response)
	case .MessageReport:
		MainRouterState_handleMessageReportResult(pm, state, request, response)
	case .RoomLogRepair:
		MainRouterState_handleRoomLogRepairResult(pm, state, request, response)
	case .LoadVideoSettings:
		MainRouterState_handleLoadVideoSettingsResult(pm, state, response)
	case .VideoSettings:
		MainRouterState_handleVideoSettingsResult(pm, state, request, response)
	}
}

// Exit status for a server that could not start: non-zero, so a service manager
// (systemd Restart=on-failure) or a script can tell a failed start from a clean shutdown.
MAIN_STARTUP_FAILURE_EXIT_CODE :: 1

// Exit status for a server that stopped because it must not go on with its database (#276), so
// that a service manager starts it again.
MAIN_DATABASE_FAILURE_EXIT_CODE :: 1

// Ends a failed startup after the caller has printed why and released what it started.
mainExitStartupFailure :: proc() -> ! {
	os.exit(MAIN_STARTUP_FAILURE_EXIT_CODE)
}

main :: proc() {

	fmt.println("=== HayChat Server - Threaded Architecture ===")

	config, configErr := loadConfig()
	if len(configErr) > 0 {
		fmt.eprintfln("[Startup] %s", configErr)
		delete(configErr)
		mainExitStartupFailure()
	}
	fmt.println("Configuration loaded:")
	fmt.printfln(
		"  Database: %s@%s:%d/%s",
		config.databaseUser,
		config.databaseURL,
		config.databasePort,
		config.databaseName,
	)
	fmt.printfln(
		"  Max Restarts: %d (backoff: %v-%v)",
		config.maxRestarts,
		config.restartBackoffMin,
		config.restartBackoffMax,
	)
	retiredVariables := retiredConfigVariablesSet()
	for key in retiredVariables {
		fmt.eprintfln("[Startup] %s is no longer used and is ignored (#31)", key)
	}
	delete(retiredVariables)

	pm := initProcessManager(&config)

	mainInterruptRequested = false
	mainInterruptShutdownQueued = false
	registerMainInterruptHandler()
	when HAYCHAT_TEST_SWEEP {
		attachmentSweepTriggerRegister()
	}

	fmt.println("=== Starting Service Threads ===")
	if !spawnProcess(&pm, .Database) {
		fmt.eprintln("[Startup] failed to start the database service thread")
		pm.shouldShutdown = true
		shutdownAllProcesses(&pm)
		mainExitStartupFailure()
	}
	if databaseStartupErr := waitForDatabaseStartupAck(&pm); len(databaseStartupErr) > 0 {
		fmt.eprintfln("[Startup] %s", databaseStartupErr)
		pm.shouldShutdown = true
		shutdownAllProcesses(&pm)
		delete(databaseStartupErr)
		mainExitStartupFailure()
	}
	if !spawnProcess(&pm, .Storage) {
		fmt.eprintln("[Startup] failed to start the storage service thread")
		pm.shouldShutdown = true
		shutdownAllProcesses(&pm)
		mainExitStartupFailure()
	}
	if !spawnProcess(&pm, .Network) {
		fmt.eprintln("[Startup] failed to start the network service thread")
		pm.shouldShutdown = true
		shutdownAllProcesses(&pm)
		mainExitStartupFailure()
	}

	fmt.println("=== Server Running ===")
	fmt.println("Main thread is supervising network, database and storage threads")

	mainLoop(&pm)

	fmt.println("=== Server Shutdown Complete ===")
	if pm.exitCode != 0 {
		os.exit(pm.exitCode)
	}
}

waitForDatabaseStartupAck :: proc(pm: ^ProcessManager) -> string {
	return waitForDatabaseStartupAckWithTimeout(pm, DATABASE_STARTUP_ACK_TIMEOUT)
}

// Waits until the database worker is ready, and returns why the server must not start otherwise
// (owned). timeout bounds everything but the migrations: it does not run from the first of them
// until they are committed, and then begins again.
waitForDatabaseStartupAckWithTimeout :: proc(
	pm: ^ProcessManager,
	timeout: time.Duration,
) -> string {
	start := time.tick_now()
	migration: DatabaseMigrationStarted // the one that runs; version 0 for none
	migrationReport: time.Duration
	for migration.version > 0 || time.tick_since(start) < timeout {
		if mainInterruptRequested {
			if migration.version > 0 {
				return fmt.aprintf(
					"startup interrupted during database migration %d (%s); PostgreSQL undoes " +
					"what is not finished, and the next start does it again",
					migration.version,
					migration.name,
				)
			}
			return strings.clone("startup interrupted before database became ready")
		}
		if migration.version > 0 && time.tick_since(start) >= migrationReport {
			fmt.printfln(
				"[Database] Still applying database migration %d (%s) after %v",
				migration.version,
				migration.name,
				time.duration_round(time.tick_since(start), time.Second),
			)
			migrationReport = databaseMigrationNextReport(migrationReport)
		}

		msg, err := IPC_Client_poll(pm.config.mainEndpoint)
		if err != nil {
			sync.mutex_lock(&pm.processMutex)
			databaseRunning := pm.databaseProcess.isRunning
			sync.mutex_unlock(&pm.processMutex)
			if !databaseRunning {
				return fmt.aprintf(
					"database startup failed: worker exited before reporting readiness for %s@%s:%d/%s",
					pm.config.databaseUser,
					pm.config.databaseURL,
					pm.config.databasePort,
					pm.config.databaseName,
				)
			}

			IPC_Client_wait(pm.config.mainEndpoint, MAIN_IDLE_WAIT)
			continue
		}

		#partial switch m in msg {
		case DatabaseMigrationStarted:
			migration = m
			migrationReport = databaseMigrationNextReport(0)
			start = time.tick_now()
		case DatabaseMigrationsCommitted:
			migration = {}
			start = time.tick_now()
		case DatabaseStartupReady:
			return ""
		case DatabaseStartupFailed:
			return m.error
		case ProcessError:
			return m.error
		case ProcessShutdown:
			return strings.clone("database startup interrupted by shutdown")
		case Wake:
		case:
		}
	}

	return fmt.aprintf(
		"database startup timed out after %v waiting for readiness from %s@%s:%d/%s",
		timeout,
		pm.config.databaseUser,
		pm.config.databaseURL,
		pm.config.databasePort,
		pm.config.databaseName,
	)
}

// Each mainLoop pass handles at most this many IPC messages before it runs the supervisor
// checks, and waits at most MAIN_IDLE_WAIT for a message when the queue was empty.
MAIN_IPC_DRAIN_LIMIT :: 1024
MAIN_IDLE_WAIT :: 5 * time.Millisecond

@(private)
mainLoop :: proc(pm: ^ProcessManager) {
	running := true
	routerState := MainRouterState_init(pm)
	defer MainRouterState_deinit(&routerState)
	// Protocol 25 (D17): which accounts are restricted, before presence goes out.
	MainRouterState_loadRestrictedUsers(pm, &routerState)
	MainRouterState_loadKnownAccounts(pm, &routerState)
	MainRouterState_repairDevices(pm, &routerState)
	// Protocol 36 (V20): the stored video settings, before any sign-in is answered (the
	// database worker answers in order).
	MainRouterState_videoLoadSettings(pm, &routerState)

	lastStatusLog := time.now()
	lastRegistrationSweep := time.tick_now()
	for running {
		if mainInterruptRequested {
			queueMainInterruptShutdown(pm)
		}

		// Handle everything that is queued: one message per pass let fan-out and database
		// results back up behind the supervisor checks and the yield.
		processed := 0
		for running && processed < MAIN_IPC_DRAIN_LIMIT {
			msg, err := IPC_Client_poll(pm.config.mainEndpoint)
			if err != nil {
				break
			}
			processed += 1
			running = mainLoopHandleMessage(pm, &routerState, msg)
		}

		if !pm.shouldShutdown {
			if ProcessManager_shouldScheduleRestart(pm, .Network) {
				MainRouterState_prepareForProcessStop(
					pm,
					&routerState,
					.Network,
					"network service restarted",
				)
				restartProcess(pm, .Network)
			}
			if ProcessManager_shouldScheduleRestart(pm, .Database) {
				MainRouterState_prepareForProcessStop(
					pm,
					&routerState,
					.Database,
					"database service restarted",
				)
				restartProcess(pm, .Database)
			}
			if ProcessManager_shouldScheduleRestart(pm, .Storage) {
				MainRouterState_prepareForProcessStop(
					pm,
					&routerState,
					.Storage,
					"storage service restarted",
				)
				restartProcess(pm, .Storage)
			}
			ProcessManager_pumpRestarts(pm)
		}

		// D13, #419: how long a session may take to sign up or in; checked once a second.
		if time.tick_since(lastRegistrationSweep) >= time.Second {
			lastRegistrationSweep = time.tick_now()
			MainRouterState_expireSignIns(pm, &routerState, lastRegistrationSweep)
			MainRouterState_expireRegisteringSessions(pm, &routerState, lastRegistrationSweep)
			MainRouterState_expireBringingLists(pm, &routerState, lastRegistrationSweep)
			MainRouterState_expireEnvelopeUploads(&routerState, lastRegistrationSweep)
			// #105, #258: forget addresses whose buckets are full again.
			MainRouterState_pruneRegistrationAddresses(
				&routerState,
				registrationLimitsFromConfig(pm.config),
				lastRegistrationSweep,
			)
		}

		// Attachments (protocol 26): paced transfers, progress, the sweeper and the startup scan.
		MainRouterState_attachmentsTick(pm, &routerState, time.tick_now())
		MainRouterState_messageReportsTick(pm, &routerState, time.tick_now())
		MainRouterState_ownDevicesTick(pm, &routerState, time.tick_now())
		// Video (protocol 36): the allocator once a second, rate-limited sends in between.
		MainRouterState_videoTick(pm, &routerState, MainRouterState_videoNow(&routerState))
		// #75: reads of changes made in the database that failed are asked again.
		MainRouterState_databaseChangesTick(pm, &routerState, time.tick_now())

		if time.since(lastStatusLog) >= SERVER_STATUS_LOG_INTERVAL {
			mainLogStatus(pm, &routerState)
			lastStatusLog = time.now()
		}

		// Sleep on the queue instead of spinning; a push wakes the wait at once.
		if running && processed == 0 {
			IPC_Client_wait(pm.config.mainEndpoint, MAIN_IDLE_WAIT)
		}
	}

	mainLogStatus(pm, &routerState)
	shutdownAllProcesses(pm)
}

// mainLoopHandleMessage routes one message popped from the main queue. It returns false when
// the main loop should stop.
mainLoopHandleMessage :: proc(
	pm: ^ProcessManager,
	routerState: ^MainRouterState,
	msg: Message,
) -> bool {
	switch m in msg {
	case NetworkSendData,
	     NetworkBroadcast,
	     NetworkDisconnectPeer,
	     NetworkVoiceRoute,
	     NetworkVoiceReset:
	// Commands are generated by main and should not loop back here.
	case NetworkVoiceSessionOpen, NetworkVideoSessionOpen, NetworkVideoRoute, StorageCommand:
		// Never addressed to main; wipe the keys rather than drop them as they are.
		stray := msg
		IPC__message_deinit(&stray)
	case StorageResponse:
		MainRouterState_handleStorageResponse(pm, routerState, m)
	case NetworkPeerConnected:
		routerState.connectedPeers[m.peerId] = true
		session := RouterPeerSession_init()
		session.peerAddress = registrationAddressFromENet(m.address)
		session.connectedAt = time.tick_now()
		MainRouterState_setPeerSession(routerState, m.peerId, session)
	case NetworkPeerDisconnected:
		MainRouterState_handlePeerDisconnected(pm, routerState, m.peerId)
	case NetworkDataReceived:
		MainRouterState_handleNetworkDataReceived(pm, routerState, m)
		delete(m.data)
	case DatabaseQuery:
		IPC_Server_send(&pm.config.databaseContext, pm.config.databaseEndpoint, m)
	case DatabaseQueryResult:
		MainRouterState_handleDatabaseResult(pm, routerState, m.request_id, m.response)
	case DatabaseError:
		MainRouterState_handleDatabaseResult(
			pm,
			routerState,
			m.request_id,
			common.DatabaseQueryResponse{success = false, message = m.error},
		)
	case DatabaseChangeNotification:
		MainRouterState_handleDatabaseChange(pm, routerState, m)
		delete(m.ids)
	case DatabaseChangeListening:
		MainRouterState_databaseChangesListening(pm, routerState)
	case DatabaseStartupReady:
		// The server's own start consumed its message; this is a worker the supervisor started
		// again, on a connection of its own.
		MainRouterState_databaseConnectionChanged(pm, routerState, true)
	case DatabaseStartupFailed:
		fmt.eprintfln("[Main] The database service did not start again: %s", m.error)
		delete(m.error)
	case DatabaseConnectionChanged:
		MainRouterState_databaseConnectionChanged(pm, routerState, m.connected)
	case DatabaseConnectionFailed:
		fmt.eprintfln("[Main] Shutting down: %s", m.error)
		delete(m.error)
		pm.exitCode = MAIN_DATABASE_FAILURE_EXIT_CODE
		mainBeginShutdown(pm, routerState)
		return false
	case ProcessShutdown:
		mainBeginShutdown(pm, routerState)
		return false
	case DatabaseMigrationStarted, DatabaseMigrationsCommitted:
	// The start waited for them; a worker that was started again finds nothing to migrate.
	case ProcessRestart, Wake:
	// Main sends ProcessRestart to the services (restartProcess) and never receives one; a Wake
	// only ends IPC_Client_wait early.
	case ProcessError:
		fmt.printfln("[Main] Process error: %s\n", m.error)
	case:
	}
	return true
}

// The main loop is about to stop: nothing is restarted any more, and whoever waits for the
// database hears why no answer comes.
@(private = "file")
mainBeginShutdown :: proc(pm: ^ProcessManager, routerState: ^MainRouterState) {
	sync.mutex_lock(&pm.processMutex)
	pm.shouldShutdown = true
	sync.mutex_unlock(&pm.processMutex)
	MainRouterState_failPendingDatabaseRequests(pm, routerState, "server shutting down")
}
