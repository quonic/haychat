package client

import "../common"
import "core:crypto"
import "core:crypto/ecdh"
import "core:crypto/mlkem"
import "core:encoding/cbor"
import "core:fmt"
import "core:strings"
import "core:time"
import "vendor:ENet"

// ENet channel 1 carries every control packet (the handshake and all CBOR traffic); channel
// 2 is reserved for voice datagrams, channel 3 for video fragments (protocol 36,
// video_network.odin) and channel 5 for attachment chunks (protocol 26). The host allocates
// channels 0..5, matching the server.
STARTUP_AUTH_CHANNEL_CHAT :: u8(1)
STARTUP_AUTH_CHANNEL_VOICE :: u8(2)
STARTUP_AUTH_CHANNEL_VIDEO :: u8(3)
STARTUP_AUTH_CHANNEL_FILE :: u8(5)
STARTUP_AUTH_CHANNEL_COUNT :: uint(6)

#assert(STARTUP_AUTH_CHANNEL_CHAT == u8(common.TransportChannel.Control))
#assert(STARTUP_AUTH_CHANNEL_VOICE == u8(common.TransportChannel.Voice))
#assert(STARTUP_AUTH_CHANNEL_VIDEO == u8(common.TransportChannel.Video))
#assert(STARTUP_AUTH_CHANNEL_FILE == u8(common.TransportChannel.File))
#assert(uint(STARTUP_AUTH_CHANNEL_FILE) < STARTUP_AUTH_CHANNEL_COUNT)

ClientTransportResult :: struct {
	responsePacketBytes: []u8,
	hasResponse:         bool,
	// Protocol 25: the decoded ServerRegistrationRequired (message owned) when the handshake
	// ended in the registering state.
	registration:        common.ServerRegistrationRequiredPayload,
	hasRegistration:     bool,
	// The server asked for the account's device lists, and the response has them (#86).
	bringsLists:         bool,
	// The packet opened with the session's keys, so the server that signed ServerHello made it.
	opened:              bool,
}

ClientTransportRuntimeEventKind :: enum {
	None,
	RoomChatReceived,
	RoomListReceived,
	RoomHistoryReceived,
	RoomMembershipChanged,
	RoomEdited,
	RoomDeleted,
	ProtocolError,
	// Connection lifecycle, emitted by the connect state machine in connection.odin.
	Connecting,
	Connected,
	ConnectFailed,
	Disconnected,
	// Direct messages, the user directory, and presence (protocol 7).
	DirectMessageReceived,
	DirectHistoryReceived,
	UserListReceived,
	DirectConversationsReceived,
	UserPresenceChanged,
	// The creator's answer to ClientCreateRoom (protocol 8): room holds the new room.
	RoomCreated,
	// ServerReadMarker (protocol 11): readMarker holds the moved marker. Nothing to free.
	ReadMarkerReceived,
	// Voice control (protocol 10, voice_state.odin). VoiceParticipants carries roomID and the
	// room's full participant set in voiceParticipants; VoiceJoinRejected and VoiceLeft carry
	// roomID and the server's reason in message. Voice frames are never runtime events.
	VoiceParticipants,
	VoiceJoinRejected,
	VoiceLeft,
	// Admin actions (protocol 14). UserUpdated carries an account's full directory entry in
	// user (ServerUserUpdated). AccountUpdated carries this account's isAdmin, nickname and
	// nicknameLocked (ServerAccountUpdated, #41). AdminActionResult answers this session's admin
	// request: adminAction, peerUserID (the target) and the server's sentence in message.
	// SessionEnded is ServerSessionEnded: the transport has already ended the session as a
	// failure that is not retried (failureKind Kicked or Banned, message for people, detail the
	// admin's reason), and State handles it exactly like ConnectFailed.
	UserUpdated,
	AccountUpdated,
	AdminActionResult,
	SessionEnded,
	// Room access modes (protocol 15). RoomMembersReceived carries roomID and the members in
	// userIDs (ServerRoomMembers). AdminRoomsReceived carries every room in adminRooms
	// (ServerAdminRooms). RoomMemberResult answers this session's add (joined true) or removal
	// (joined false) of peerUserID in roomID, changed false when nothing moved.
	RoomMembersReceived,
	AdminRoomsReceived,
	RoomMemberResult,
	// Account encryption keys (protocol 16, e2ee_state.odin). UserKeysReceived carries
	// ServerUserKeys in userKeys, userDeviceLists (protocol 50), missingUserIDs and
	// outdatedUserIDs (all owned);
	// UserKeyDigestsReceived (protocol 43) ServerUserKeyDigests in userKeyDigests and the same
	// two lists; UserKeyChanged ServerUserKeyChanged's bundle in userKey (nothing owned).
	UserKeysReceived,
	UserKeyDigestsReceived,
	UserKeyChanged,
	// Devices (protocol 50, #86, e2ee_devices.odin). DeviceListsReceived is ServerDeviceLists: the
	// account in peerUserID (0 for Unknown), deviceListsResult and the lists in deviceLists
	// (owned). UserDevicesChanged is ServerUserDevicesChanged: the account in peerUserID.
	// AccountDevicesReceived is ServerAccountDevices (protocol 57) in accountDevices (owned).
	// OwnMessagesReceived is ServerOwnDeviceMessages (protocol 59) in ownMessages (owned), and
	// OwnMessageAnswered is ServerOwnDeviceMessageResult in ownMessageAnswer (owned).
	DeviceListsReceived,
	UserDevicesChanged,
	AccountDevicesReceived,
	OwnMessagesReceived,
	OwnMessageAnswered,
	// ServerRemoveAddedByLostResult (protocol 60): the room in roomID, the person in peerUserID and
	// what became of the request in addedByLostResult.
	AddedByLostAnswered,
	// Encrypted rooms (protocol 18, room_log.odin). RoomLogReceived is ServerRoomLog: roomID,
	// the entries after logAfterVersion in logEntries, the device lists they name in logLists
	// (both owned), the server's head version in logHeadVersion, and hasOlder set when the server
	// has more entries after these.
	RoomLogReceived,
	// Sender chains (protocol 19, room_chains.odin). RoomKeyEnvelopeReceived is a live
	// ServerRoomKeyEnvelope and RoomKeysReceived one page of ServerRoomKeys (roomID, hasOlder
	// when more follow); both carry the envelopes in roomKeyEnvelopes (owned). RoomKeyRequested
	// is ServerRoomKeyRequest: roomID, roomKeyEpoch, roomKeyChainID, the requester in
	// peerUserID with its device in roomKeyDevice (protocol 55), and the chain's sender in senderID
	// (protocol 20). RoomChatReceived carries a
	// sealed message's clientMessageID and sealed (owned).
	RoomKeyEnvelopeReceived,
	RoomKeysReceived,
	RoomKeyRequested,
	// Message sync (protocol 53, message_sync_state.odin): ServerSyncedMessages in syncedMessages
	// and ServerChangedDirects in changedDirects, both owned.
	MessagesSynced,
	ChangedDirectsReceived,
	// Encrypted voice (protocol 21, voice_e2ee.odin). VoiceKeyReceived carries ServerVoiceKey in
	// voiceKey (its envelope owned); VoiceKeyRequested is ServerVoiceKeyRequest: roomID and the
	// requester in peerUserID.
	VoiceKeyReceived,
	VoiceKeyRequested,
	// Roles (protocol 23, roles.odin). RoleListReceived is ServerRoleList: every role in roles
	// (owned). RoleUpdated is ServerRoleUpdated: the role in role (name owned). RoleDeleted is
	// ServerRoleDeleted: the role's ID in roleID. Connected and AccountUpdated carry the
	// account's effective permissions; AdminActionResult carries roleID for a role action.
	RoleListReceived,
	RoleUpdated,
	RoleDeleted,
	// Room permissions (protocol 24, room_permissions.odin). RoomPermissionsReceived is
	// ServerAdminRoomPermissions: roomID and the payload in roomPermissions (arrays owned).
	RoomPermissionsReceived,
	// Registration (protocol 25, #43 G2, registration.odin). RegistrationRequired is
	// ServerRegistrationRequired: the transport is active and registering, with
	// registrationMode, registrationRequestStatus and the server's sentence in message.
	// RegistrationResult is a ServerRegisterResponse other than Created: registerStatus Pending
	// or Refused keep the session registering, Declined has already ended it (failureKind
	// RegistrationDeclined, not retried). Created arrives as Connected with registered set.
	// RegistrationModeChanged is ServerRegistrationMode (registrationMode).
	RegistrationRequired,
	RegistrationResult,
	RegistrationModeChanged,
	// Invites and sign-up requests (registration.odin). InviteCreated is ServerInviteCreated:
	// invite and the code in inviteCode (both owned; the code is wiped when freed). InviteList is
	// ServerInviteList (invites). RegistrationRequests is ServerRegistrationRequests
	// (registrationRequests, pendingCount); RegistrationRequestUpdated is
	// ServerRegistrationRequestUpdated (registrationRequest, pendingCount).
	InviteCreated,
	InviteList,
	RegistrationRequests,
	RegistrationRequestUpdated,
	// Attachment moderation (protocol 28, attachment_moderation.odin). AttachmentRemoved is
	// ServerAttachmentRemoved (attachmentRemoved: blobId, roomId, senderId, recipientId; nothing
	// owned). AttachmentUsageReceived is ServerAdminAttachmentUsage (attachmentUsage, accounts
	// owned). AdminActionResult carries blobID for a RemoveAttachment. Protocol 29:
	// AttachmentRemovalsReceived is ServerAdminAttachmentRemovals (attachmentRemovals, entries
	// owned), and AttachmentRemoved also names the message (chatMessageId, directMessageId).
	AttachmentRemoved,
	AttachmentUsageReceived,
	AttachmentRemovalsReceived,
	// Protocol 47 (moderation.odin): ServerAdminModerationLog (moderationLog, owned) and
	// ServerAdminBans (adminBans, owned).
	ModerationLogReceived,
	AdminBansReceived,
	// A new account for an old one (protocol 62, replace_account.odin): ServerAdminNewAccounts
	// (newAccounts, owned) and ServerAdminReplacedAccount (replacedAccount, owned).
	NewAccountsReceived,
	ReplacedAccount,
	// Editing and deleting messages (protocol 30, message_edits.odin). editKind says Room
	// (roomID) or Direct (senderID and peerUserID the message's sender and recipient; for
	// MessageEditsReceived peerUserID is the conversation's peer). MessageEdited carries the
	// stored edit in messageEdit (owned) and editCount; MessageDeleted the tombstone in
	// messageDeletion (owned); MessageEditsReceived the list in messageEdits (owned). senderID
	// is the message's sender for the first two.
	MessageEdited,
	MessageDeleted,
	MessageEditsReceived,
	// Room changes for room managers (protocol 31, #73, room_members.odin). AdminRoomChanged is
	// ServerAdminRoomChanged: roomID and what changed in adminRoomChange. Nothing owned.
	AdminRoomChanged,
	// Member log repair (protocol 35, #196, room_log_repair.odin). RoomLogStatusReceived is
	// ServerAdminRoomLogStatus (roomLogStatus, rooms owned). AdminActionResult carries roomID
	// for a TruncateRoomLog.
	RoomLogStatusReceived,
	// Video (protocol 36, #207, video_state.odin). VideoStreamsReceived is ServerVideoStreams:
	// roomID and the full list in videoStreams (owned). VideoStartRejected and VideoStreamEnded
	// carry roomID, videoKind and the server's reason in message. VideoKeyframeRequested is
	// ServerVideoKeyframeRequest (roomID, videoKind). VideoBitrateReceived is ServerVideoBitrate
	// in videoBitrate. VideoSettingsChanged is ServerVideoSettings in videoSettings, which
	// Connected also carries (ServerAuthSuccess.video). Fragments are never runtime events.
	VideoStreamsReceived,
	VideoStartRejected,
	VideoStreamEnded,
	VideoKeyframeRequested,
	VideoBitrateReceived,
	VideoSettingsChanged,
	// Protocol 37 (#237, video_load.odin): ServerAdminVideoLoad in videoLoad.
	VideoLoadReceived,
	// Protocol 44 (#232): ServerVideoDrops in videoDrops (its arrays owned).
	VideoDropsReceived,
	// Message reports (protocol 48, #267, message_reports.odin). MessageReportResult is the answer
	// to this session's own report (messageReportResult, nothing owned), MessageReportsReceived a
	// page of the reports this account handles (messageReports, entries owned), and
	// MessageReportChanged one of them filed or closed (messageReportChanged, owned).
	MessageReportResult,
	MessageReportsReceived,
	MessageReportChanged,
	// Protocol 49 (#85, seal_refused.odin): ServerSealRefused in sealRefused (its IDs owned).
	SealRefused,
}

ClientTransportRuntimeEvent :: struct {
	kind:              ClientTransportRuntimeEventKind,
	serverID:          int,
	senderID:          int,
	senderNickname:    string, // Set for .RoomChatReceived
	roomID:            int,
	messageID:         int,
	timestamp:         string,
	message:           string,
	rooms:             [dynamic]common.RoomSummary,
	messages:          [dynamic]common.StoredChatMessage,
	hasOlder:          bool,
	joined:            bool,
	room:              common.RoomSummary,
	// Connection lifecycle fields. userID, nickname, isAdmin and nicknameLocked are set on
	// Connected (nickname is the account's name from ServerAuthSuccess, which an admin may have
	// locked); AccountUpdated uses isAdmin, nickname and nicknameLocked too. retryAt is when the
	// worker tries again after Disconnected or a retryable ConnectFailed.
	userID:            int,
	nickname:          string,
	isAdmin:           bool,
	nicknameLocked:    bool,
	permissions:       common.ServerPermissions,
	failureKind:       ClientConnectFailureKind,
	retryable:         bool,
	retryAt:           time.Tick,
	// Hex server identity key and fingerprint: on a ServerKeyChanged failure, the key the server
	// offered; on Connected, RegistrationRequired and any other failure, a key pinned on first use
	// that the config should store.
	serverPublicKey:   string,
	serverFingerprint: string,
	// Direct message fields. directMessage is set on DirectMessageReceived; peerUserID,
	// directMessages and hasOlder on DirectHistoryReceived; users on UserListReceived;
	// conversations on DirectConversationsReceived; user on UserPresenceChanged. All strings
	// and arrays are owned by the event until State takes them.
	directMessage:     common.StoredDirectMessage,
	peerUserID:        int,
	directMessages:    [dynamic]common.StoredDirectMessage,
	users:             [dynamic]common.UserSummary,
	conversations:     [dynamic]common.DirectConversationSummary,
	user:              common.UserSummary,
	readMarker:        common.ServerReadMarkerPayload,
	// Owned participant entries (nicknames included) on VoiceParticipants.
	voiceParticipants: [dynamic]common.VoiceParticipant,
	// VoiceParticipants: whether this session is itself in the room's voice (the server's
	// per-recipient ServerVoiceParticipants.recipientJoined).
	voiceRecipientJoined: bool,
	// On Connected: the transport's session counter, which voice bindings are checked against
	// (see ClientTransportVoiceBinding).
	sessionGeneration: u64,
	// AdminActionResult: which action the server answered, and (protocol 32) the encrypted
	// rooms a ban could not remove the account from (owned).
	adminAction:       common.AdminAction,
	failedRoomIDs:     [dynamic]int,
	// SessionEnded: the admin's reason, owned (may be empty).
	detail:            string,
	// RoomMembersReceived: the room's members (owned). AdminRoomsReceived: every room (owned).
	userIDs:           [dynamic]int,
	adminRooms:        [dynamic]common.AdminRoomSummary,
	// RoomMemberResult: whether a membership row moved. RoomCreated: isMember says whether the
	// creator is a member of the new room (protocol 15).
	changed:           bool,
	isMember:          bool,
	// UserKeysReceived and UserKeyChanged (protocol 16), UserKeyDigestsReceived (protocol 43).
	userKeys:          [dynamic]common.UserKeyBundle,
	userKeyDigests:    [dynamic]common.UserKeyDigest,
	missingUserIDs:    [dynamic]int,
	outdatedUserIDs:   [dynamic]int,
	userKey:           common.UserKeyBundle,
	// Protocol 50 (#86). signInDevice (owned) and signedInName, the display name that this client
	// signed in with (owned), are set on Connected.
	userDeviceLists:   [dynamic]common.UserDeviceList,
	deviceLists:       [dynamic][]u8,
	// Why the server does not let this device in (ConnectFailed and SessionEnded with
	// DeviceRefused, #86). deviceLists has the lists that it gave as the reason, not checked yet.
	deviceRefusal:     common.DeviceRefusal,
	deviceListsResult: common.DeviceListsResult,
	accountDevices:    [dynamic]common.AccountDevice,
	ownMessages:       common.ServerOwnDeviceMessagesPayload,
	ownMessageAnswer:  common.ServerOwnDeviceMessageResultPayload,
	addedByLostResult: common.AddedByLostResult,
	signInDevice:      common.SignInDevice,
	signedInName:      string,
	// RoomLogReceived (protocol 18).
	logEntries:        [dynamic][]u8,
	logLists:          [dynamic][]u8,
	logAfterVersion:   int,
	logHeadVersion:    int,
	// Protocol 19.
	clientMessageID:   common.ClientMessageID,
	sealed:            []u8,
	// Protocol 22: RoomChatReceived's plaintext message signature.
	signature:         common.SignatureBytes,
	// Protocol 53: which history the server's change numbers belong to (Connected), where a live
	// message, edit or delete stands in its conversation, and the answers of the message sync.
	historyID:         common.HistoryID,
	change:            common.MessageChange,
	syncedMessages:    common.ServerSyncedMessagesPayload,
	changedDirects:    common.ServerChangedDirectsPayload,
	// Protocol 54: RoomChatReceived's, in both forms.
	signer:            common.MessageSigner,
	roomKeyEnvelopes:  [dynamic]common.RoomKeyEnvelope,
	roomKeyEpoch:      int,
	roomKeyChainID:    common.ChainID,
	roomKeyDevice:     common.DevicePublicKeyBytes,
	// Protocol 21.
	voiceKey:          common.ServerVoiceKeyPayload,
	// Protocol 23.
	roles:             [dynamic]common.RoleSummary,
	role:              common.RoleSummary,
	roleID:            int,
	// Protocol 24.
	roomPermissions:   common.ServerAdminRoomPermissionsPayload,
	// Protocol 25 (registration). registrationMode is set on Connected, RegistrationRequired
	// and RegistrationModeChanged; isRestricted on Connected and AccountUpdated. registered
	// marks the Connected that a ServerRegisterResponse{Created} produced.
	registrationMode:          common.RegistrationMode,
	registrationRequestStatus: common.RegistrationRequestStatus,
	registerStatus:            common.RegisterStatus,
	isRestricted:              bool,
	registered:                bool,
	invite:                    common.InviteSummary,
	invites:                   [dynamic]common.InviteSummary,
	inviteCode:                string,
	inviteID:                  int,
	requestID:                 int,
	registrationRequests:      [dynamic]common.RegistrationRequestSummary,
	registrationRequest:       common.RegistrationRequestSummary,
	pendingCount:              int,
	// Protocol 27: the attachment limits ServerAuthSuccess announced (Connected), and a room
	// message's attachments (RoomChatReceived, owned).
	attachmentLimits:          common.AttachmentLimits,
	attachments:               [dynamic]common.AttachmentRef,
	// Protocol 28.
	attachmentRemoved:         common.ServerAttachmentRemovedPayload,
	attachmentUsage:           common.ServerAdminAttachmentUsagePayload,
	attachmentRemovals:        common.ServerAdminAttachmentRemovalsPayload,
	// Protocol 47.
	moderationLog:             common.ServerAdminModerationLogPayload,
	adminBans:                 common.ServerAdminBansPayload,
	// Protocol 62.
	newAccounts:               [dynamic]common.AdminNewAccount,
	replacedAccount:           common.ServerAdminReplacedAccountPayload,
	blobID:                    common.AttachmentBlobID,
	// Protocol 30.
	editKind:                  common.MessageEditsKind,
	editCount:                 int,
	messageEdit:               common.MessageEdit,
	messageDeletion:           common.MessageDeletion,
	messageEdits:              [dynamic]common.MessageEdit,
	// Protocol 47.
	messageReportResult:       common.ServerMessageReportResultPayload,
	messageReports:            common.ServerMessageReportsPayload,
	messageReportChanged:      common.ServerMessageReportChangedPayload,
	// Protocol 31.
	adminRoomChange:           common.AdminRoomChange,
	// Protocol 35.
	roomLogStatus:             common.ServerAdminRoomLogStatusPayload,
	// Protocol 36.
	videoStreams:              [dynamic]common.VideoStreamInfo,
	videoKind:                 common.VideoStreamKind,
	videoBitrate:              common.ServerVideoBitratePayload,
	videoSettings:             common.VideoSettings,
	// Protocol 37.
	videoLoad:                 common.VideoLoad,
	// Protocol 41: the video relay's per-session caps ServerAuthSuccess announced (Connected).
	videoSessionLimits:        common.VideoSessionLimits,
	// Protocol 44.
	videoDrops:                common.ServerVideoDropsPayload,
	// Protocol 49.
	sealRefused:               common.ServerSealRefusedPayload,
}

ClientServerTransport :: struct {
	serverID:                  int,
	serverName:                string,
	serverHost:                string,
	serverPort:                i32,
	nickname:                  string,
	// The key pair of this device, which signs the sign-in, and the account it is a device of
	// (#86).
	clientDevicePrivateKey:    common.IdentityPrivateKeyBytes,
	clientDeviceKey:           common.DevicePublicKeyBytes,
	clientIdentityPublicKey:   common.IdentityPublicKeyBytes,
	clientEphemeralPrivateKey: ecdh.Private_Key,
	clientEphemeralPublicKey:  common.KeyExchangePublicKeyBytes,
	// Since protocol 38: this attempt's ML-KEM-768 key pair, made with the X25519 key
	// (ClientServerTransport_newEphemeralKeys); the decapsulation key and the X25519 private
	// key are cleared as soon as ServerHello is answered.
	clientKemPrivateKey:       mlkem.Decapsulation_Key,
	clientKemPublicKey:        common.TransportKemPublicKeyBytes,
	sessionID:                 common.SessionID,
	pendingKeys:               common.DirectionalTransportKeys,
	pendingKeysReady:          bool,
	transport:                 common.TransportState,
	authenticatedUserID:       int,
	// Whether ServerAuthSuccess said the account is an admin; ServerAccountUpdated changes the
	// copy in State, not this one.
	authenticatedIsAdmin:      bool,
	// The account's name and lock from ServerAuthSuccess (protocol 14); owned, empty when the
	// server sent none.
	authenticatedNickname:     string,
	authenticatedNicknameLocked: bool,
	// The account's effective server permissions from ServerAuthSuccess (protocol 23).
	authenticatedPermissions:  common.ServerPermissions,
	// Protocol 25: the server's registration mode and the account's restriction, from
	// ServerAuthSuccess or ServerRegisterResponse{Created}.
	authenticatedRegistrationMode: common.RegistrationMode,
	authenticatedIsRestricted: bool,
	// Protocol 50: what the server said of this device; owned until the Connected event takes it.
	authenticatedDevice:       common.SignInDevice,
	// #86: the account's newest device lists (ClientServerTransport_setDeviceLists), for a server
	// that does not know this device; owned. bringsLists: they are on their way in this attempt,
	// and the next sealed packet is the answer to the sign-in. The refusal of the last attempt or
	// session, until its event takes it.
	deviceLists:               [dynamic][]u8,
	bringsLists:               bool,
	refusal:                   common.ServerDeviceRefusedPayload,
	// Protocol 53: the history the server's change numbers belong to.
	authenticatedHistoryID:    common.HistoryID,
	// Protocol 27 (D18): the server's attachment limits and this account's stored bytes, from
	// ServerAuthSuccess or ServerRegisterResponse{Created}.
	authenticatedAttachments:  common.AttachmentLimits,
	// Protocol 25 (#43 G2): ClientSignInClaims.registering for every attempt (the
	// server's "Use an invite code" setting, or an invite link being followed). Set by the UI
	// thread under the worker lock (ClientServerTransport_setRegistering).
	registering:               bool,
	// Protocol 50 (#86): whether the next sign-in gives the account the display name in nickname
	// (ClientSignInClaims.renameAccount). Set before the network starts (State_e2eeWantsRename),
	// and off after a sign-in, which did it. The key store that says so is found by the server's
	// key, so for a server that is not pinned it is looked up in keyStoreDir (owned) when the
	// handshake brings the key (ClientServerTransport_pinServerIdentity).
	renameAccount:             bool,
	keyStoreDir:               string,
	// The key store of the pinned server is there and could not be read, because another program
	// has it open for instance. It is looked at before every attempt to connect, and there is none
	// until it can be read.
	awaitsKeyStore:            bool,
	// While connection.status is Registering: a ClientRegister is waiting for its answer, and
	// whether the last answer was Pending (a lost session then waits for Check again).
	registerInFlight:          bool,
	registrationPending:       bool,
	// The last refusal while registering, the reason a session the server then ends shows.
	registrationRefusal:       string,
	lastError:                 string,
	enetHost:                  ^ENet.Host,
	enetPeer:                  ^ENet.Peer,
	enetPackets:               ^ClientENetPackets, // made and freed with enetHost
	// Protocol 55 (envelope_upload.odin): the large key envelopes on their way up, in order.
	envelopeUploads:           [dynamic]EnvelopeUpload,
	// Owned copies of the server's pins, so the worker thread never reads State.config.
	pinnedServerPublicKey:     string,
	pinnedServerFingerprint:   string,
	// The key a server offered when it did not match the pin; kept for "Trust the new key".
	rejectedServerPublicKey:   common.IdentityPublicKeyBytes,
	hasRejectedServerKey:      bool,
	// Set when the server or identity config cannot produce a valid ClientHello at all.
	configInvalid:             bool,
	connection:                ClientConnection,
	// Counts established sessions; ClientServerTransport_connected bumps it. A voice binding
	// made for one session is dead in every later one (voice_network.odin).
	sessionGeneration:         u64,
	// When the last packet of this session came, in Unix seconds, and ENet's time of it
	// (ClientServerTransport_noteHeard). Under the worker lock.
	heardAt:                   i64,
	heardENetMS:               u32,
	// The session's generation when a holder of the worker lock last left it, 0 without one: what
	// the transfer worker knows of (network_wait.odin).
	notedSession:              u64,
	// The running voice engine for this server, set and cleared by the UI thread under the
	// worker lock (voice_network.odin). The network worker pushes received frames into it and
	// the voice thread checks it before every send.
	voice:                     ClientTransportVoiceBinding,
	// Voice datagrams in and out, and why any were dropped. Under the worker lock; never reset,
	// so it covers every session of this transport.
	voiceStats:                ClientVoiceNetworkStats,
	// Bytes and packets per ENet channel since this connection attempt (net_stats.odin).
	netStats:                  ClientNetStats,
	// Protocol 26 (attachment_transfer.odin): the transfer worker this server's attachment
	// answers and chunks go to, set and cleared under the worker lock; nil drops them.
	transfers:                 ^ClientTransferWorker,
	// Protocol 36 (video_network.odin): the video session that receives this server's channel 3
	// fragments and sends on it, set and cleared by the UI thread under the worker lock; its
	// datagram counters (never reset); the test fault hook (HAYCHAT_TEST_FAULTS builds).
	video:                     ClientTransportVideoBinding,
	videoStats:                ClientVideoNetworkStats,
	videoFaults:               ClientVideoFaults,
	// The server's video settings from ServerAuthSuccess (protocol 36).
	authenticatedVideo:        common.VideoSettings,
	// What its relay accepts from one session, from ServerAuthSuccess (protocol 41).
	authenticatedVideoSession: common.VideoSessionLimits,
}

ClientServerTransport_setLastError :: proc(transport: ^ClientServerTransport, message: string) {
	if len(transport.lastError) > 0 {
		delete(transport.lastError)
	}
	transport.lastError = strings.clone(message)
}

ClientServerTransport_hasLiveENetSession :: proc(transport: ^ClientServerTransport) -> bool {
	return transport.enetHost != nil && transport.enetPeer != nil
}

// Closes the ENet session. ENet itself stays initialised for the whole process (see
// clientEnsureENetInitialized), so this never deinitialises it.
ClientServerTransport_releaseENetSession :: proc(transport: ^ClientServerTransport) {
	if transport.enetPeer != nil {
		// Tells a still-connected server right away, so it can drop the session; a peer that
		// is already disconnected is only reset.
		ENet.peer_disconnect_now(transport.enetPeer, 0)
		transport.enetPeer = nil
	}
	if transport.enetHost != nil {
		ENet.host_destroy(transport.enetHost)
		transport.enetHost = nil
	}
	ClientServerTransport_clearEnvelopeUploads(transport)
	if transport.enetPackets != nil {
		ClientServerTransport_collectENetDrops(transport)
		free(transport.enetPackets)
		transport.enetPackets = nil
	}
}

ClientServerTransport_clearSessionRuntimeState :: proc(transport: ^ClientServerTransport) {
	ClientServerTransport_releaseENetSession(transport)
	transport.netStats = {}
	peerTrustState := transport.transport.peerTrustState
	common.TransportState_reset(&transport.transport)
	transport.transport.peerTrustState = peerTrustState
	ClientServerTransport_wipeEphemeralKeys(transport)
	transport.sessionID = {}
	common.DirectionalTransportKeys_wipe(&transport.pendingKeys)
	transport.pendingKeysReady = false
	transport.authenticatedUserID = 0
	transport.authenticatedIsAdmin = false
	delete(transport.authenticatedNickname)
	transport.authenticatedNickname = ""
	transport.authenticatedNicknameLocked = false
	transport.authenticatedPermissions = {}
	transport.authenticatedRegistrationMode = {}
	transport.authenticatedIsRestricted = false
	delete(transport.authenticatedDevice.listNames)
	transport.authenticatedDevice = {}
	transport.authenticatedHistoryID = {}
	transport.authenticatedAttachments = {}
	transport.authenticatedVideo = {}
	transport.authenticatedVideoSession = {}
	transport.registerInFlight = false
	transport.registrationPending = false
	delete(transport.registrationRefusal)
	transport.registrationRefusal = ""
	transport.bringsLists = false
}

// Releases the ENet session and every string the transport owns.
ClientServerTransport_deinit :: proc(transport: ^ClientServerTransport) {
	ClientServerTransport_releaseENetSession(transport)
	delete(transport.serverName)
	delete(transport.serverHost)
	delete(transport.nickname)
	delete(transport.keyStoreDir)
	delete(transport.authenticatedNickname)
	delete(transport.authenticatedDevice.listNames)
	common.deviceListsDelete(&transport.deviceLists)
	common.ServerDeviceRefusedPayload_deinit(&transport.refusal)
	delete(transport.registrationRefusal)
	delete(transport.lastError)
	delete(transport.pinnedServerPublicKey)
	delete(transport.pinnedServerFingerprint)
	common.TransportState_deinit(&transport.transport)
	common.DirectionalTransportKeys_wipe(&transport.pendingKeys)
	ClientServerTransport_wipeEphemeralKeys(transport)
	transport^ = {}
}

// Makes this connection attempt's ephemeral X25519 and ML-KEM-768 keys; a fresh pair per attempt
// keeps sessions independent.
ClientServerTransport_newEphemeralKeys :: proc(transport: ^ClientServerTransport) -> bool {
	ClientServerTransport_wipeEphemeralKeys(transport)
	privateKey, publicKey, ok := common.generateKeyExchangeKeyPair()
	if !ok {
		return false
	}
	transport.clientEphemeralPrivateKey = privateKey
	ecdh.private_key_clear(&privateKey)
	transport.clientEphemeralPublicKey = publicKey
	kemPublicKey, kemOK := common.generateTransportKemKeyPair(&transport.clientKemPrivateKey)
	if !kemOK {
		ClientServerTransport_wipeEphemeralKeys(transport)
		return false
	}
	transport.clientKemPublicKey = kemPublicKey
	return true
}

// Clears the attempt's ephemeral private keys (the public halves stay for the transcript).
ClientServerTransport_wipeEphemeralKeys :: proc(transport: ^ClientServerTransport) {
	ecdh.private_key_clear(&transport.clientEphemeralPrivateKey)
	mlkem.decapsulation_key_clear(&transport.clientKemPrivateKey)
}

ClientTransportCatalog_deinit :: proc(catalog: ^[dynamic]ClientServerTransport) {
	for index in 0 ..< len(catalog) {
		ClientServerTransport_deinit(&catalog[index])
	}
	delete(catalog^)
	catalog^ = nil
}

ClientServerTransport_fail :: proc(transport: ^ClientServerTransport, message: string) {
	ClientServerTransport_setLastError(transport, message)
	ClientServerTransport_clearSessionRuntimeState(transport)
	transport.transport.phase = .Failed
}

ClientServerTransport_runtimeProtocolError :: proc(
	transport: ^ClientServerTransport,
	message: string,
) {
	ClientServerTransport_setLastError(transport, message)
}

ClientServerTransport_handleDisconnect :: proc(transport: ^ClientServerTransport) {
	wasFailed := transport.transport.phase == .Failed
	ClientServerTransport_clearSessionRuntimeState(transport)
	if wasFailed {
		transport.transport.phase = .Failed
	}
}

ClientTransportRuntimeEvent_deinit :: proc(event: ^ClientTransportRuntimeEvent) {
	delete(event.senderNickname)
	delete(event.timestamp)
	// The text of a message, among others (#197).
	common.wipeAndDeleteString(&event.message)
	for room in event.rooms {
		delete(room.name)
		delete(room.description)
	}
	delete(event.rooms)
	for &message in event.messages {
		common.StoredChatMessage_deinit(&message)
	}
	delete(event.messages)
	delete(event.sealed)
	for &envelope in event.roomKeyEnvelopes {
		common.RoomKeyEnvelope_deinit(&envelope)
	}
	delete(event.roomKeyEnvelopes)
	common.ServerSyncedMessagesPayload_deinit(&event.syncedMessages)
	common.ServerChangedDirectsPayload_deinit(&event.changedDirects)
	common.ServerVoiceKeyPayload_deinit(&event.voiceKey)
	common.ServerSealRefusedPayload_deinit(&event.sealRefused)
	delete(event.room.name)
	delete(event.room.description)
	delete(event.nickname)
	delete(event.serverPublicKey)
	delete(event.serverFingerprint)
	StoredDirectMessage_deinit(&event.directMessage)
	StoredDirectMessages_deinit(&event.directMessages)
	UserSummaries_deinit(&event.users)
	DirectConversationSummaries_deinit(&event.conversations)
	common.UserSummary_deinit(&event.user)
	for &role in event.roles {
		common.RoleSummary_deinit(&role)
	}
	delete(event.roles)
	common.RoleSummary_deinit(&event.role)
	common.ServerAdminRoomPermissionsPayload_deinit(&event.roomPermissions)
	common.InviteSummary_deinit(&event.invite)
	for &invite in event.invites {
		common.InviteSummary_deinit(&invite)
	}
	delete(event.invites)
	common.wipeAndDeleteString(&event.inviteCode)
	for &request in event.registrationRequests {
		common.RegistrationRequestSummary_deinit(&request)
	}
	delete(event.registrationRequests)
	common.RegistrationRequestSummary_deinit(&event.registrationRequest)
	for &participant in event.voiceParticipants {
		common.VoiceParticipant_deinit(&participant)
	}
	delete(event.voiceParticipants)
	delete(event.detail)
	delete(event.userIDs)
	delete(event.failedRoomIDs)
	AdminRoomSummaries_deinit(&event.adminRooms)
	delete(event.userKeys)
	delete(event.userKeyDigests)
	delete(event.missingUserIDs)
	delete(event.outdatedUserIDs)
	common.userDeviceListsDelete(&event.userDeviceLists)
	common.deviceListsDelete(&event.deviceLists)
	delete(event.accountDevices)
	common.ServerOwnDeviceMessagesPayload_deinit(&event.ownMessages)
	common.ServerOwnDeviceMessageResultPayload_deinit(&event.ownMessageAnswer)
	delete(event.signInDevice.listNames)
	delete(event.signedInName)
	common.deviceListsDelete(&event.logEntries)
	common.deviceListsDelete(&event.logLists)
	common.AttachmentRefs_deinit(&event.attachments)
	common.ServerAdminAttachmentUsagePayload_deinit(&event.attachmentUsage)
	common.ServerAdminAttachmentRemovalsPayload_deinit(&event.attachmentRemovals)
	common.ServerAdminModerationLogPayload_deinit(&event.moderationLog)
	common.ServerAdminBansPayload_deinit(&event.adminBans)
	common.AdminNewAccounts_deinit(&event.newAccounts)
	common.ServerAdminReplacedAccountPayload_deinit(&event.replacedAccount)
	common.ServerAdminRoomLogStatusPayload_deinit(&event.roomLogStatus)
	delete(event.videoStreams)
	common.ServerVideoDropsPayload_deinit(&event.videoDrops)
	common.MessageEdit_deinit(&event.messageEdit)
	common.MessageDeletion_deinit(&event.messageDeletion)
	common.MessageEdits_deinit(&event.messageEdits)
	common.ServerMessageReportsPayload_deinit(&event.messageReports)
	common.ServerMessageReportChangedPayload_deinit(&event.messageReportChanged)
	event^ = {}
}

StoredDirectMessage_deinit :: proc(message: ^common.StoredDirectMessage) {
	delete(message.senderNickname)
	delete(message.recipientNickname)
	delete(message.timestamp)
	common.wipeAndDeleteString(&message.content)
	delete(message.envelope)
	delete(message.ownWrap)
	common.AttachmentRefs_deinit(&message.attachments)
	common.MessageEdit_deinit(&message.lastEdit)
	common.MessageDeletion_deinit(&message.deletion)
	message^ = {}
}

StoredDirectMessages_deinit :: proc(messages: ^[dynamic]common.StoredDirectMessage) {
	for index in 0 ..< len(messages) {
		StoredDirectMessage_deinit(&messages[index])
	}
	delete(messages^)
	messages^ = nil
}

AdminRoomSummaries_deinit :: proc(rooms: ^[dynamic]common.AdminRoomSummary) {
	for entry in rooms {
		delete(entry.room.name)
		delete(entry.room.description)
	}
	delete(rooms^)
	rooms^ = nil
}

UserSummaries_deinit :: proc(users: ^[dynamic]common.UserSummary) {
	for &user in users {
		common.UserSummary_deinit(&user)
	}
	delete(users^)
	users^ = nil
}

DirectConversationSummary_deinit :: proc(conversation: ^common.DirectConversationSummary) {
	delete(conversation.peerNickname)
	delete(conversation.lastTimestamp)
	common.wipeAndDeleteString(&conversation.lastContent)
	delete(conversation.lastEnvelope)
	delete(conversation.lastOwnWrap)
	common.AttachmentRefs_deinit(&conversation.lastAttachments)
	common.MessageEdit_deinit(&conversation.lastEdit)
	common.MessageDeletion_deinit(&conversation.lastDeletion)
	conversation^ = {}
}

DirectConversationSummaries_deinit :: proc(
	conversations: ^[dynamic]common.DirectConversationSummary,
) {
	for index in 0 ..< len(conversations) {
		DirectConversationSummary_deinit(&conversations[index])
	}
	delete(conversations^)
	conversations^ = nil
}

ClientServerTransport_makeRuntimeEvent :: proc(
	transport: ^ClientServerTransport,
	kind: ClientTransportRuntimeEventKind,
	message: string,
	roomID: int = 0,
	senderID: int = 0,
) -> ClientTransportRuntimeEvent {
	return ClientTransportRuntimeEvent {
		kind = kind,
		serverID = transport.serverID,
		senderID = senderID,
		roomID = roomID,
		message = strings.clone(message),
	}
}

ClientServerTransport_runtimeRoomID :: proc(roomID: int) -> int {
	if roomID == 0 {
		return common.GENERAL_ROOM_ID
	}
	return roomID
}

ClientServerTransport_initFailed :: proc(
	server: Server,
	message: string,
) -> ClientServerTransport {
	transport := ClientServerTransport {
		serverID      = server.id,
		serverName    = strings.clone(server.name),
		serverHost    = strings.clone(server.host),
		serverPort    = server.port,
		transport     = common.TransportState_init(.Client),
		configInvalid = true,
	}
	ClientServerTransport_fail(&transport, message)
	transport.connection.status = .Failed
	return transport
}

ClientServerTransport_init :: proc(
	server: Server,
	config: Config,
) -> (
	ClientServerTransport,
	string,
	bool,
) {
	// A per-server display name replaces the global one on that server only.
	nickname := Server_displayName(server, config)
	if len(nickname) < DISPLAY_NAME_MIN_BYTES || len(nickname) > DISPLAY_NAME_MAX_BYTES {
		return {}, CLIENT_INVALID_NICKNAME_MESSAGE, false
	}

	privateKey, deviceKey, accountKey, keysOK := Config_deviceKeys(config)
	defer crypto.zero_explicit(&privateKey, size_of(privateKey))
	if !keysOK {
		return {}, CLIENT_INVALID_IDENTITY_MESSAGE, false
	}

	transport := ClientServerTransport {
			serverID                 = server.id,
			serverName               = strings.clone(server.name),
			serverHost               = strings.clone(server.host),
			serverPort               = server.port,
			nickname                 = strings.clone(nickname),
			clientDevicePrivateKey   = privateKey,
			clientDeviceKey          = deviceKey,
			clientIdentityPublicKey  = accountKey,
			transport                = common.TransportState_init(.Client),
			pinnedServerPublicKey    = strings.clone(server.pinned_server_public_key),
			pinnedServerFingerprint  = strings.clone(server.pinned_server_fingerprint),
			registering              = server.use_invite_code,
		}
	if !ClientServerTransport_newEphemeralKeys(&transport) {
		ClientServerTransport_deinit(&transport)
		return {}, "failed to generate client ephemeral key pair", false
	}
	ClientServerTransport_setDeviceLists(&transport, config)
	return transport, "", true
}

// Takes the account's newest device lists from the config, at most as many as go into one packet
// (a config never has more, Config_setDeviceLists). Under the worker lock once the network runs.
ClientServerTransport_setDeviceLists :: proc(transport: ^ClientServerTransport, config: Config) {
	common.deviceListsDelete(&transport.deviceLists)
	for text in config.device_lists {
		if len(transport.deviceLists) == common.DEVICE_LISTS_PER_PACKET_MAX {
			break
		}
		list := make([]u8, len(text) / 2)
		if !common.decodeHexIntoBuffer(text, list) {
			delete(list)
			continue
		}
		append(&transport.deviceLists, list)
	}
}

// Builds the transport for one server; a config that cannot work yields a failed transport
// that keeps the reason in lastError.
ClientServerTransport_initForServer :: proc(
	server: Server,
	config: Config,
) -> ClientServerTransport {
	transport, message, ok := ClientServerTransport_init(server, config)
	if ok {
		return transport
	}
	return ClientServerTransport_initFailed(server, message)
}

ClientTransportCatalog_init :: proc(config: ^Config) -> [dynamic]ClientServerTransport {
	catalog := make([dynamic]ClientServerTransport, 0, len(config.servers))
	for server in config.servers {
		append(&catalog, ClientServerTransport_initForServer(server, config^))
	}
	return catalog
}

ClientServerTransport_sendENetPacket :: proc(
	host: ^ENet.Host,
	peer: ^ENet.Peer,
	channelID: u8,
	packetBytes: []u8,
	inFlight: ^int = nil,
) -> bool {
	dataPtr: rawptr = nil
	if len(packetBytes) > 0 {
		dataPtr = rawptr(&packetBytes[0])
	}

	packet := ENet.packet_create(dataPtr, uint(len(packetBytes)), {ENet.PacketFlag.RELIABLE})
	if packet == nil {
		return false
	}

	if ENet.peer_send(peer, channelID, packet) != 0 {
		ENet.packet_destroy(packet)
		return false
	}
	if inFlight != nil {
		inFlight^ += 1
		packet.userData = inFlight
		packet.freeCallback = clientENetPacketDone
	}

	ENet.host_flush(host)
	return true
}

ClientServerTransport_beginHandshake :: proc(transport: ^ClientServerTransport) -> ([]u8, bool) {
	transport.pendingKeysReady = false
	transport.bringsLists = false
	transport.transport.phase = .ClientHelloSent

	return common.buildPacketBytes(.ClientHello, ClientServerTransport_clientHello(transport))
}

// This attempt's ClientHello. It says nothing about who connects (protocol 56, #290).
@(private = "file")
ClientServerTransport_clientHello :: proc(transport: ^ClientServerTransport) -> common.ClientHello {
	return common.ClientHello {
		version                  = common.protocolVersion,
		clientEphemeralPublicKey = transport.clientEphemeralPublicKey,
		clientKemPublicKey       = transport.clientKemPublicKey,
	}
}

// Handles one packet of the handshake. ServerHello arrives unencrypted; once it is answered the
// answer to the sign-in must be sealed (protocol 46, #290,
// ClientServerTransport_handleSignInAnswer), and of the unencrypted packets only a refusal still
// means anything (ClientServerTransport_refusedUnsealed). Runs on the network
// worker thread, so it reads the pins from the transport's own copies rather than the shared
// config.
ClientServerTransport_handleIncomingPacket :: proc(
	transport: ^ClientServerTransport,
	packetBytes: []u8,
) -> (
	ClientTransportResult,
	bool,
) {
	result: ClientTransportResult

	outerPacket: common.Packet
	if cbor.unmarshal(packetBytes, &outerPacket) != nil {
		delete(outerPacket.payload)
		ClientServerTransport_fail(transport, "invalid outer packet")
		return result, false
	}
	defer delete(outerPacket.payload)

	#partial switch outerPacket.messageType {
	case .ServerHello:
		if transport.transport.phase != .ClientHelloSent {
			ClientServerTransport_fail(transport, "unexpected ServerHello")
			return result, false
		}

		serverHello: common.ServerHello
		if cbor.unmarshal(outerPacket.payload, &serverHello) != nil {
			ClientServerTransport_fail(transport, "invalid ServerHello payload")
			return result, false
		}

		verified, helloOK := common.verifyServerHello(
			ClientServerTransport_clientHello(transport),
			serverHello,
		)
		if !helloOK {
			ClientServerTransport_fail(transport, "server hello signature verification failed")
			return result, false
		}

		// Refuse to authenticate to a server whose key no longer matches the pin: the user
		// has to accept the new key explicitly. Up to here the client has not said who it is, and
		// to such a server it never does (#290).
		if !ClientServerTransport_pinServerIdentity(
			transport,
			verified.hello.serverIdentityPublicKey,
		) {
			ClientServerTransport_fail(transport, SERVER_KEY_CHANGED_MESSAGE)
			return result, false
		}

		clientAuthRequest, keys, answered := common.answerServerHello(
			verified,
			&transport.clientEphemeralPrivateKey,
			&transport.clientKemPrivateKey,
			transport.clientDevicePrivateKey,
			common.ClientIdentityPayload {
				nickname = transport.nickname,
				clientDeviceKey = transport.clientDeviceKey,
				claims = common.ClientSignInClaims {
					accountKey = transport.clientIdentityPublicKey,
					registering = transport.registering,
					renameAccount = transport.renameAccount,
				},
			},
		)
		defer common.DirectionalTransportKeys_wipe(&keys)
		if !answered {
			ClientServerTransport_fail(transport, "failed to answer ServerHello")
			return result, false
		}
		transport.sessionID = verified.hello.sessionID
		transport.pendingKeys = keys
		transport.pendingKeysReady = true
		transport.transport.phase = .AwaitingAuthResult

		responsePacketBytes, responseOK := common.buildPacketBytes(
			.ClientAuthRequest,
			clientAuthRequest,
		)
		if !responseOK {
			ClientServerTransport_fail(transport, "failed to encode auth request packet")
			return result, false
		}

		result.responsePacketBytes = responsePacketBytes
		result.hasResponse = true
		return result, true

	case .EncryptedPacket:
		// The server's first sealed packet, sequence 0, answers the sign-in. The keys made with
		// ClientAuthRequest become active for it, exactly once: activating them again would
		// start both counters over. After a question for the device lists the second one answers.
		if !transport.bringsLists {
			if transport.transport.phase != .AwaitingAuthResult || !transport.pendingKeysReady {
				ClientServerTransport_fail(
					transport,
					"encrypted packet received before the keys exist",
				)
				return result, false
			}
			ClientServerTransport_activatePendingKeys(transport)
		}
		innerPacket, openOK := common.openPacketForSession(&transport.transport, outerPacket)
		if !openOK {
			ClientServerTransport_fail(transport, "failed to open the server's sign-in answer")
			return result, false
		}
		// The decrypted payload is wiped once it is handled (#189).
		defer common.wipeAndDeleteBytes(&innerPacket.payload)
		answer, signedIn := ClientServerTransport_handleSignInAnswer(transport, innerPacket)
		answer.opened = true
		return answer, signedIn

	case .ServerAuthFailure:
		authFailure: common.ServerAuthFailurePayload
		_ = cbor.unmarshal(outerPacket.payload, &authFailure)
		defer delete(authFailure.message)
		ClientServerTransport_refusedUnsealed(transport, authFailure.message)
		return result, false

	case .ServerProtocolError:
		protocolError: common.ProtocolErrorResponse
		_ = cbor.unmarshal(outerPacket.payload, &protocolError, temp_allocator = context.allocator)
		defer delete(protocolError.message)
		ClientServerTransport_refusedUnsealed(transport, protocolError.message)
		return result, false

	case .ServerAuthSuccess, .ServerRegistrationRequired:
		// The server seals both since protocol 46, so whoever sent this is not a server that
		// has the session's keys. Nothing in it is read.
		ClientServerTransport_fail(transport, UNSEALED_SIGN_IN_ANSWER_MESSAGE)
		return result, false

	case:
		ClientServerTransport_fail(
			transport,
			fmt.tprintf("unexpected server message type: %v", outerPacket.messageType),
		)
		return result, false
	}
}

// Handles the sealed answer to the sign-in (protocol 46, #290): the account, the sign-up notice
// or the refusal. It opened with the session's keys, so it comes from the server that signed
// ServerHello, and its text is believed: only here can a refusal be a ban, a name in use or
// another reason not to try again (classifyConnectFailure). innerPacket is borrowed.
@(private = "file")
ClientServerTransport_handleSignInAnswer :: proc(
	transport: ^ClientServerTransport,
	innerPacket: common.Packet,
) -> (
	result: ClientTransportResult,
	ok: bool,
) {
	broughtLists := transport.bringsLists
	transport.bringsLists = false
	#partial switch innerPacket.messageType {
	case .ServerAuthSuccess:
		authSuccess: common.ServerAuthSuccessPayload
		decodeErr := cbor.unmarshal(innerPacket.payload, &authSuccess)
		defer common.ServerAuthSuccessPayload_deinit(&authSuccess)
		if decodeErr != nil {
			ClientServerTransport_fail(transport, "invalid auth success payload")
			return result, false
		}
		ClientServerTransport_takeAuthSuccess(transport, &authSuccess)
		return result, true

	case .ServerRegistrationRequired:
		// Protocol 25 (#43, D12): the key has no account the server will create at sign-in.
		// The session is registering from here on, and the only packet it sends is a sealed
		// ClientRegister (ClientServerTransport_sendRegister).
		required: common.ServerRegistrationRequiredPayload
		if cbor.unmarshal(innerPacket.payload, &required) != nil ||
		   !common.registrationModeIsSupported(required.mode) {
			common.ServerRegistrationRequiredPayload_deinit(&required)
			ClientServerTransport_fail(transport, "invalid registration notice")
			return result, false
		}
		transport.authenticatedRegistrationMode = required.mode
		transport.registerInFlight = false
		transport.registrationPending = required.status == .Pending
		result.registration = required
		result.hasRegistration = true
		return result, true

	case .ServerAuthFailure:
		authFailure: common.ServerAuthFailurePayload
		decodeErr := cbor.unmarshal(innerPacket.payload, &authFailure)
		defer delete(authFailure.message)
		if decodeErr != nil {
			ClientServerTransport_fail(transport, "invalid auth failure payload")
			return result, false
		}
		ClientServerTransport_fail(transport, authFailure.message)
		return result, false

	case .ServerDeviceRefused:
		// Protocol 50 (#86).
		refused: common.ServerDeviceRefusedPayload
		if cbor.unmarshal(innerPacket.payload, &refused) != nil {
			common.ServerDeviceRefusedPayload_deinit(&refused)
			ClientServerTransport_fail(transport, "invalid device refusal payload")
			return result, false
		}
		ClientServerTransport_fail(transport, common.deviceRefusalMessage(refused.refusal))
		ClientServerTransport_keepRefusal(transport, refused)
		return result, false

	case .ServerDeviceListRequired:
		// Protocol 50 (#86): the server does not know this device. The account's lists do, and the
		// server then answers the sign-in again. It gets them once: they are all the newest ones.
		if broughtLists || len(transport.deviceLists) == 0 {
			ClientServerTransport_fail(transport, common.deviceRefusalMessage(.NotListed))
			return result, false
		}
		packetBytes, packetOK := ClientServerTransport_buildEncryptedPacketBytes(
			transport,
			.ClientStoreDeviceLists,
			common.ClientStoreDeviceListsPayload{lists = transport.deviceLists},
		)
		if !packetOK {
			ClientServerTransport_fail(transport, "failed to encode the device lists")
			return result, false
		}
		transport.bringsLists = true
		result.responsePacketBytes = packetBytes
		result.hasResponse = true
		result.bringsLists = true
		return result, true

	case .ServerProtocolError:
		protocolError: common.ProtocolErrorResponse
		decodeErr := cbor.unmarshal(
			innerPacket.payload,
			&protocolError,
			temp_allocator = context.allocator,
		)
		defer delete(protocolError.message)
		ClientServerTransport_fail(
			transport,
			decodeErr == nil ? protocolError.message : "server protocol error",
		)
		return result, false
	}
	ClientServerTransport_fail(
		transport,
		fmt.tprintf("unexpected answer to the sign-in: %v", innerPacket.messageType),
	)
	return result, false
}

// Keeps a refusal for the event that reports it. refused is owned.
ClientServerTransport_keepRefusal :: proc(
	transport: ^ClientServerTransport,
	refused: common.ServerDeviceRefusedPayload,
) {
	common.ServerDeviceRefusedPayload_deinit(&transport.refusal)
	transport.refusal = refused
}

// Ends the attempt on an unencrypted ServerAuthFailure or ServerProtocolError (protocol 46,
// #290). message is borrowed, and never shown or acted on as it is: see unsealedRefusalText.
@(private = "file")
ClientServerTransport_refusedUnsealed :: proc(
	transport: ^ClientServerTransport,
	message: string,
) {
	ClientServerTransport_fail(
		transport,
		unsealedRefusalText(message, transport.transport.phase),
	)
}

// Activates the transport with the handshake's keys, for the server's first sealed packet, and
// wipes the pending copy.
ClientServerTransport_activatePendingKeys :: proc(transport: ^ClientServerTransport) {
	common.TransportState_activate(
		&transport.transport,
		transport.sessionID,
		transport.pendingKeys,
		transport.transport.peerTrustState,
	)
	common.DirectionalTransportKeys_wipe(&transport.pendingKeys)
	transport.pendingKeysReady = false
}

// Keeps what ServerAuthSuccess (or ServerRegisterResponse.auth) says about the account; takes
// the nickname and the device.
ClientServerTransport_takeAuthSuccess :: proc(
	transport: ^ClientServerTransport,
	authSuccess: ^common.ServerAuthSuccessPayload,
) {
	transport.authenticatedUserID = authSuccess.userId
	transport.authenticatedIsAdmin = authSuccess.isAdmin
	delete(transport.authenticatedNickname)
	transport.authenticatedNickname = authSuccess.nickname
	authSuccess.nickname = ""
	transport.authenticatedNicknameLocked = authSuccess.nicknameLocked
	transport.authenticatedPermissions = authSuccess.permissions & common.SERVER_PERMISSIONS_ALL
	transport.authenticatedRegistrationMode = authSuccess.registrationMode
	transport.authenticatedIsRestricted = authSuccess.isRestricted
	delete(transport.authenticatedDevice.listNames)
	transport.authenticatedDevice = authSuccess.device
	authSuccess.device = {}
	transport.authenticatedHistoryID = authSuccess.historyId
	transport.authenticatedAttachments = authSuccess.attachments
	transport.authenticatedVideo = authSuccess.video
	transport.authenticatedVideoSession = authSuccess.videoSession
}

ClientServerTransport_buildEncryptedPacketBytes :: proc(
	transport: ^ClientServerTransport,
	messageType: common.MessageType,
	payload: any,
) -> (
	[]u8,
	bool,
) {
	if !common.TransportState_canEncrypt(&transport.transport) {
		ClientServerTransport_fail(transport, "transport not established")
		return nil, false
	}

	sealedPacket, sealOK := common.sealPacketForSession(&transport.transport, messageType, payload)
	if !sealOK {
		ClientServerTransport_fail(transport, "failed to seal encrypted packet")
		return nil, false
	}
	defer delete(sealedPacket.payload)

	packetBytes, packetErr := cbor.marshal(sealedPacket)
	if packetErr != nil {
		ClientServerTransport_fail(transport, "failed to marshal encrypted packet")
		return nil, false
	}
	return packetBytes, true
}

// A plaintext room message to send (protocol 22): every one carries a fresh client message ID
// and this profile's signature over the server's identity key, the room, its account and the
// content (State_signRoomChat). Borrowed for the send.
RoomChatSend :: struct {
	roomID:          int,
	content:         string,
	clientMessageID: common.ClientMessageID,
	signature:       common.SignatureBytes,
	// Protocol 27: the files the signature covers (borrowed for the send).
	attachments:     []common.AttachmentRef,
	// Protocol 54: the device whose signature it is.
	signer:          common.MessageSigner,
}

// A borrowed list as the [dynamic] array a payload marshals (the temporary allocator holds the
// array; the references are shallow copies).
attachmentRefsPayload :: proc(refs: []common.AttachmentRef) -> [dynamic]common.AttachmentRef {
	if len(refs) == 0 {
		return nil
	}
	list := make([dynamic]common.AttachmentRef, 0, len(refs), context.temp_allocator)
	append(&list, ..refs)
	return list
}

ClientServerTransport_buildRoomChatPacketBytes :: proc(
	transport: ^ClientServerTransport,
	send: RoomChatSend,
) -> (
	[]u8,
	bool,
) {
	return ClientServerTransport_buildEncryptedPacketBytes(
		transport,
		.ClientChatMessage,
		common.ClientChatMessagePayload {
			roomId = ClientServerTransport_runtimeRoomID(send.roomID),
			content = send.content,
			clientMessageId = send.clientMessageID,
			signature = send.signature,
			attachments = attachmentRefsPayload(send.attachments),
			signer = send.signer,
		},
	)
}

ClientServerTransport_sendRoomChatMessage :: proc(
	transport: ^ClientServerTransport,
	send: RoomChatSend,
) -> bool {
	// Not being connected yet is normal while the worker connects or reconnects, so it only
	// reports an error instead of failing (and tearing down) the session.
	if !ClientServerTransport_isConnected(transport) {
		ClientServerTransport_setLastError(transport, NOT_CONNECTED_MESSAGE)
		return false
	}

	packetBytes, ok := ClientServerTransport_buildRoomChatPacketBytes(transport, send)
	if !ok {
		return false
	}
	defer delete(packetBytes)

	if !ClientServerTransport_sendReliable(transport, STARTUP_AUTH_CHANNEL_CHAT, packetBytes) {
		ClientServerTransport_fail(transport, "failed to send room chat packet")
		return false
	}

	return true
}

ClientServerTransport_sendEncryptedRuntimeMessage :: proc(
	transport: ^ClientServerTransport,
	messageType: common.MessageType,
	payload: any,
	inFlight: ^int = nil,
) -> bool {
	// Not being connected yet is normal while the worker connects or reconnects, so it only
	// reports an error instead of failing (and tearing down) the session.
	if !ClientServerTransport_isConnected(transport) {
		ClientServerTransport_setLastError(transport, NOT_CONNECTED_MESSAGE)
		return false
	}
	packetBytes, ok := ClientServerTransport_buildEncryptedPacketBytes(
		transport,
		messageType,
		payload,
	)
	if !ok {
		return false
	}
	defer delete(packetBytes)
	if !ClientServerTransport_sendReliable(
		transport,
		STARTUP_AUTH_CHANNEL_CHAT,
		packetBytes,
		inFlight,
	) {
		ClientServerTransport_fail(transport, "failed to send encrypted runtime packet")
		return false
	}
	return true
}

ClientServerTransport_requestRoomList :: proc(transport: ^ClientServerTransport) -> bool {
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientListRooms,
		common.ClientListRoomsPayload{},
	)
}

ClientServerTransport_requestRoomHistory :: proc(
	transport: ^ClientServerTransport,
	roomID: int,
	beforeMessageID: int,
	limit: int,
	omitSealed := false,
) -> bool {
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientFetchRoomHistory,
		common.ClientFetchRoomHistoryPayload {
			roomId = ClientServerTransport_runtimeRoomID(roomID),
			beforeMessageID = beforeMessageID,
			limit = limit,
			omitSealed = omitSealed,
		},
	)
}

// One direct message ready to go out (direct_messages_e2ee.odin builds it): an encrypted one
// carries its envelope, a plaintext fallback its content and signature. Borrowed for the send.
DirectMessageSend :: struct {
	recipientUserID: int,
	clientMessageID: common.ClientMessageID,
	envelope:        []u8,
	content:         string,
	signature:       common.SignatureBytes,
	// Protocol 27: complete references for a plaintext message (signed), blob IDs and sizes
	// for a sealed one.
	attachments:     []common.AttachmentRef,
	// Protocol 54: the device whose signature it is, and for an envelope the keys that the server
	// has and that this client leaves out on purpose (State_directRecipients).
	signer:          common.MessageSigner,
	leftOutKeys:     [dynamic]common.EncryptionKeyID,
}

// Direct messages share the room chat channel and the not-connected handling of every other
// runtime request. An envelope goes out as ClientSealedDirectMessage, anything else as the
// signed ClientDirectMessage (protocol 17).
ClientServerTransport_sendDirectMessage :: proc(
	transport: ^ClientServerTransport,
	send: DirectMessageSend,
) -> bool {
	if len(send.envelope) > 0 {
		return ClientServerTransport_sendEncryptedRuntimeMessage(
			transport,
			.ClientSealedDirectMessage,
			common.ClientSealedDirectMessagePayload {
				recipientUserId = send.recipientUserID,
				clientMessageId = send.clientMessageID,
				envelope = send.envelope,
				attachments = attachmentRefsPayload(send.attachments),
				signer = send.signer,
				leftOutKeys = send.leftOutKeys,
			},
		)
	}
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientDirectMessage,
		common.ClientDirectMessagePayload {
			recipientUserId = send.recipientUserID,
			content = send.content,
			clientMessageId = send.clientMessageID,
			signature = send.signature,
			attachments = attachmentRefsPayload(send.attachments),
			signer = send.signer,
		},
	)
}

ClientServerTransport_requestDirectHistory :: proc(
	transport: ^ClientServerTransport,
	peerUserID: int,
	beforeMessageID: int,
	limit: int,
	omitSealed := false,
) -> bool {
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientFetchDirectHistory,
		common.ClientFetchDirectHistoryPayload {
			peerUserId = peerUserID,
			beforeMessageID = beforeMessageID,
			limit = limit,
			omitSealed = omitSealed,
		},
	)
}

ClientServerTransport_requestUserList :: proc(transport: ^ClientServerTransport) -> bool {
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientUserList,
		common.ClientListUsersPayload{},
	)
}

// Account encryption keys (protocol 16): this device's bundle for this server (version 3 since
// protocol 50, #86), once per session.
ClientServerTransport_publishEncryptionKey :: proc(
	transport: ^ClientServerTransport,
	bundle: common.DeviceKeyBundle,
) -> bool {
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientPublishEncryptionKey,
		common.ClientPublishEncryptionKeyPayload {
			encryptionPublicKey = bundle.encryptionPublicKey,
			createdAt = bundle.createdAt,
			signature = bundle.signed.signature,
			kemAlgorithm = bundle.kemAlgorithm,
			kemPublicKey = bundle.kemPublicKey,
			deviceLists = bundle.signed.lists,
		},
	)
}

// Requests the bundles of userIDs: 1..USER_KEYS_FETCH_MAX distinct positive IDs. The server
// answers with ServerUserKeys.
ClientServerTransport_fetchUserKeys :: proc(
	transport: ^ClientServerTransport,
	userIDs: []int,
) -> bool {
	if !common.userKeysFetchIsValid(userIDs) {
		return false
	}
	ids := make([dynamic]int, 0, len(userIDs))
	defer delete(ids)
	append(&ids, ..userIDs)
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientFetchUserKeys,
		common.ClientFetchUserKeysPayload{userIds = ids},
	)
}

// Requests the digests of userIDs' bundles (protocol 43, #259), under fetchUserKeys' rules. The
// server answers with ServerUserKeyDigests.
ClientServerTransport_fetchUserKeyDigests :: proc(
	transport: ^ClientServerTransport,
	userIDs: []int,
) -> bool {
	if !common.userKeysFetchIsValid(userIDs) {
		return false
	}
	ids := make([dynamic]int, 0, len(userIDs))
	defer delete(ids)
	append(&ids, ..userIDs)
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientFetchUserKeyDigests,
		common.ClientFetchUserKeyDigestsPayload{userIds = ids},
	)
}

// Device lists (protocol 50, #86, e2ee_devices.odin): 1..DEVICE_LISTS_PER_PACKET_MAX lists of one
// account that the server may lack. The server answers with ServerDeviceLists.
ClientServerTransport_storeDeviceLists :: proc(
	transport: ^ClientServerTransport,
	lists: [][]u8,
	bundle: Maybe(common.DeviceKeyBundle),
) -> bool {
	if len(lists) == 0 || len(lists) > common.DEVICE_LISTS_PER_PACKET_MAX {
		return false
	}
	payload := common.ClientStoreDeviceListsPayload {
		lists = make([dynamic][]u8, 0, len(lists), context.temp_allocator),
	}
	append(&payload.lists, ..lists)
	if own, ok := bundle.?; ok {
		// Of the account that is signed in; the server knows its ID.
		payload.hasBundle = true
		payload.bundle = common.UserKeyBundle_fromDeviceKeyBundle(
			own,
			transport.clientIdentityPublicKey,
			0,
		)
	}
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientStoreDeviceLists,
		payload,
	)
}

// Tells the server the names of the older encryption keys that this device still has, at most
// HELD_KEYS_MAX (common/direct_message_wraps.odin). It answers nothing.
ClientServerTransport_sendHeldKeys :: proc(
	transport: ^ClientServerTransport,
	names: []common.EncryptionKeyID,
) -> bool {
	payload := common.ClientHeldKeysPayload {
		keyIds = make([dynamic]common.EncryptionKeyID, 0, len(names), context.temp_allocator),
	}
	append(&payload.keyIds, ..names)
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientHeldKeys,
		payload,
	)
}

// Requests lists of an account by their names, 1..DEVICE_LISTS_SERVED_MAX of them. The server
// answers with ServerDeviceLists.
ClientServerTransport_fetchDeviceLists :: proc(
	transport: ^ClientServerTransport,
	userID: int,
	names: []common.DeviceListName,
) -> bool {
	if userID <= 0 || len(names) == 0 || len(names) > common.DEVICE_LISTS_SERVED_MAX {
		return false
	}
	payload := common.ClientFetchDeviceListsPayload {
		userId = userID,
		names  = make([dynamic]common.DeviceListName, 0, len(names), context.temp_allocator),
	}
	append(&payload.names, ..names)
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientFetchDeviceLists,
		payload,
	)
}

// Protocol 59: a message for the account's other devices. The server answers with
// ServerOwnDeviceMessageResult.
ClientServerTransport_sendOwnDeviceMessage :: proc(
	transport: ^ClientServerTransport,
	payload: common.ClientOwnDeviceMessagePayload,
) -> bool {
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientOwnDeviceMessage,
		payload,
	)
}

// Asks for the messages of the account's other devices behind afterID. The server answers with
// ServerOwnDeviceMessages.
ClientServerTransport_fetchOwnDeviceMessages :: proc(
	transport: ^ClientServerTransport,
	afterID: int,
) -> bool {
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientFetchOwnDeviceMessages,
		common.ClientFetchOwnDeviceMessagesPayload{afterId = afterID},
	)
}

// Tells the server which of them it can drop, at most OWN_DEVICE_CONFIRMED_MAX, and with missed
// that this device knows that it missed some. It answers nothing.
ClientServerTransport_confirmOwnDeviceMessages :: proc(
	transport: ^ClientServerTransport,
	ids: []int,
	missed: bool,
) -> bool {
	payload := common.ClientConfirmOwnDeviceMessagesPayload {
		ids    = make([dynamic]int, 0, len(ids), context.temp_allocator),
		missed = missed,
	}
	append(&payload.ids, ..ids)
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientConfirmOwnDeviceMessages,
		payload,
	)
}

// Tells the server that this sign-in's number is stored here (common.SignInDevice).
ClientServerTransport_confirmSignIn :: proc(
	transport: ^ClientServerTransport,
	number: u64,
) -> bool {
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientConfirmSignIn,
		common.ClientConfirmSignInPayload{number = number},
	)
}

// Read state (protocol 11): the server answers with ServerReadMarker on every session of the
// account when the marker moved, and with nothing when it did not.
ClientServerTransport_markRead :: proc(
	transport: ^ClientServerTransport,
	kind: common.ReadMarkerKind,
	conversationID: int,
	messageID: int,
) -> bool {
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientMarkRead,
		common.ClientMarkReadPayload {
			kind = kind,
			conversationId = conversationID,
			messageId = messageID,
		},
	)
}

ClientServerTransport_requestDirectConversations :: proc(
	transport: ^ClientServerTransport,
) -> bool {
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientListDirectConversations,
		common.ClientListDirectConversationsPayload{},
	)
}

// Room management (admins only). The server checks the admin role itself and answers anyone
// else with ServerProtocolError "Admin permission required".
ClientServerTransport_createRoom :: proc(
	transport: ^ClientServerTransport,
	name: string,
	description: string,
	roomType: common.RoomType,
	access: common.RoomAccess,
	historyVisibility: common.RoomHistoryVisibility,
	creatorJoins: bool,
	encrypted := false,
	accessRoleIDs: []int = nil,
) -> bool {
	accessRoles := make([dynamic]int, 0, len(accessRoleIDs))
	defer delete(accessRoles)
	append(&accessRoles, ..accessRoleIDs)
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientCreateRoom,
		common.ClientCreateRoomPayload {
			name = name,
			description = description,
			roomType = roomType,
			access = access,
			historyVisibility = historyVisibility,
			creatorJoins = creatorJoins,
			encrypted = encrypted,
			accessRoleIds = accessRoles,
		},
	)
}

// Room permissions (protocol 24): a room's grants, answered by ServerAdminRoomPermissions.
ClientServerTransport_fetchRoomPermissions :: proc(
	transport: ^ClientServerTransport,
	roomID: int,
) -> bool {
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientAdminFetchRoomPermissions,
		common.ClientAdminFetchRoomPermissionsPayload{roomId = roomID},
	)
}

// Replaces a room's grants; roles is borrowed.
ClientServerTransport_setRoomPermissions :: proc(
	transport: ^ClientServerTransport,
	roomID: int,
	everyone: common.RoomPermissions,
	roles: []common.RoomRoleGrant,
) -> bool {
	grants := make([dynamic]common.RoomRoleGrant, 0, len(roles))
	defer delete(grants)
	append(&grants, ..roles)
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientAdminSetRoomPermissions,
		common.ClientAdminSetRoomPermissionsPayload {
			roomId = roomID,
			everyone = everyone,
			roles = grants,
		},
	)
}

ClientServerTransport_editRoom :: proc(
	transport: ^ClientServerTransport,
	roomID: int,
	name: string,
	description: string,
	roomType: common.RoomType,
	access: common.RoomAccess,
	encrypted := false,
	accessRoleIDs: []int = nil,
) -> bool {
	accessRoles := make([dynamic]int, 0, len(accessRoleIDs))
	defer delete(accessRoles)
	append(&accessRoles, ..accessRoleIDs)
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientEditRoom,
		common.ClientEditRoomPayload {
			roomId = roomID,
			name = name,
			description = description,
			roomType = roomType,
			access = access,
			encrypted = encrypted,
			accessRoleIds = accessRoles,
		},
	)
}

// Encrypted rooms (protocol 18): one signed member log entry, and a fetch of the log after a
// version. The answers, and the fan-out of every stored entry, are ServerRoomLog.
ClientServerTransport_appendRoomLog :: proc(
	transport: ^ClientServerTransport,
	roomID: int,
	entry: []u8,
) -> bool {
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientAppendRoomLog,
		common.ClientAppendRoomLogPayload{roomId = roomID, entry = entry},
	)
}

ClientServerTransport_fetchRoomLog :: proc(
	transport: ^ClientServerTransport,
	roomID, afterVersion: int,
) -> bool {
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientFetchRoomLog,
		common.ClientFetchRoomLogPayload{roomId = roomID, afterVersion = afterVersion},
	)
}

// Protocol 60: asks the server to take userID out of an encrypted room, whom the computer that lost
// is about let in. The server answers with ServerRemoveAddedByLostResult.
ClientServerTransport_removeAddedByLost :: proc(
	transport: ^ClientServerTransport,
	roomID, userID: int,
	lost: common.LostDevice,
) -> bool {
	encoded := common.encodeLostDevice(lost)
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientRemoveAddedByLost,
		common.ClientRemoveAddedByLostPayload {
			roomId = roomID,
			userId = userID,
			lost = encoded[:],
		},
	)
}

// Room members (protocol 15). The server checks who may add, remove, leave and list against
// the room's access mode and answers a refusal with ServerProtocolError.
ClientServerTransport_addRoomMember :: proc(
	transport: ^ClientServerTransport,
	roomID, userID: int,
) -> bool {
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientAddRoomMember,
		common.ClientRoomMembershipPayload{roomId = roomID, userId = userID},
	)
}

ClientServerTransport_removeRoomMember :: proc(
	transport: ^ClientServerTransport,
	roomID, userID: int,
) -> bool {
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientRemoveRoomMember,
		common.ClientRoomMembershipPayload{roomId = roomID, userId = userID},
	)
}

ClientServerTransport_leaveRoom :: proc(transport: ^ClientServerTransport, roomID: int) -> bool {
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientLeaveRoom,
		common.ClientLeaveRoomPayload{roomId = roomID},
	)
}

ClientServerTransport_fetchRoomMembers :: proc(
	transport: ^ClientServerTransport,
	roomID: int,
) -> bool {
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientFetchRoomMembers,
		common.ClientFetchRoomMembersPayload{roomId = roomID},
	)
}

ClientServerTransport_adminListRooms :: proc(transport: ^ClientServerTransport) -> bool {
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientAdminListRooms,
		common.ClientAdminListRoomsPayload{},
	)
}

// Admin actions on accounts (protocol 14). The server checks the admin role and the guards in
// the database and answers with ServerAdminActionResult or a ServerProtocolError.
ClientServerTransport_adminSetRole :: proc(
	transport: ^ClientServerTransport,
	userID: int,
	isAdmin: bool,
) -> bool {
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientAdminSetRole,
		common.ClientAdminSetRolePayload{userId = userID, isAdmin = isAdmin},
	)
}

ClientServerTransport_adminRenameUser :: proc(
	transport: ^ClientServerTransport,
	userID: int,
	nickname: string,
	locked: bool,
) -> bool {
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientAdminRenameUser,
		common.ClientAdminRenameUserPayload{userId = userID, nickname = nickname, locked = locked},
	)
}

ClientServerTransport_adminKickUser :: proc(
	transport: ^ClientServerTransport,
	userID: int,
	reason: string,
) -> bool {
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientAdminKickUser,
		common.ClientAdminKickUserPayload{userId = userID, reason = reason},
	)
}

ClientServerTransport_adminStopVideo :: proc(
	transport: ^ClientServerTransport,
	userID: int,
	reason: string,
) -> bool {
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientAdminStopVideo,
		common.ClientAdminStopVideoPayload{userId = userID, reason = reason},
	)
}

ClientServerTransport_adminBanUser :: proc(
	transport: ^ClientServerTransport,
	userID: int,
	banned: bool,
	reason: string,
) -> bool {
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientAdminBanUser,
		common.ClientAdminBanUserPayload{userId = userID, banned = banned, reason = reason},
	)
}

// Roles (protocol 23). Listing is open to every account; the server checks the admin role for
// the others and answers with ServerAdminActionResult or a ServerProtocolError.
ClientServerTransport_adminListRoles :: proc(transport: ^ClientServerTransport) -> bool {
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientAdminListRoles,
		common.ClientAdminListRolesPayload{},
	)
}

ClientServerTransport_adminSaveRole :: proc(
	transport: ^ClientServerTransport,
	roleID: int,
	name: string,
	permissions: common.ServerPermissions,
) -> bool {
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientAdminSaveRole,
		common.ClientAdminSaveRolePayload {
			roleId = roleID,
			name = name,
			permissions = permissions,
		},
	)
}

ClientServerTransport_adminMoveRole :: proc(
	transport: ^ClientServerTransport,
	roleID, belowRoleID: int,
) -> bool {
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientAdminMoveRole,
		common.ClientAdminMoveRolePayload{roleId = roleID, belowRoleId = belowRoleID},
	)
}

ClientServerTransport_adminDeleteRole :: proc(
	transport: ^ClientServerTransport,
	roleID: int,
) -> bool {
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientAdminDeleteRole,
		common.ClientAdminDeleteRolePayload{roleId = roleID},
	)
}

ClientServerTransport_adminSetUserRoles :: proc(
	transport: ^ClientServerTransport,
	userID: int,
	roleIDs: []int,
) -> bool {
	ids := make([dynamic]int, 0, len(roleIDs))
	defer delete(ids)
	append(&ids, ..roleIDs)
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientAdminSetUserRoles,
		common.ClientAdminSetUserRolesPayload{userId = userID, roleIds = ids},
	)
}

ClientServerTransport_deleteRoom :: proc(transport: ^ClientServerTransport, roomID: int) -> bool {
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientDeleteRoom,
		common.ClientDeleteRoomPayload{roomId = roomID},
	)
}

// Reports a payload that failed to decode as a ProtocolError event.
ClientServerTransport_invalidPayloadEvent :: proc(
	transport: ^ClientServerTransport,
	message: string,
) -> ClientTransportRuntimeEvent {
	ClientServerTransport_runtimeProtocolError(transport, message)
	return ClientServerTransport_makeRuntimeEvent(transport, .ProtocolError, transport.lastError)
}

// The ProtocolError event of a ServerProtocolError payload, naming the message send it refuses
// (protocol 42; zero when it refuses none). Fixed-size byte fields decode through the temporary
// allocator, so it is the heap here.
@(private = "file")
ClientServerTransport_protocolErrorEvent :: proc(
	transport: ^ClientServerTransport,
	payload: []u8,
) -> ClientTransportRuntimeEvent {
	protocolError: common.ProtocolErrorResponse
	decodeErr := cbor.unmarshal(payload, &protocolError, temp_allocator = context.allocator)
	defer delete(protocolError.message)
	if decodeErr != nil {
		ClientServerTransport_runtimeProtocolError(transport, "server protocol error")
	} else {
		ClientServerTransport_runtimeProtocolError(transport, protocolError.message)
	}
	event := ClientServerTransport_makeRuntimeEvent(
		transport,
		.ProtocolError,
		transport.lastError,
	)
	if decodeErr == nil {
		event.clientMessageID = protocolError.clientMessageId
	}
	return event
}

ClientServerTransport_translateRuntimeOpenedPacket :: proc(
	transport: ^ClientServerTransport,
	innerPacket: common.Packet,
) -> (
	ClientTransportRuntimeEvent,
	bool,
) {
	#partial switch innerPacket.messageType {
	// Protocol 26: attachment answers go straight to the transfer worker, never to State.
	case .ServerAttachmentUploadReady,
	     .ServerAttachmentUploadDone,
	     .ServerAttachmentDownloadBegin,
	     .ServerAttachmentRefused:
		ClientServerTransport_receiveAttachmentControl(transport, innerPacket)
		return {}, false
	case .ServerChatMessage:
		chatPayload: common.ServerChatMessagePayload
		if cbor.unmarshal(innerPacket.payload, &chatPayload) != nil {
			common.ServerChatMessagePayload_deinit(&chatPayload)
			ClientServerTransport_runtimeProtocolError(transport, "invalid server chat payload")
			return ClientServerTransport_makeRuntimeEvent(
					transport,
					.ProtocolError,
					transport.lastError,
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .RoomChatReceived,
				serverID = transport.serverID,
				senderID = chatPayload.senderId,
				senderNickname = chatPayload.senderNickname,
				roomID = chatPayload.roomId,
				messageID = chatPayload.id,
				timestamp = chatPayload.timestamp,
				message = chatPayload.content,
				clientMessageID = chatPayload.clientMessageId,
				sealed = chatPayload.sealed,
				signature = chatPayload.signature,
				signer = chatPayload.signer,
				attachments = chatPayload.attachments,
				change = chatPayload.change,
			},
			true

	// Protocol 19: SenderKey envelopes and key requests (room_chains.odin).
	case .ServerRoomKeyEnvelope:
		payload: common.ServerRoomKeyEnvelopePayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil ||
		   payload.envelope.roomId <= 0 ||
		   len(payload.envelope.envelope) == 0 {
			common.ServerRoomKeyEnvelopePayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid room key envelope payload",
				),
				true
		}
		event := ClientTransportRuntimeEvent {
			kind     = .RoomKeyEnvelopeReceived,
			serverID = transport.serverID,
			roomID   = payload.envelope.roomId,
		}
		append(&event.roomKeyEnvelopes, payload.envelope)
		return event, true

	case .ServerRoomKeys:
		payload: common.ServerRoomKeysPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil || payload.roomId <= 0 {
			common.ServerRoomKeysPayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid room keys payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .RoomKeysReceived,
				serverID = transport.serverID,
				roomID = payload.roomId,
				roomKeyEnvelopes = payload.envelopes,
				hasOlder = payload.hasMore,
			},
			true

	case .ServerRoomKeyRequest:
		payload: common.ServerRoomKeyRequestPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil ||
		   payload.roomId <= 0 ||
		   payload.epoch <= 0 ||
		   payload.requesterId <= 0 ||
		   payload.deviceKey == {} {
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid room key request payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .RoomKeyRequested,
				serverID = transport.serverID,
				roomID = payload.roomId,
				roomKeyEpoch = payload.epoch,
				roomKeyChainID = payload.chainId,
				peerUserID = payload.requesterId,
				roomKeyDevice = payload.deviceKey,
				senderID = payload.senderId,
			},
			true

	// Protocol 21: voice keys in encrypted rooms (voice_e2ee.odin).
	case .ServerVoiceKey:
		payload: common.ServerVoiceKeyPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil ||
		   payload.roomId <= 0 ||
		   payload.senderId <= 0 ||
		   payload.epoch <= 0 ||
		   len(payload.envelope) == 0 ||
		   len(payload.envelope) > common.SEALED_ENVELOPE_MAX_BYTES ||
		   (len(payload.wrap) != 0 && len(payload.wrap) != common.ENVELOPE_V3_WRAP_SIZE) ||
		   len(payload.wrapPath) > common.ENVELOPE_V3_PATH_MAX_BYTES {
			common.ServerVoiceKeyPayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid voice key payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .VoiceKeyReceived,
				serverID = transport.serverID,
				roomID = payload.roomId,
				senderID = payload.senderId,
				voiceKey = payload,
			},
			true

	// Protocol 49: a sealed message, edit or chain with a wrap for an outdated key
	// (seal_refused.odin). Fixed-size byte fields decode through CBOR's temporary allocator: the
	// heap here.
	case .ServerSealRefused:
		payload: common.ServerSealRefusedPayload
		if cbor.unmarshal(innerPacket.payload, &payload, temp_allocator = context.allocator) !=
			   nil ||
		   !common.sealRefusedPayloadIsValid(payload) {
			common.ServerSealRefusedPayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid seal refused payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .SealRefused,
				serverID = transport.serverID,
				roomID = payload.roomId,
				clientMessageID = payload.clientMessageId,
				sealRefused = payload,
			},
			true

	// Protocol 36: video control (video_state.odin).
	case .ServerVideoStreams:
		payload: common.ServerVideoStreamsPayload
		// Fixed-size byte fields decode through CBOR's temporary allocator: the heap here, as on
		// the server.
		valid :=
			cbor.unmarshal(innerPacket.payload, &payload, temp_allocator = context.allocator) ==
			nil
		valid = valid && payload.roomId > 0
		for stream in payload.streams {
			valid =
				valid &&
				stream.userId > 0 &&
				common.videoStreamKindIsKnown(stream.kind) &&
				common.videoKindTakesCodec(stream.kind, stream.codec) &&
				common.videoTemporalLayersAreValid(stream.temporalLayers)
		}
		if !valid {
			common.ServerVideoStreamsPayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid video streams payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .VideoStreamsReceived,
				serverID = transport.serverID,
				roomID = payload.roomId,
				videoStreams = payload.streams,
			},
			true

	case .ServerVideoStartRejected, .ServerVideoStreamEnded:
		payload: common.ServerVideoStartRejectedPayload
		#assert(
			size_of(common.ServerVideoStartRejectedPayload) ==
			size_of(common.ServerVideoStreamEndedPayload),
		)
		if cbor.unmarshal(innerPacket.payload, &payload) != nil ||
		   !common.videoStreamKindIsKnown(payload.kind) {
			common.ServerVideoStartRejectedPayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid video stream end payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = innerPacket.messageType == .ServerVideoStreamEnded \
					? .VideoStreamEnded \
					: .VideoStartRejected,
				serverID = transport.serverID,
				roomID = payload.roomId,
				videoKind = payload.kind,
				message = payload.reason,
			},
			true

	case .ServerVideoKeyframeRequest:
		payload: common.ServerVideoKeyframeRequestPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil ||
		   !common.videoStreamKindIsKnown(payload.kind) {
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid video keyframe request payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .VideoKeyframeRequested,
				serverID = transport.serverID,
				roomID = payload.roomId,
				videoKind = payload.kind,
			},
			true

	case .ServerVideoBitrate:
		payload: common.ServerVideoBitratePayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil ||
		   !common.videoStreamKindIsKnown(payload.kind) ||
		   payload.targetKbps < 0 {
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid video bitrate payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .VideoBitrateReceived,
				serverID = transport.serverID,
				roomID = payload.roomId,
				videoKind = payload.kind,
				videoBitrate = payload,
			},
			true

	case .ServerVideoDrops:
		payload: common.ServerVideoDropsPayload
		// The stream ID decodes through CBOR's temporary allocator, as in ServerVideoStreams.
		if cbor.unmarshal(
			   innerPacket.payload,
			   &payload,
			   temp_allocator = context.allocator,
		   ) !=
			   nil ||
		   !common.videoDropsPayloadIsValid(payload) {
			common.ServerVideoDropsPayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid video drops payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .VideoDropsReceived,
				serverID = transport.serverID,
				roomID = payload.roomId,
				videoKind = payload.kind,
				videoDrops = payload,
			},
			true

	case .ServerVideoSettings:
		payload: common.ServerVideoSettingsPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil ||
		   !common.videoSettingsAreValid(payload.settings) {
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid video settings payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .VideoSettingsChanged,
				serverID = transport.serverID,
				videoSettings = payload.settings,
			},
			true

	case .ServerAdminVideoLoad:
		payload: common.ServerAdminVideoLoadPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil ||
		   !common.videoLoadIsValid(payload.load) {
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid video load payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .VideoLoadReceived,
				serverID = transport.serverID,
				videoLoad = payload.load,
			},
			true

	case .ServerVoiceKeyRequest:
		payload: common.ServerVoiceKeyRequestPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil ||
		   payload.roomId <= 0 ||
		   payload.requesterId <= 0 {
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid voice key request payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .VoiceKeyRequested,
				serverID = transport.serverID,
				roomID = payload.roomId,
				peerUserID = payload.requesterId,
			},
			true

	case .ServerListRooms:
		payload: common.ServerListRoomsPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil {
			ClientServerTransport_runtimeProtocolError(transport, "invalid room list payload")
			return ClientServerTransport_makeRuntimeEvent(
					transport,
					.ProtocolError,
					transport.lastError,
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .RoomListReceived,
				serverID = transport.serverID,
				rooms = payload.rooms,
			},
			true

	case .ServerRoomHistory:
		payload: common.ServerRoomHistoryPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil {
			for &message in payload.messages {
				common.StoredChatMessage_deinit(&message)
			}
			delete(payload.messages)
			ClientServerTransport_runtimeProtocolError(transport, "invalid room history payload")
			return ClientServerTransport_makeRuntimeEvent(
					transport,
					.ProtocolError,
					transport.lastError,
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .RoomHistoryReceived,
				serverID = transport.serverID,
				roomID = payload.roomId,
				messages = payload.messages,
				hasOlder = payload.hasOlder,
			},
			true

	case .ServerRoomMembershipChanged:
		payload: common.ServerRoomMembershipChangedPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil {
			ClientServerTransport_runtimeProtocolError(
				transport,
				"invalid room membership payload",
			)
			return ClientServerTransport_makeRuntimeEvent(
					transport,
					.ProtocolError,
					transport.lastError,
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .RoomMembershipChanged,
				serverID = transport.serverID,
				roomID = payload.roomId,
				joined = payload.joined,
				peerUserID = payload.userId,
			},
			true

	case .ServerRoomMemberAdded, .ServerRoomMemberRemoved:
		payload: common.ServerRoomMutationPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil {
			delete(payload.room.name)
			delete(payload.room.description)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid room member payload",
				),
				true
		}
		delete(payload.room.name)
		delete(payload.room.description)
		return ClientTransportRuntimeEvent {
				kind = .RoomMemberResult,
				serverID = transport.serverID,
				roomID = payload.roomId,
				peerUserID = payload.userId,
				joined = innerPacket.messageType == .ServerRoomMemberAdded,
				changed = payload.changed,
			},
			true

	case .ServerRoomMembers:
		payload: common.ServerRoomMembersPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil || payload.roomId <= 0 {
			common.ServerRoomMembersPayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid room members payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .RoomMembersReceived,
				serverID = transport.serverID,
				roomID = payload.roomId,
				userIDs = payload.userIds,
			},
			true

	case .ServerRoomLog:
		payload: common.ServerRoomLogPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil ||
		   payload.roomId <= 0 ||
		   payload.afterVersion < 0 ||
		   payload.headVersion < 0 {
			common.ServerRoomLogPayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid room log payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .RoomLogReceived,
				serverID = transport.serverID,
				roomID = payload.roomId,
				logEntries = payload.entries,
				logLists = payload.lists,
				logAfterVersion = payload.afterVersion,
				logHeadVersion = payload.headVersion,
				hasOlder = payload.hasMore,
			},
			true

	case .ServerAdminRooms:
		payload: common.ServerAdminRoomsPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil {
			common.ServerAdminRoomsPayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid admin room list payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .AdminRoomsReceived,
				serverID = transport.serverID,
				adminRooms = payload.rooms,
			},
			true

	case .ServerEditRoom:
		payload: common.ServerRoomMutationPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil {
			ClientServerTransport_runtimeProtocolError(transport, "invalid room edit payload")
			return ClientServerTransport_makeRuntimeEvent(
					transport,
					.ProtocolError,
					transport.lastError,
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .RoomEdited,
				serverID = transport.serverID,
				roomID = payload.roomId,
				room = payload.room,
			},
			true

	case .ServerCreateRoom:
		payload: common.ServerRoomMutationPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil {
			delete(payload.room.name)
			delete(payload.room.description)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid room create payload",
				),
				true
		}
		// The event owns the room's strings until State takes them.
		return ClientTransportRuntimeEvent {
				kind = .RoomCreated,
				serverID = transport.serverID,
				roomID = payload.room.id,
				room = payload.room,
				isMember = payload.isMember,
			},
			true

	case .ServerDeleteRoom:
		payload: common.ServerRoomMutationPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil {
			ClientServerTransport_runtimeProtocolError(transport, "invalid room delete payload")
			return ClientServerTransport_makeRuntimeEvent(
					transport,
					.ProtocolError,
					transport.lastError,
				),
				true
		}
		defer delete(payload.room.name)
		defer delete(payload.room.description)
		return ClientTransportRuntimeEvent {
				kind = .RoomDeleted,
				serverID = transport.serverID,
				roomID = payload.roomId,
			},
			true

	// A payload that fails to decode may still hold partial allocations, so each failure
	// path below frees what was decoded before reporting it.
	case .ServerDirectMessage:
		payload: common.ServerDirectMessagePayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil {
			common.ServerDirectMessagePayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid direct message payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .DirectMessageReceived,
				serverID = transport.serverID,
				directMessage = common.StoredDirectMessage {
					id = payload.id,
					senderId = payload.senderId,
					senderNickname = payload.senderNickname,
					recipientId = payload.recipientId,
					recipientNickname = payload.recipientNickname,
					timestamp = payload.timestamp,
					content = payload.content,
					clientMessageId = payload.clientMessageId,
					signature = payload.signature,
					attachments = payload.attachments,
					signer = payload.signer,
				},
			},
			true

	// Protocol 17: an encrypted direct message, the same event with the envelope and no
	// content. State opens it (direct_messages_e2ee.odin).
	case .ServerSealedDirectMessage:
		payload: common.ServerSealedDirectMessagePayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil || len(payload.envelope) == 0 {
			common.ServerSealedDirectMessagePayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid encrypted direct message payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .DirectMessageReceived,
				serverID = transport.serverID,
				directMessage = common.StoredDirectMessage {
					id = payload.id,
					senderId = payload.senderId,
					senderNickname = payload.senderNickname,
					recipientId = payload.recipientId,
					recipientNickname = payload.recipientNickname,
					timestamp = payload.timestamp,
					clientMessageId = payload.clientMessageId,
					envelope = payload.envelope,
					attachments = payload.attachments,
					signer = payload.signer,
					ownWrap = payload.ownWrap,
				},
				change = payload.change,
			},
			true

	case .ServerDirectHistory:
		payload: common.ServerDirectHistoryPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil {
			StoredDirectMessages_deinit(&payload.messages)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid direct history payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .DirectHistoryReceived,
				serverID = transport.serverID,
				peerUserID = payload.peerUserId,
				directMessages = payload.messages,
				hasOlder = payload.hasOlder,
			},
			true

	case .ServerUserList:
		payload: common.ServerUserListPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil {
			UserSummaries_deinit(&payload.users)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid user list payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .UserListReceived,
				serverID = transport.serverID,
				users = payload.users,
			},
			true

	case .ServerDirectConversations:
		payload: common.ServerDirectConversationsPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil {
			DirectConversationSummaries_deinit(&payload.conversations)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid direct conversation list payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .DirectConversationsReceived,
				serverID = transport.serverID,
				conversations = payload.conversations,
			},
			true

	case .ServerUserPresence:
		payload: common.ServerUserPresencePayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil {
			delete(payload.nickname)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid user presence payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .UserPresenceChanged,
				serverID = transport.serverID,
				user = common.UserSummary {
					id = payload.userId,
					nickname = payload.nickname,
					isOnline = payload.isOnline,
				},
			},
			true

	case .ServerReadMarker:
		payload: common.ServerReadMarkerPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil ||
		   (payload.kind != .Room && payload.kind != .Direct) {
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid read marker payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .ReadMarkerReceived,
				serverID = transport.serverID,
				readMarker = payload,
			},
			true

	case .ServerVoiceParticipants:
		payload: common.ServerVoiceParticipantsPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil || payload.roomId <= 0 {
			common.ServerVoiceParticipantsPayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid voice participants payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .VoiceParticipants,
				serverID = transport.serverID,
				roomID = payload.roomId,
				voiceParticipants = payload.participants,
				voiceRecipientJoined = payload.recipientJoined,
			},
			true

	case .ServerVoiceJoinRejected:
		payload: common.ServerVoiceJoinRejectedPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil {
			common.ServerVoiceJoinRejectedPayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid voice join rejection payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .VoiceJoinRejected,
				serverID = transport.serverID,
				roomID = payload.roomId,
				message = payload.reason,
			},
			true

	case .ServerVoiceLeft:
		payload: common.ServerVoiceLeftPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil {
			common.ServerVoiceLeftPayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid voice left payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .VoiceLeft,
				serverID = transport.serverID,
				roomID = payload.roomId,
				message = payload.reason,
			},
			true

	case .ServerUserUpdated:
		payload: common.ServerUserUpdatedPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil || payload.user.id <= 0 {
			common.ServerUserUpdatedPayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid user update payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .UserUpdated,
				serverID = transport.serverID,
				user = payload.user,
			},
			true

	case .ServerAccountUpdated:
		payload: common.ServerAccountUpdatedPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil {
			common.ServerAccountUpdatedPayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid account update payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .AccountUpdated,
				serverID = transport.serverID,
				userID = transport.authenticatedUserID,
				isAdmin = payload.isAdmin,
				nickname = payload.nickname,
				nicknameLocked = payload.nicknameLocked,
				permissions = payload.permissions & common.SERVER_PERMISSIONS_ALL,
				isRestricted = payload.isRestricted,
			},
			true

	case .ServerAdminActionResult:
		payload: common.ServerAdminActionResultPayload
		// blobId (protocol 28) is a fixed-size byte field: decode it through the heap.
		if cbor.unmarshal(innerPacket.payload, &payload, temp_allocator = context.allocator) !=
			   nil ||
		   int(payload.action) > int(max(common.AdminAction)) {
			common.ServerAdminActionResultPayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid admin result payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .AdminActionResult,
				serverID = transport.serverID,
				adminAction = payload.action,
				peerUserID = payload.userId,
				message = payload.message,
				roleID = payload.roleId,
				inviteID = payload.inviteId,
				requestID = payload.requestId,
				blobID = payload.blobId,
				failedRoomIDs = payload.failedRoomIds,
				roomID = payload.roomId,
			},
			true

	case .ServerAdminModerationLog, .ServerAdminBans:
		// Protocol 47 (moderation.odin).
		return ClientServerTransport_translateModerationPacket(transport, innerPacket)
	case .ServerAdminNewAccounts, .ServerAdminReplacedAccount:
		return ClientServerTransport_translateReplacedAccountPacket(transport, innerPacket)
	case .ServerAttachmentRemoved, .ServerAdminAttachmentUsage, .ServerAdminAttachmentRemovals:
		return ClientServerTransport_translateAttachmentModerationPacket(transport, innerPacket)

	case .ServerAdminRoomLogStatus:
		return ClientServerTransport_translateRoomLogStatusPacket(transport, innerPacket)

	case .ServerRoomMessageEdited,
	     .ServerDirectMessageEdited,
	     .ServerRoomMessageDeleted,
	     .ServerDirectMessageDeleted,
	     .ServerMessageEdits:
		return ClientServerTransport_translateMessageEditPacket(transport, innerPacket)

	case .ServerSyncedMessages, .ServerChangedDirects:
		return ClientServerTransport_translateMessageSyncPacket(transport, innerPacket)

	case .ServerMessageReportResult, .ServerMessageReports, .ServerMessageReportChanged:
		return ClientServerTransport_translateMessageReportPacket(transport, innerPacket)

	case .ServerRoleList:
		payload: common.ServerRoleListPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil {
			common.ServerRoleListPayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid role list payload",
				),
				true
		}
		for &role in payload.roles {
			role.permissions &= common.SERVER_PERMISSIONS_ALL
		}
		return ClientTransportRuntimeEvent {
				kind = .RoleListReceived,
				serverID = transport.serverID,
				roles = payload.roles,
			},
			true

	case .ServerRoleUpdated:
		payload: common.ServerRoleUpdatedPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil || payload.role.id <= 0 {
			common.ServerRoleUpdatedPayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid role update payload",
				),
				true
		}
		payload.role.permissions &= common.SERVER_PERMISSIONS_ALL
		return ClientTransportRuntimeEvent {
				kind = .RoleUpdated,
				serverID = transport.serverID,
				role = payload.role,
			},
			true

	case .ServerAdminRoomPermissions:
		payload: common.ServerAdminRoomPermissionsPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil || payload.roomId <= 0 {
			common.ServerAdminRoomPermissionsPayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid room permissions payload",
				),
				true
		}
		payload.everyone &= common.ROOM_PERMISSIONS_ALL
		payload.myPermissions &= common.ROOM_PERMISSIONS_ALL
		for &grant in payload.roles {
			grant.permissions &= common.ROOM_PERMISSIONS_ALL
		}
		return ClientTransportRuntimeEvent {
				kind = .RoomPermissionsReceived,
				serverID = transport.serverID,
				roomID = payload.roomId,
				roomPermissions = payload,
			},
			true

	case .ServerRoleDeleted:
		payload: common.ServerRoleDeletedPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil || payload.roleId <= 0 {
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid role delete payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .RoleDeleted,
				serverID = transport.serverID,
				roleID = payload.roleId,
			},
			true

	case .ServerAdminRoomChanged:
		payload: common.ServerAdminRoomChangedPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil ||
		   payload.roomId <= 0 ||
		   payload.change < min(common.AdminRoomChange) ||
		   payload.change > max(common.AdminRoomChange) {
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid admin room change payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .AdminRoomChanged,
				serverID = transport.serverID,
				roomID = payload.roomId,
				adminRoomChange = payload.change,
			},
			true

	case .ServerRegistrationMode,
	     .ServerInviteCreated,
	     .ServerInviteList,
	     .ServerRegistrationRequests,
	     .ServerRegistrationRequestUpdated:
		return ClientServerTransport_translateRegistrationPacket(transport, innerPacket)

	case .ServerUserKeys:
		payload: common.ServerUserKeysPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil {
			common.ServerUserKeysPayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid user keys payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .UserKeysReceived,
				serverID = transport.serverID,
				userKeys = payload.keys,
				userDeviceLists = payload.deviceLists,
				missingUserIDs = payload.missingUserIds,
				outdatedUserIDs = payload.outdatedUserIds,
			},
			true

	case .ServerUserKeyDigests:
		payload: common.ServerUserKeyDigestsPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil {
			common.ServerUserKeyDigestsPayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid user key digests payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .UserKeyDigestsReceived,
				serverID = transport.serverID,
				userKeyDigests = payload.digests,
				missingUserIDs = payload.missingUserIds,
				outdatedUserIDs = payload.outdatedUserIds,
			},
			true

	case .ServerUserKeyChanged:
		payload: common.ServerUserKeyChangedPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil || payload.bundle.userId <= 0 {
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid user key change payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .UserKeyChanged,
				serverID = transport.serverID,
				userKey = payload.bundle,
			},
			true

	case .ServerDeviceLists:
		payload: common.ServerDeviceListsPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil {
			common.ServerDeviceListsPayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid device lists payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .DeviceListsReceived,
				serverID = transport.serverID,
				peerUserID = payload.userId,
				deviceListsResult = payload.result,
				deviceLists = payload.lists,
			},
			true

	case .ServerUserDevicesChanged:
		payload: common.ServerUserDevicesChangedPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil || payload.userId <= 0 {
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid device change payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .UserDevicesChanged,
				serverID = transport.serverID,
				peerUserID = payload.userId,
			},
			true

	case .ServerAccountDevices:
		payload: common.ServerAccountDevicesPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil {
			common.ServerAccountDevicesPayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid account devices payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .AccountDevicesReceived,
				serverID = transport.serverID,
				accountDevices = payload.devices,
			},
			true

	case .ServerOwnDeviceMessages:
		payload: common.ServerOwnDeviceMessagesPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil {
			common.ServerOwnDeviceMessagesPayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid messages between devices payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .OwnMessagesReceived,
				serverID = transport.serverID,
				ownMessages = payload,
			},
			true

	case .ServerOwnDeviceMessageResult:
		payload: common.ServerOwnDeviceMessageResultPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil {
			common.ServerOwnDeviceMessageResultPayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid answer to a message between devices",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .OwnMessageAnswered,
				serverID = transport.serverID,
				ownMessageAnswer = payload,
			},
			true

	case .ServerRemoveAddedByLostResult:
		payload: common.ServerRemoveAddedByLostResultPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil {
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid answer to a request about a lost computer",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .AddedByLostAnswered,
				serverID = transport.serverID,
				roomID = payload.roomId,
				peerUserID = payload.userId,
				addedByLostResult = payload.result,
			},
			true

	case .ServerDeviceRefused:
		// This device was just removed from the account, and the server is about to disconnect.
		payload: common.ServerDeviceRefusedPayload
		if cbor.unmarshal(innerPacket.payload, &payload) != nil {
			common.ServerDeviceRefusedPayload_deinit(&payload)
			payload.refusal = .Removed
		}
		return ClientServerTransport_deviceRefused(transport, time.tick_now(), payload)

	case .ServerSessionEnded:
		payload: common.ServerSessionEndedPayload
		decodeOK := cbor.unmarshal(innerPacket.payload, &payload) == nil
		defer common.ServerSessionEndedPayload_deinit(&payload)
		// Even a payload that does not decode means the server is about to drop the session;
		// it is treated as a kick, so the client still waits for the user.
		kind := decodeOK ? payload.kind : .Kicked
		if kind != .Kicked && kind != .Banned {
			kind = .Kicked
		}
		return ClientServerTransport_sessionEnded(transport, time.tick_now(), kind, payload.reason)

	case .ServerProtocolError:
		return ClientServerTransport_protocolErrorEvent(transport, innerPacket.payload), true

	case:
		ClientServerTransport_runtimeProtocolError(
			transport,
			fmt.tprintf("unexpected runtime message type: %v", innerPacket.messageType),
		)
		return ClientServerTransport_makeRuntimeEvent(
				transport,
				.ProtocolError,
				transport.lastError,
			),
			true
	}
	return {}, false
}

ClientServerTransport_handleRuntimePacketBytes :: proc(
	transport: ^ClientServerTransport,
	packetBytes: []u8,
) -> (
	ClientTransportRuntimeEvent,
	bool,
) {
	outerPacket: common.Packet
	if cbor.unmarshal(packetBytes, &outerPacket) != nil {
		delete(outerPacket.payload)
		ClientServerTransport_fail(transport, "invalid outer packet")
		return ClientServerTransport_makeRuntimeEvent(
				transport,
				.ProtocolError,
				transport.lastError,
			),
			true
	}
	defer delete(outerPacket.payload)

	#partial switch outerPacket.messageType {
	case .EncryptedPacket:
		if !common.TransportState_canEncrypt(&transport.transport) {
			ClientServerTransport_fail(transport, "encrypted packet received before auth success")
			return ClientServerTransport_makeRuntimeEvent(
					transport,
					.ProtocolError,
					transport.lastError,
				),
				true
		}

		innerPacket, openOK := common.openPacketForSession(&transport.transport, outerPacket)
		if !openOK {
			ClientServerTransport_fail(transport, "failed to open encrypted packet")
			return ClientServerTransport_makeRuntimeEvent(
					transport,
					.ProtocolError,
					transport.lastError,
				),
				true
		}
		// The decrypted payload is wiped once it is translated (#189).
		defer common.wipeAndDeleteBytes(&innerPacket.payload)

		return ClientServerTransport_translateRuntimeOpenedPacket(transport, innerPacket)

	case:
		// Everything the server says to a session with keys is sealed, an error too (protocol
		// 46, #290): an unencrypted one is not the server's, and its text is not shown.
		ClientServerTransport_fail(
			transport,
			fmt.tprintf("unexpected runtime outer message type: %v", outerPacket.messageType),
		)
		return ClientServerTransport_makeRuntimeEvent(
				transport,
				.ProtocolError,
				transport.lastError,
			),
			true
	}
	return {}, false
}

// Services the transport once without blocking: advances the connect state machine and, once
// established, returns at most one decoded runtime event. Called by the network worker.
ClientServerTransport_serviceRuntime :: proc(
	transport: ^ClientServerTransport,
) -> (
	ClientTransportRuntimeEvent,
	bool,
) {
	return ClientServerTransport_serviceConnection(transport, time.tick_now())
}

// Reads ENet events from the established session until one decodes into a runtime event or
// none are left. Voice datagrams are handled in place (they go straight to the voice engine and
// never become events), so a stream of them cannot hold up the control packets behind it; at
// most CLIENT_VOICE_DATAGRAMS_PER_SERVICE are handled per call so the worker still gets round
// to the other servers.
ClientServerTransport_serviceEstablishedSession :: proc(
	transport: ^ClientServerTransport,
	now: time.Tick,
) -> (
	ClientTransportRuntimeEvent,
	bool,
) {
	for _ in 0 ..< CLIENT_VOICE_DATAGRAMS_PER_SERVICE + CLIENT_VIDEO_DATAGRAMS_PER_SERVICE {
		event: ENet.Event
		eventResult := ENet.host_service(transport.enetHost, &event, 0)
		if eventResult < 0 {
			return ClientServerTransport_lostConnection(transport, now, "network error")
		}
		if eventResult == 0 {
			return {}, false
		}

		switch event.type {
		case .RECEIVE:
			ClientNetStats_countReceived(&transport.netStats, &event)
			switch clientReceiveChannel(event.channelID) {
			case .Voice:
				ClientServerTransport_receiveVoiceDatagram(
					transport,
					event.packet.data[:event.packet.dataLength],
				)
				ENet.packet_destroy(event.packet)
				continue
			case .Video:
				ClientServerTransport_receiveVideoDatagram(
					transport,
					event.packet.data[:event.packet.dataLength],
				)
				ENet.packet_destroy(event.packet)
				continue
			case .File:
				ok := ClientServerTransport_receiveFilePacket(
					transport,
					event.packet.data[:event.packet.dataLength],
				)
				ENet.packet_destroy(event.packet)
				if !ok {
					return ClientServerTransport_lostConnection(
						transport,
						now,
						"invalid attachment packet",
					)
				}
				continue
			case .Other:
				transport.voiceStats.receiveDropped[.WrongChannel] += 1
				ENet.packet_destroy(event.packet)
				continue
			case .Control:
			}
			packetBytes := ClientServerTransport_copyENetPacket(event.packet)
			runtimeEvent, hasEvent := ClientServerTransport_handleRuntimePacketBytes(
				transport,
				packetBytes,
			)
			delete(packetBytes)
			if hasEvent {
				return runtimeEvent, true
			}
			// Attachment answers go to the transfer worker and make no event: keep reading.
			if !ClientServerTransport_isConnected(transport) {
				return {}, false
			}
			continue

		case .DISCONNECT:
			return ClientServerTransport_lostConnection(
				transport,
				now,
				"the server closed the connection",
			)

		case .CONNECT, .NONE:
			return {}, false
		}
	}
	return {}, false
}

ClientReceiveChannel :: enum u8 {
	Control,
	Voice,
	Video,
	File,
	Other,
}

clientReceiveChannel :: proc(channelID: u8) -> ClientReceiveChannel {
	switch channelID {
	case STARTUP_AUTH_CHANNEL_CHAT:
		return .Control
	case STARTUP_AUTH_CHANNEL_VOICE:
		return .Voice
	case STARTUP_AUTH_CHANNEL_VIDEO:
		return .Video
	case STARTUP_AUTH_CHANNEL_FILE:
		return .File
	}
	return .Other
}

// Reports whether a packet received during the handshake may be handled as a control packet.
// Everything else is counted and dropped: there are no voice keys before the session is
// established, and a datagram ENet does not authenticate must never be able to end the
// session by failing to parse.
ClientServerTransport_acceptReceiveChannel :: proc(
	transport: ^ClientServerTransport,
	channelID: u8,
) -> bool {
	switch clientReceiveChannel(channelID) {
	case .Control:
		return true
	case .Voice, .File:
		transport.voiceStats.receiveDropped[.BeforeSession] += 1
	case .Video:
		transport.videoStats.receiveDropped[.BeforeSession] += 1
	case .Other:
		transport.voiceStats.receiveDropped[.WrongChannel] += 1
	}
	return false
}

// Copies an ENet packet's bytes and destroys the packet.
ClientServerTransport_copyENetPacket :: proc(packet: ^ENet.Packet) -> []u8 {
	packetBytes := make([]u8, packet.dataLength)
	copy(packetBytes, packet.data[:packet.dataLength])
	ENet.packet_destroy(packet)
	return packetBytes
}
