package common

import "core:strings"
import "core:unicode/utf8"

// The common protocol that both the server and client will use to communicate.
// This includes things like message formats, enums, and transport handshake data.
// It must remain shared between the client and server.

ProtocolVersion :: u32
protocolVersion: ProtocolVersion = 62
GENERAL_ROOM_ID :: int(1)
// Largest room or direct message the server accepts, in bytes of UTF-8 content.
CHAT_MESSAGE_MAX_BYTES :: 4000
// Largest page a room or direct history request may ask for; limit must be 1..this.
HISTORY_PAGE_MAX_MESSAGES :: 50
// Most conversations ServerDirectConversations lists, newest first.
DIRECT_CONVERSATIONS_MAX :: 100
// Room names are 1..ROOM_NAME_MAX_BYTES bytes and descriptions at most
// ROOM_DESCRIPTION_MAX_BYTES; the server refuses anything else with "Invalid room metadata".
ROOM_NAME_MAX_BYTES :: 64
ROOM_DESCRIPTION_MAX_BYTES :: 256
// Unread counts are capped: a room or conversation with this many unread messages or more may
// report exactly this many, and clients show it as "99+". It keeps the list queries cheap.
UNREAD_COUNT_CAP :: 100
// The largest packet the server reads from a peer that has not authenticated yet (no session
// keys: ClientHello and ClientAuthRequest), in bytes as ENet delivers it. The router drops the
// peer for anything larger before decoding it. A ClientHello is about 1.3 KB.
PRE_AUTH_PACKET_MAX_BYTES :: 4096
// ServerAuthFailure's sentence for a ClientHello past its network address's handshake limit
// (#258, server/router_registration_limits.odin), followed by a disconnect. Clients treat it
// like any failure they do not know: they retry on their own with their usual back-off.
HANDSHAKE_ADDRESS_RATE_MESSAGE :: "Too many connections from your network; try again later"
// The last words to a connection that did not sign in in time (#419), readable when it has no keys.
// HayChat's client never waits that long (HANDSHAKE_TIMEOUT in client/connection.odin).
SIGN_IN_TIMED_OUT_MESSAGE :: "Sign-in took too long"
// ServerAuthFailure's sentence when the server's database refused the statement that looks the
// account up (its own error is in the server's log). Clients do not retry it on their own.
ACCOUNT_CHECK_FAILED_MESSAGE ::
	"The server could not check your account because of an error in its database; " +
	"its operator has to look into it"
// Display names (ClientIdentityPayload.nickname, ClientAdminRenameUser.nickname) have at least 2
// characters, as many Chinese, Japanese and Korean names do, which the database checks, and at most
// 32 bytes;
// nicknameIsValid is the whole rule. No character is shorter than a byte.
NICKNAME_MIN_CHARACTERS :: 2
NICKNAME_MIN_BYTES :: NICKNAME_MIN_CHARACTERS
NICKNAME_MAX_BYTES :: 32
// Kick and ban reasons (protocol 14) are at most this many bytes; users.ban_reason is
// VARCHAR(256).
ADMIN_REASON_MAX_BYTES :: 256

// Packet is the logical application packet format.
// Packets of the handshake are encoded directly as Packet values: ClientHello, ServerHello,
// ClientAuthRequest and a refusal before the session has keys.
// From the answer to ClientAuthRequest on (protocol 46, #290), packets are encoded as Packet
// values, encrypted, and carried inside EncryptedPacket. Zeros may follow such a Packet before it
// is encrypted (protocol 56, sealPacketForSession); anything else there is refused.
Packet :: struct {
	messageType: MessageType,
	payload:     []u8,
}

EncryptedPacket :: struct {
	sessionID:  SessionID,
	sequence:   u64,
	nonce:      TransportNonce,
	tag:        TransportTag,
	ciphertext: []u8,
}

// The handshake (handshake.odin has what is signed and how the keys are made). ClientHello says
// nothing about who connects: both keys are new for every attempt, clientKemPublicKey an ML-KEM-768
// encapsulation key (protocol 38, #245) to which the server encapsulates serverKemCiphertext.
// Everything that names or describes the person is in ClientIdentityPayload, sealed, since
// protocol 56 (#290). A hello is at most PRE_AUTH_PACKET_MAX_BYTES as a packet, and version keeps
// its name and type for ever: a server of any version reads it before the rest.
ClientHello :: struct {
	version:                  ProtocolVersion,
	clientEphemeralPublicKey: KeyExchangePublicKeyBytes,
	clientKemPublicKey:       TransportKemPublicKeyBytes,
}

ServerHello :: struct {
	version:                  ProtocolVersion,
	sessionID:                SessionID,
	serverIdentityPublicKey:  IdentityPublicKeyBytes,
	serverEphemeralPublicKey: KeyExchangePublicKeyBytes,
	serverKemCiphertext:      TransportKemCiphertextBytes,
	signature:                SignatureBytes,
}

// Who signs in, inside ClientAuthRequest: signed by the device and sealed, never sent as it is.
// clientDeviceKey (protocol 50, #86) is the key of the device, which signs; the account is in
// claims (device_protocol.odin). nickname is owned once decoded.
ClientIdentityPayload :: struct {
	nickname:        string,
	clientDeviceKey: DevicePublicKeyBytes,
	claims:          ClientSignInClaims,
}

// ClientRegister (wire value 14; protocol 25, #43 G1, plan D12-D14) is encrypted: a session
// may send it only after ServerRegistrationRequired activated the transport. inviteCode is the
// code as the user typed it (at most INVITE_CODE_TEXT_MAX_BYTES; spaces and dashes are
// ignored, see parseInviteCode; empty only on an Open server, which then creates a plain
// account), and reason the applicant's 0..REGISTRATION_REASON_MAX_CHARS characters, required
// (1..) when the code needs approval. The account's name is the one the session signed in with
// (ClientIdentityPayload). Both strings are owned once decoded (ClientRegisterRequest_deinit).
ClientRegisterRequest :: struct {
	inviteCode: string,
	reason:     string,
}

ClientRegisterRequest_deinit :: proc(request: ^ClientRegisterRequest) {
	wipeAndDeleteString(&request.inviteCode)
	wipeAndDeleteString(&request.reason)
}

// ServerRegisterResponse (wire value 15; protocol 25) answers one ClientRegister, encrypted.
// Created: the account exists and the session is authenticated from now on, with auth carrying
// what ServerAuthSuccess would have (no second handshake). Pending: a sign-up request waits
// for an approver; the session stays registering and is completed live when it is approved
// (another ServerRegisterResponse, Created) or answered Declined. Refused: message says why
// (an invalid code is always INVITE_CODE_INVALID_MESSAGE); the session stays registering until
// it runs out of attempts or time. Declined: an approver declined the request, message holds
// the reason. message and auth's strings are owned once decoded.
ServerRegisterResponsePayload :: struct {
	status:  RegisterStatus,
	message: string,
	auth:    ServerAuthSuccessPayload,
}

ServerRegisterResponsePayload_deinit :: proc(payload: ^ServerRegisterResponsePayload) {
	delete(payload.message)
	payload.message = ""
	ServerAuthSuccessPayload_deinit(&payload.auth)
}

// The client's ClientIdentityPayload with its signature, sealed for this server and this hello
// (answerServerHello), always the same size.
ClientAuthRequestPayload :: struct {
	sealedIdentity: SealedClientIdentityBytes,
}

// isAdmin (protocol 8) tells the client whether the account holds the server's admin role at
// the moment it signed in, so it can offer room management. It is a hint for the UI only: the
// server checks the role again on every admin request. A role changed while the account is
// connected, by an admin's client (protocol 14) or in the database (#75), arrives as
// ServerAccountUpdated.
//
// nickname and nicknameLocked (protocol 14): the account's name on this server, and whether an
// admin set it. While it is locked, a sign-in keeps the account's name whatever the client
// asked for, so nickname can differ from the one the client sent. message and nickname are
// owned once decoded.
//
// permissions (protocol 23, #95) is the account's effective server permissions: the union of
// its roles' permissions, or every permission for an admin. Like isAdmin it only decides which
// controls a client offers; the server checks the permission again in every statement.
//
// registrationMode and isRestricted (protocol 25, #43): the server's registration mode, which
// ServerRegistrationMode keeps current, and whether the account is restricted (plan D11, D17).
//
// attachments (protocol 27, attachments plan D18): the server's attachment limits and this
// account's stored bytes, so a client refuses a file early and hides the attach control when
// uploads are off. The server checks every limit again at upload.
ServerAuthSuccessPayload :: struct {
	userId:           int,
	message:          string,
	isAdmin:          bool,
	nickname:         string,
	nicknameLocked:   bool,
	permissions:      ServerPermissions,
	registrationMode: RegistrationMode,
	isRestricted:     bool,
	attachments:      AttachmentLimits,
	// Protocol 36 (video design 2.3, V4, V12): the server's video settings, which
	// ServerVideoSettings keeps current: the stored ones (server_settings, migration 20), or
	// VIDEO_SETTINGS_DEFAULT before the server has loaded them.
	video:            VideoSettings,
	// Protocol 41 (#231): what the video relay accepts from this session.
	videoSession:     VideoSessionLimits,
	// Protocol 50 (#86, device_protocol.odin): the device that signed in. Owned once decoded.
	device:           SignInDevice,
	// Protocol 53 (#85, message_sync.odin): the history that the server's change numbers and
	// envelope IDs belong to.
	historyId:        HistoryID,
}

ServerAuthFailurePayload :: struct {
	message: string,
}

// Every message kind, client and server. The values number themselves, so a member is never
// removed or moved: that would renumber every member after it. A new one goes at the end of
// the enum and is pinned in protocol_test.odin.
//
// Most of the early members were never sent. They are retired placeholders (#33): they keep
// their wire values and mean nothing. messageTypeIsRetired lists them all, the server answers
// one with "Unsupported message type" (a session that is still registering ends), and a client
// treats one as an unexpected message. Each group names the members that do its job today.
MessageType :: enum {
	None = 0, // Placeholder for uninitialized message type, should not be used in actual messages

	// Connection management (#106). ENet keeps the connection alive and measures latency
	// (peer.roundTripTime), so nothing answers a Ping: the server accepts a sealed Ping from a
	// registering or an authenticated session as a keepalive with any payload and sends
	// nothing back. Pong is retired.
	Ping = 10,
	Pong,

	// Authentication & Session Management
	ClientHello, // Starts the transport handshake: the version and ephemeral keys, no identity
	ServerHello, // Returns the server identity, ephemeral key, session ID, and proof
	ClientRegister, // ClientRegisterRequest: sign up, sealed (protocol 25)
	ServerRegisterResponse, // ServerRegisterResponsePayload: the answer to a ClientRegister
	ServerAuthChallenge, // Retired in protocol 56: ServerHello's own values are the challenge
	ClientAuthRequest, // Who signs in, signed by the device and sealed (protocol 56)
	ServerAuthSuccess, // Authentication succeeded; sealed, the session's first (protocol 46)
	ServerAuthFailure, // Authentication failed; sealed once the session has keys (protocol 46)
	EncryptedPacket, // Outer envelope of every packet once the session has keys

	// User management: all retired. An account's name comes from its sign-in or from
	// ClientAdminRenameUser, and travels in ServerUserList and ServerUserUpdated. Roles and
	// server permissions (protocol 23) are ClientAdminListRoles ... ServerRoleDeleted.
	ClientChangeNickname,
	ServerNicknameChange,
	ClientGetNickname,
	ClientGetRoles,
	ServerUserRoles,
	ClientGetPermissions,
	ServerUserPermissions,
	ClientAddRole,
	ServerAddedRole,
	ClientRemoveRole,
	ServerRemovedRole,
	ClientSetPermissions,
	ServerSetPermissions,

	// Room management. Joining and leaving a room means its membership: ClientAddRoomMember,
	// ClientRemoveRoomMember and ClientLeaveRoom, reported by ServerRoomMembershipChanged.
	ClientRequestJoinRoom, // Retired
	ServerRoomJoin, // Retired
	ClientLeaveRoom, // ClientLeaveRoomPayload: leave a non-public room (protocol 15)
	ServerRoomLeave, // Retired
	// Retired: ClientCreateRoom, ClientDeleteRoom and their Server counterparts below create
	// and delete rooms, and RoomSummary carries a room's details.
	ClientRequestCreateRoom,
	ServerRoomCreate,
	ClientRequestDeleteRoom,
	ServerRoomDelete,
	ClientGetRoomDetails,
	ServerRoomDetails,
	ClientListRooms, // ClientListRoomsPayload: the rooms this account is a member of
	ServerListRooms, // ServerListRoomsPayload: the answer, also sent when they change
	ClientFetchRoomHistory, // Request a cursor-paginated page of persisted room messages
	ServerRoomHistory, // Response containing a cursor-paginated page of persisted room messages
	// Retired: ClientAdminSetRoomPermissions, ClientAdminFetchRoomPermissions and
	// ServerAdminRoomPermissions (protocol 24).
	ClientChangeRoomPermissions,
	ServerRoomPermissions,
	ServerRoomPermissionsChange,
	ClientCreateRoom, // ClientCreateRoomPayload: needs ManageRooms
	ServerCreateRoom, // ServerRoomMutationPayload: the created room
	ClientDeleteRoom, // ClientDeleteRoomPayload: needs ManageRooms
	ServerDeleteRoom, // ServerRoomMutationPayload: a room was deleted
	ClientEditRoom, // ClientEditRoomPayload: needs ManageRooms, or EditRoom in the room
	ServerEditRoom, // ServerRoomMutationPayload: a room's new details
	ClientAddRoomMember, // ClientRoomMembershipPayload: add an account to a room
	ClientRemoveRoomMember, // ClientRoomMembershipPayload: remove an account from a room
	ServerRoomMemberAdded, // ServerRoomMutationPayload: answer to ClientAddRoomMember
	ServerRoomMemberRemoved, // ServerRoomMutationPayload: answer to ClientRemoveRoomMember
	ServerRoomMembershipChanged, // Somebody's membership of a room changed (userId says whose)

	// Messaging
	ClientChatMessage, // Chat message sent from client to server
	ServerChatMessage, // Chat message broadcasted from server to clients
	// Retired: voice frames are binary datagrams on ENet channel 2 (voice_wire.odin) and video
	// fragments on channel 3 (video_wire.odin). Neither has a MessageType.
	ClientVoiceData,
	ServerVoiceData,
	ClientVideoData,
	ServerVideoData,
	ClientDirectMessage, // ClientDirectMessagePayload: send a direct message to one account
	ServerDirectMessage, // ServerDirectMessagePayload: a stored direct message, to both users
	ServerNotification, // Retired: every event has a message of its own

	// Forum management: all retired, there are no forum rooms (RoomType.Forum is refused).
	ClientCreateForumPost,
	ServerForumPostCreated,
	ClientCreateForumComment,
	ServerForumCommentCreated,
	ClientListForumPosts,
	ServerForumPostsList,
	ClientListForumComments,
	ServerForumCommentsList,
	ClientDeleteForumPost,
	ServerForumPostDeleted,
	ClientDeleteForumComment,
	ServerForumCommentDeleted,
	ClientEditForumPost,
	ServerForumPostEdited,
	ClientEditForumComment,
	ServerForumCommentEdited,
	ClientUpvoteForumPost,
	ServerForumPostUpvoted,
	ClientDownvoteForumPost,
	ServerForumPostDownvoted,
	ClientUpvoteForumComment,
	ServerForumCommentUpvoted,
	ClientDownvoteForumComment,
	ServerForumCommentDownvoted,
	ClientChangeForumPostPermissions,
	ServerForumPostPermissionsChange,
	ClientChangeForumCommentPermissions,
	ServerForumCommentPermissionsChange,
	ClientListForumPostPermissions,
	ClientListForumCommentPermissions,
	ClientListUserPermissions,
	ClientModerateForumPost,
	ClientModerateForumComment,

	// Admin management & control. Only the user list is live; the server has no status, event
	// or restart message.
	ClientServerStatus, // Retired
	ServerServerStatus, // Retired
	ClientUserList, // ClientListUsersPayload: request every account on the server
	ServerUserList, // ServerUserListPayload: every account with its online flag
	// Retired: ClientAdminKickUser and ClientAdminBanUser (protocol 14, which also unbans) are
	// answered by ServerAdminActionResult.
	ClientEvents,
	ServerEvents,
	ClientKickUser,
	ServerKickUser,
	ClientBanUser,
	ServerBanUser,
	ClientUnbanUser,
	ServerUnbanUser,
	ClientRestartServer,
	ServerRestartServer,
	ClientShutdownServer,
	ServerShutdownServer,

	// File management. Retired: the file storage endpoint was removed (#31), and attachments
	// (protocol 26) use ClientAttachmentUploadBegin ... ServerAttachmentRefused.
	ClientStoreFile,
	ServerStoreFileResponse,
	ServerProtocolError, // ProtocolErrorResponse: a request was refused or not understood
	// Retired: file management goes on.
	ClientUploadFile,
	ServerUploadFileResponse,
	ClientDownloadFile,
	ServerDownloadFileResponse,
	ClientDeleteFile,
	ServerDeleteFileResponse,

	// Server status notifications and typed errors: all retired. A stopping server just
	// disconnects, ServerSessionEnded says why one session ends, and ServerProtocolError
	// carries every refusal that has no answer of its own.
	ServerRestart,
	ServerShutdown,
	ServerError,
	ServerDenied,
	ServerInternalError,
	ServerValidationError,
	ServerAuthenticationError,

	// Direct messages (protocol 7). Appended after every older member so no existing wire
	// value moves; ClientDirectMessage, ServerDirectMessage, ClientUserList and ServerUserList
	// above complete the set.
	ClientFetchDirectHistory, // ClientFetchDirectHistoryPayload: page of a conversation
	ServerDirectHistory, // ServerDirectHistoryPayload: response to ClientFetchDirectHistory
	ClientListDirectConversations, // ClientListDirectConversationsPayload: recent conversations
	ServerDirectConversations, // ServerDirectConversationsPayload: latest message per peer
	ServerUserPresence, // ServerUserPresencePayload: a user came online or went offline

	// Voice control (protocol 10), CBOR on the reliable control channel. The frames themselves
	// are binary datagrams on ENet channel 2 (common/voice_wire.odin).
	ClientJoinVoice, // ClientJoinVoicePayload: join one room's voice session
	ClientLeaveVoice, // ClientLeaveVoicePayload: leave the current voice session
	ClientVoiceState, // ClientVoiceStatePayload: mute or deafen changed while joined
	ServerVoiceParticipants, // ServerVoiceParticipantsPayload: a room's full participant set
	ServerVoiceJoinRejected, // ServerVoiceJoinRejectedPayload: a ClientJoinVoice was refused
	ServerVoiceLeft, // ServerVoiceLeftPayload: the server removed this session from voice

	// Read state (protocol 11), appended so no existing wire value moves.
	ClientMarkRead, // ClientMarkReadPayload: mark a room or conversation read up to a message
	ServerReadMarker, // ServerReadMarkerPayload: a read marker moved, to every session of the user

	// Admin actions on accounts (protocol 14), appended so no existing wire value moves.
	ClientAdminSetRole, // ClientAdminSetRolePayload: grant or revoke the admin role
	ClientAdminRenameUser, // ClientAdminRenameUserPayload: rename an account, lock its name
	ClientAdminKickUser, // ClientAdminKickUserPayload: end every session of an account
	ClientAdminBanUser, // ClientAdminBanUserPayload: ban or unban an account
	ServerAdminActionResult, // ServerAdminActionResultPayload: an admin action succeeded
	ServerUserUpdated, // ServerUserUpdatedPayload: an account's directory entry changed
	ServerAccountUpdated, // ServerAccountUpdatedPayload: this account's role or name changed
	ServerSessionEnded, // ServerSessionEndedPayload: the server is about to end this session

	// Room access modes (protocol 15), appended so no existing wire value moves. ClientLeaveRoom,
	// ClientAddRoomMember and ClientRemoveRoomMember above complete the set.
	ClientFetchRoomMembers, // ClientFetchRoomMembersPayload: a room's members (members, admins)
	ServerRoomMembers, // ServerRoomMembersPayload: answer to ClientFetchRoomMembers
	ClientAdminListRooms, // ClientAdminListRoomsPayload: admins: every room, joined or not
	ServerAdminRooms, // ServerAdminRoomsPayload: answer to ClientAdminListRooms
	// Account encryption keys (protocol 16, e2ee-design.md 3.1-3.2), appended so no existing
	// wire value moves.
	ClientPublishEncryptionKey, // ClientPublishEncryptionKeyPayload: this profile's bundle
	ClientFetchUserKeys, // ClientFetchUserKeysPayload: request accounts' bundles
	ServerUserKeys, // ServerUserKeysPayload: response to ClientFetchUserKeys
	ServerUserKeyChanged, // ServerUserKeyChangedPayload: an account published a new bundle
	// Encrypted direct messages (protocol 17, e2ee-design.md 4.5), appended so no existing wire
	// value moves. ClientDirectMessage and ServerDirectMessage carry the signed plaintext
	// fallback (4.6).
	ClientSealedDirectMessage, // ClientSealedDirectMessagePayload: an encrypted direct message
	ServerSealedDirectMessage, // ServerSealedDirectMessagePayload: a stored encrypted one
	// Encrypted rooms and their member log (protocol 18, e2ee-design.md 6.1-6.2), appended so no
	// existing wire value moves.
	ClientAppendRoomLog, // ClientAppendRoomLogPayload: a signed member log entry
	ClientFetchRoomLog, // ClientFetchRoomLogPayload: a room's member log after a version
	ServerRoomLog, // ServerRoomLogPayload: log entries, the answer and the live fan-out
	// Sender chains in encrypted rooms (protocol 19, e2ee-design.md 6.3-6.6), appended so no
	// existing wire value moves. Sealed room messages ride on ClientChatMessage and
	// ServerChatMessage (their sealed and clientMessageId fields).
	ClientRoomKeyEnvelope, // ClientRoomKeyEnvelopePayload: a SenderKey envelope for one chain
	ServerRoomKeyEnvelope, // ServerRoomKeyEnvelopePayload: a stored one, to its recipients
	ClientFetchRoomKeys, // ClientFetchRoomKeysPayload: the stored envelopes with a wrap for me
	ServerRoomKeys, // ServerRoomKeysPayload: answer to ClientFetchRoomKeys, one page
	ClientRequestRoomKey, // ClientRequestRoomKeyPayload: ask a chain's sender to re-seal it
	ServerRoomKeyRequest, // ServerRoomKeyRequestPayload: the request, relayed to the sender
	// End-to-end encrypted voice in encrypted rooms (protocol 21, e2ee-voice-design.md 3.2),
	// appended so no existing wire value moves. Voice frames stay binary on channel 2.
	ClientVoiceKey, // ClientVoiceKeyPayload: this participant's VoiceKey envelope
	ServerVoiceKey, // ServerVoiceKeyPayload: another participant's current VoiceKey envelope
	ClientRequestVoiceKey, // ClientRequestVoiceKeyPayload: ask a speaker for a new voice key
	ServerVoiceKeyRequest, // ServerVoiceKeyRequestPayload: the request, relayed to the speaker
	// Roles and server permissions (protocol 23, #95), appended so no existing wire value moves.
	ClientAdminListRoles, // ClientAdminListRolesPayload: every role on the server
	ServerRoleList, // ServerRoleListPayload: answer to ClientAdminListRoles
	ClientAdminSaveRole, // ClientAdminSaveRolePayload: admins: create or edit a role
	ClientAdminDeleteRole, // ClientAdminDeleteRolePayload: admins: delete a role
	ClientAdminSetUserRoles, // ClientAdminSetUserRolesPayload: admins: an account's roles
	ServerRoleUpdated, // ServerRoleUpdatedPayload: a role was created or changed, to everyone
	ServerRoleDeleted, // ServerRoleDeletedPayload: a role was deleted, to everyone
	// Room permissions and role rooms (protocol 24, #96), appended so no existing wire value
	// moves.
	ClientAdminSetRoomPermissions, // ClientAdminSetRoomPermissionsPayload: a room's grants
	ClientAdminFetchRoomPermissions, // ClientAdminFetchRoomPermissionsPayload: read them
	ServerAdminRoomPermissions, // ServerAdminRoomPermissionsPayload: a room's grants
	// Registration (protocol 25, #43 G1), appended so no existing wire value moves.
	// ClientRegister and ServerRegisterResponse above carry the sign-up itself.
	ServerRegistrationRequired, // ServerRegistrationRequiredPayload: sign up first (sealed)
	ClientAdminSetRegistrationMode, // ClientAdminSetRegistrationModePayload: admins
	ServerRegistrationMode, // ServerRegistrationModePayload: the mode changed, to everyone
	ClientCreateInvite, // ClientCreateInvitePayload: CreateInvites holders
	ServerInviteCreated, // ServerInviteCreatedPayload: the new code, the only time it is sent
	ClientListInvites, // ClientListInvitesPayload: every code (admins) or one's own
	ServerInviteList, // ServerInviteListPayload: answer to ClientListInvites, or pushed (#164)
	ClientRevokeInvite, // ClientRevokeInvitePayload: admins, or the code's creator
	ClientListRegistrationRequests, // ClientListRegistrationRequestsPayload: approvers
	ServerRegistrationRequests, // ServerRegistrationRequestsPayload: answer, with the count
	ClientDecideRegistration, // ClientDecideRegistrationPayload: approve or decline a request
	ServerRegistrationRequestUpdated, // ServerRegistrationRequestUpdatedPayload: to approvers
	ClientAdminSetRestricted, // ClientAdminSetRestrictedPayload: admins: set or lift it
	// Attachments (protocol 26, attachments plan F1), appended so no existing wire value moves.
	// The chunks themselves are binary on ENet channel 5 (attachment_wire.odin).
	ClientAttachmentUploadBegin, // ClientAttachmentUploadBeginPayload: reserve a new blob
	ServerAttachmentUploadReady, // ServerAttachmentUploadReadyPayload: send chunks from received
	ClientAttachmentUploadResume, // ClientAttachmentUploadResumePayload: continue an upload
	ClientAttachmentUploadFinish, // ClientAttachmentUploadFinishPayload: every byte sent
	ServerAttachmentUploadDone, // ServerAttachmentUploadDonePayload: the blob is stored
	ClientAttachmentDownload, // ClientAttachmentDownloadPayload: read a blob from an offset
	ServerAttachmentDownloadBegin, // ServerAttachmentDownloadBeginPayload: chunks follow
	ClientAttachmentCancel, // ClientAttachmentCancelPayload: stop an upload or a download
	ServerAttachmentRefused, // ServerAttachmentRefusedPayload: any refusal, by request or blob
	// Attachment moderation (protocol 28, attachments plan F3, D22), appended so no existing
	// wire value moves. Admins only, checked in the database statement.
	ClientAdminAttachmentUsage, // ClientAdminAttachmentUsagePayload: storage use per account
	ServerAdminAttachmentUsage, // ServerAdminAttachmentUsagePayload: answer to the usage request
	ClientAdminRemoveAttachment, // ClientAdminRemoveAttachmentPayload: make a blob a tombstone
	ServerAttachmentRemoved, // ServerAttachmentRemovedPayload: to whoever may read its message
	// The attachment removal log (protocol 29, #138), appended so no existing wire value moves.
	// Admins only, checked in the database statement.
	ClientAdminListAttachmentRemovals, // ClientAdminListAttachmentRemovalsPayload: a page
	ServerAdminAttachmentRemovals, // ServerAdminAttachmentRemovalsPayload: the page, newest first
	// Editing and deleting messages (protocol 30, #76, common/message_edits.odin), appended so
	// no existing wire value moves.
	ClientEditRoomMessage, // ClientEditRoomMessagePayload: the author edits a room message
	ServerRoomMessageEdited, // ServerRoomMessageEditedPayload: a stored edit, to its readers
	ClientDeleteRoomMessage, // ClientDeleteRoomMessagePayload: the author's or a moderator's
	ServerRoomMessageDeleted, // ServerRoomMessageDeletedPayload: a tombstone, to its readers
	ClientEditDirectMessage, // ClientEditDirectMessagePayload: the sender edits a direct message
	ServerDirectMessageEdited, // ServerDirectMessageEditedPayload: to both sides
	ClientDeleteDirectMessage, // ClientDeleteDirectMessagePayload: the sender's delete
	ServerDirectMessageDeleted, // ServerDirectMessageDeletedPayload: to both sides
	ClientFetchMessageEdits, // ClientFetchMessageEditsPayload: every edit of one message
	ServerMessageEdits, // ServerMessageEditsPayload: the edits, oldest first
	// Room changes for room managers (protocol 31, #73), appended so no existing wire value
	// moves.
	ServerAdminRoomChanged, // ServerAdminRoomChangedPayload: a room changed, to its managers
	// Rejecting a key envelope that does not open (protocol 34, #78), appended so no existing
	// wire value moves.
	ClientRejectRoomKeyEnvelope, // ClientRejectRoomKeyEnvelopePayload: drop this copy for me
	// Repairing a damaged member log (protocol 35, #196, common/room_log_repair.odin), appended
	// so no existing wire value moves. Admins only, checked in the database statement.
	ClientAdminRoomLogStatus, // ClientAdminRoomLogStatusPayload: replay a room's stored log
	ServerAdminRoomLogStatus, // ServerAdminRoomLogStatusPayload: what the replay found
	ClientAdminTruncateRoomLog, // ClientAdminTruncateRoomLogPayload: drop the entries after
	// Video and screen sharing in voice rooms (protocol 36, #89, video_protocol.odin), appended
	// so no existing wire value moves. The frames are binary fragments on ENet channel 3
	// (video_wire.odin). Reserved: the server answers the client messages with "Unsupported
	// message type" and sends none of the server messages until the video packages land.
	ClientVideoStart, // ClientVideoStartPayload: start a camera or screen stream in my voice room
	ClientVideoStop, // ClientVideoStopPayload: stop it
	ServerVideoStartRejected, // ServerVideoStartRejectedPayload: a refused start, to the sender
	ServerVideoStreams, // ServerVideoStreamsPayload: a room's streams, to its voice sessions
	ServerVideoStreamEnded, // ServerVideoStreamEndedPayload: the server ended my stream
	ClientVideoSubscribe, // ClientVideoSubscribePayload: the quality I want of one stream
	ClientVideoKeyframeRequest, // ClientVideoKeyframeRequestPayload: I need a keyframe
	ServerVideoKeyframeRequest, // ServerVideoKeyframeRequestPayload: to the sender, coalesced
	ServerVideoBitrate, // ServerVideoBitratePayload: the sender's target and caps
	ClientVideoReceiverReport, // ClientVideoReceiverReportPayload: what I received, each second
	ClientAdminSetVideoSettings, // ClientAdminSetVideoSettingsPayload: admins
	ServerVideoSettings, // ServerVideoSettingsPayload: the settings changed, to every session
	// Protocol 37 (#237): the server's current video load, admins only.
	ClientAdminVideoLoad, // ClientAdminVideoLoadPayload: admins ask for it
	ServerAdminVideoLoad, // ServerAdminVideoLoadPayload: the answer, to the asking session
	// Protocol 43 (#259): what a client asks about its pinned accounts at sign-in, instead of
	// fetching every bundle.
	ClientFetchUserKeyDigests, // ClientFetchUserKeyDigestsPayload: accounts' bundle digests
	ServerUserKeyDigests, // ServerUserKeyDigestsPayload: answer to ClientFetchUserKeyDigests
	// Protocol 44 (#232): what the relay dropped of a sender's stream.
	ServerVideoDrops, // ServerVideoDropsPayload: to the sender, only when something was dropped
	// Protocol 47 (#113): the role hierarchy and the moderation log (moderation.odin).
	ClientAdminMoveRole, // ClientAdminMoveRolePayload: ManageRoles, puts a role below another
	ClientAdminListModerationLog, // ClientAdminListModerationLogPayload: admins ask for a page
	ServerAdminModerationLog, // ServerAdminModerationLogPayload: the page, newest first
	ClientAdminListBans, // ClientAdminListBansPayload: BanMembers, asks for the bans
	ServerAdminBans, // ServerAdminBansPayload: the answer, to the asking session
	// Protocol 48 (#267, message_reports.odin): reporting a message to those who moderate.
	ClientReportMessage, // ClientReportMessagePayload: a reader reports a message
	ServerMessageReportResult, // ServerMessageReportResultPayload: the answer, to that session
	ClientListMessageReports, // ClientListMessageReportsPayload: a handler asks for a page
	ServerMessageReports, // ServerMessageReportsPayload: the page, or the open count alone
	ClientCloseMessageReport, // ClientCloseMessageReportPayload: a handler closes a report
	ServerMessageReportChanged, // ServerMessageReportChangedPayload: to the report's handlers
	// Protocol 49 (#85, forward secrecy design 7.1): an envelope sealed to a key its account no
	// longer has.
	ServerSealRefused, // ServerSealRefusedPayload: to the session that sent it
	// Several devices per account (protocol 50, #86, device_protocol.odin).
	ClientConfirmSignIn, // ClientConfirmSignInPayload: I stored this sign-in number
	ServerDeviceListRequired, // ServerDeviceListRequiredPayload: send the account's device lists
	ServerDeviceRefused, // ServerDeviceRefusedPayload: this device cannot sign in, and why
	ClientStoreDeviceLists, // ClientStoreDeviceListsPayload: device lists of an account
	ClientFetchDeviceLists, // ClientFetchDeviceListsPayload: device lists by name
	ServerDeviceLists, // ServerDeviceListsPayload: the answer to the two before
	ServerUserDevicesChanged, // ServerUserDevicesChangedPayload: an account has a new device list
	// Message sync (protocol 53, #85, message_sync.odin), appended so no existing wire value moves.
	ClientSyncMessages, // ClientSyncMessagesPayload: what changed in one encrypted conversation
	ServerSyncedMessages, // ServerSyncedMessagesPayload: the answer, one page
	ClientFetchChangedDirects, // ClientFetchChangedDirectsPayload: which direct ones changed
	ServerChangedDirects, // ServerChangedDirectsPayload: the answer, one page
	ClientSyncMarks, // ClientSyncMarksPayload: what this device has on its disk, never answered
	// Protocol 54 (#86, direct_message_wraps.odin): older encryption keys that the device has.
	ClientHeldKeys, // ClientHeldKeysPayload
	// Protocol 55 (#86, envelope_parts.odin): the wraps of a large key envelope.
	ClientEnvelopeWraps, // ClientEnvelopeWrapsPayload
	// Protocol 57 (#86, device_protocol.odin): which of an account's devices are online.
	ServerAccountDevices, // ServerAccountDevicesPayload: to the account's own devices
	// Protocol 58 (#230): who may kick an account may also stop its video.
	ClientAdminStopVideo, // ClientAdminStopVideoPayload: KickMembers, ends an account's streams
	// Protocol 59 (#86, own_device_protocol.odin): messages between an account's own devices.
	ClientOwnDeviceMessage, // ClientOwnDeviceMessagePayload: one for some of the other devices
	ServerOwnDeviceMessageResult, // ServerOwnDeviceMessageResultPayload: what became of it
	ClientFetchOwnDeviceMessages, // ClientFetchOwnDeviceMessagesPayload: what waits for me
	ServerOwnDeviceMessages, // ServerOwnDeviceMessagesPayload: a page of them, or a new one
	ClientConfirmOwnDeviceMessages, // ClientConfirmOwnDeviceMessagesPayload: I have these
	// Protocol 60 (#86, lost_device.odin): whom a lost device let into an encrypted room.
	ClientRemoveAddedByLost, // ClientRemoveAddedByLostPayload: take this person out
	ServerRemoveAddedByLostResult, // ServerRemoveAddedByLostResultPayload: what came of it
	// Protocol 62 (#467, replace_account.odin): a new account in the place of an old one.
	ClientAdminListNewAccounts, // ClientAdminListNewAccountsPayload: admins
	ServerAdminNewAccounts, // ServerAdminNewAccountsPayload: when the newest were made
	ClientAdminReplaceAccount, // ClientAdminReplaceAccountPayload: admins, a question or the change
	ServerAdminReplacedAccount, // ServerAdminReplacedAccountPayload: what it does, or did
}

// Whether a member is a retired placeholder (#33): never sent by either side and refused by
// both. Every other member is pinned (protocol_test.odin), so a new one must be too.
messageTypeIsRetired :: proc(messageType: MessageType) -> bool {
	#partial switch messageType {
	case .Pong,
	     .ServerAuthChallenge,
	     .ClientChangeNickname,
	     .ServerNicknameChange,
	     .ClientGetNickname,
	     .ClientGetRoles,
	     .ServerUserRoles,
	     .ClientGetPermissions,
	     .ServerUserPermissions,
	     .ClientAddRole,
	     .ServerAddedRole,
	     .ClientRemoveRole,
	     .ServerRemovedRole,
	     .ClientSetPermissions,
	     .ServerSetPermissions,
	     .ClientRequestJoinRoom,
	     .ServerRoomJoin,
	     .ServerRoomLeave,
	     .ClientRequestCreateRoom,
	     .ServerRoomCreate,
	     .ClientRequestDeleteRoom,
	     .ServerRoomDelete,
	     .ClientGetRoomDetails,
	     .ServerRoomDetails,
	     .ClientChangeRoomPermissions,
	     .ServerRoomPermissions,
	     .ServerRoomPermissionsChange,
	     .ClientVoiceData,
	     .ServerVoiceData,
	     .ClientVideoData,
	     .ServerVideoData,
	     .ServerNotification,
	     .ClientCreateForumPost,
	     .ServerForumPostCreated,
	     .ClientCreateForumComment,
	     .ServerForumCommentCreated,
	     .ClientListForumPosts,
	     .ServerForumPostsList,
	     .ClientListForumComments,
	     .ServerForumCommentsList,
	     .ClientDeleteForumPost,
	     .ServerForumPostDeleted,
	     .ClientDeleteForumComment,
	     .ServerForumCommentDeleted,
	     .ClientEditForumPost,
	     .ServerForumPostEdited,
	     .ClientEditForumComment,
	     .ServerForumCommentEdited,
	     .ClientUpvoteForumPost,
	     .ServerForumPostUpvoted,
	     .ClientDownvoteForumPost,
	     .ServerForumPostDownvoted,
	     .ClientUpvoteForumComment,
	     .ServerForumCommentUpvoted,
	     .ClientDownvoteForumComment,
	     .ServerForumCommentDownvoted,
	     .ClientChangeForumPostPermissions,
	     .ServerForumPostPermissionsChange,
	     .ClientChangeForumCommentPermissions,
	     .ServerForumCommentPermissionsChange,
	     .ClientListForumPostPermissions,
	     .ClientListForumCommentPermissions,
	     .ClientListUserPermissions,
	     .ClientModerateForumPost,
	     .ClientModerateForumComment,
	     .ClientServerStatus,
	     .ServerServerStatus,
	     .ClientEvents,
	     .ServerEvents,
	     .ClientKickUser,
	     .ServerKickUser,
	     .ClientBanUser,
	     .ServerBanUser,
	     .ClientUnbanUser,
	     .ServerUnbanUser,
	     .ClientRestartServer,
	     .ServerRestartServer,
	     .ClientShutdownServer,
	     .ServerShutdownServer,
	     .ClientStoreFile,
	     .ServerStoreFileResponse,
	     .ClientUploadFile,
	     .ServerUploadFileResponse,
	     .ClientDownloadFile,
	     .ServerDownloadFileResponse,
	     .ClientDeleteFile,
	     .ServerDeleteFileResponse,
	     .ServerRestart,
	     .ServerShutdown,
	     .ServerError,
	     .ServerDenied,
	     .ServerInternalError,
	     .ServerValidationError,
	     .ServerAuthenticationError:
		return true
	}
	return false
}

// Room types on the wire since protocol 14 (RoomSummary.roomType, ClientCreateRoom,
// ClientEditRoom, and rooms.room_type in the database). Only Chat, Voice and ChatAndVoice are
// accepted (roomTypeIsSupported); Container and Forum are refused. The values are pinned in
// protocol_test.odin.
RoomType :: enum {
	Container, // A room that can contain other rooms but cannot have participants or messages itself, used for organizational purposes (e.g. "Games" category that contains "Chess", "Poker", etc.)
	Chat,
	Voice,
	ChatAndVoice,
	Forum,
}

// Whether a room may have this type today: Chat, Voice or ChatAndVoice.
roomTypeIsSupported :: proc(roomType: RoomType) -> bool {
	#partial switch roomType {
	case .Chat, .Voice, .ChatAndVoice:
		return true
	}
	return false
}

// Whether a room of this type takes chat messages (a voice-only room does not).
roomTypeAllowsChat :: proc(roomType: RoomType) -> bool {
	return roomType == .Chat || roomType == .ChatAndVoice
}

// Whether a room of this type has a voice session (a text-only room does not).
roomTypeAllowsVoice :: proc(roomType: RoomType) -> bool {
	return roomType == .Voice || roomType == .ChatAndVoice
}

// Who may join a room (protocol 15, rooms.access). Public rooms include every account: new
// accounts join them and a new Public room includes everyone. Member invite rooms take whoever a
// member or a member manager adds; Admin invite rooms only whom a member manager adds. In every
// mode only member managers remove members, any member of a non-public room may leave it, and
// room managers rename, edit and delete it. The values are the database's and the wire's; they
// are pinned in protocol_test.odin.
//
// Role (protocol 24, #96, plan D6): the members are exactly the accounts holding any of the
// room's access roles (RoomAccessRoles). Granting or revoking such a role, deleting it, or
// changing the room's access roles adds and removes members; nobody adds, removes or leaves
// by hand. Encrypted rooms cannot use it, because their adds must be signed in the member log.
RoomAccess :: enum u8 {
	Public       = 1,
	MemberInvite = 2,
	AdminInvite  = 3,
	Role         = 4,
}

roomAccessIsSupported :: proc(access: RoomAccess) -> bool {
	return(
		access == .Public ||
		access == .MemberInvite ||
		access == .AdminInvite ||
		access == .Role \
	)
}

// Room permissions (protocol 24, #96, plan D5). Allow-only: an account's permissions in a room
// it is a member of are the room's everyone grant (rooms.everyone_permissions, default
// ROOM_PERMISSIONS_DEFAULT) plus the grants of each of its roles (room_role_permissions). Server
// permissions imply room ones in every room, member or not: ManageRoomMembers implies
// ManageMembers, ManageRooms implies EditRoom, the server's ManageMessages the room's, and
// admins hold every room permission.
// Membership (room_members) still decides who sees a room at all. Like ServerPermission, the
// value is the bit number (a u64 bit_set on the wire, a BIGINT mask in the database), pinned in
// protocol_test.odin.
RoomPermission :: enum u8 {
	SendMessages  = 0, // Post chat messages (plaintext or sealed)
	SpeakInVoice  = 1, // Be heard in voice: without it the relay drops the session's frames
	ManageMembers = 2, // Add and remove members of this room (not Public or Role rooms)
	EditRoom      = 3, // Change the name, description and type, and the room's grants
	// Protocol 27 (attachments plan D20): attach files to messages, together with SendMessages.
	// In the default everyone grant; migration 15 added it to every existing room.
	AttachFiles   = 4,
	// Protocol 36 (video design V4, V10): send a camera stream, or share a screen, in the
	// room's voice. In the default everyone grant; migration 19 added both to every existing
	// room. Losing one ends that kind of stream.
	ShareCamera   = 5,
	ShareScreen   = 6,
	// Protocol 45 (#154): delete other people's messages in this room, as a member and only the
	// messages one can read, and since protocol 47 only those of accounts one outranks. For
	// roles only (ROOM_PERMISSIONS_EVERYONE).
	ManageMessages = 7,
}

RoomPermissions :: bit_set[RoomPermission;u64]

ROOM_PERMISSIONS_ALL :: RoomPermissions {
	.SendMessages,
	.SpeakInVoice,
	.ManageMembers,
	.EditRoom,
	.AttachFiles,
	.ShareCamera,
	.ShareScreen,
	.ManageMessages,
}
// What the everyone grant may hold (protocol 45): everything but ManageMessages, which would
// let every member, also one who just joined, delete everyone else's messages.
ROOM_PERMISSIONS_EVERYONE :: ROOM_PERMISSIONS_ALL - RoomPermissions{.ManageMessages}
// What rooms.everyone_permissions starts at: every member may send, speak, attach files and
// (protocol 36) share a camera and a screen.
ROOM_PERMISSIONS_DEFAULT :: RoomPermissions {
	.SendMessages,
	.SpeakInVoice,
	.AttachFiles,
	.ShareCamera,
	.ShareScreen,
}

// The set a database mask stands for: bits outside ROOM_PERMISSIONS_ALL are dropped, so -1 (an
// admin) is every permission.
roomPermissionsFromMask :: proc(mask: i64) -> RoomPermissions {
	return transmute(RoomPermissions)u64(mask) & ROOM_PERMISSIONS_ALL
}

roomPermissionsMask :: proc(permissions: RoomPermissions) -> i64 {
	return i64(transmute(u64)permissions)
}

// One role's grant in one room (room_role_permissions).
RoomRoleGrant :: struct {
	roleId:      int,
	permissions: RoomPermissions,
}

// Refusals of room permissions (protocol 24).
ROOM_SEND_NOT_PERMITTED_MESSAGE :: "You cannot send messages in this room"
ROOM_ROLE_MEMBERSHIP_MESSAGE :: "This room's members come from its access roles"
ROOM_ENCRYPTED_ROLE_MESSAGE :: "Encrypted rooms cannot take their members from roles"
ROOM_PERMISSIONS_INVALID_MESSAGE :: "Invalid room permissions request"
ROOM_PERMISSIONS_NOT_GRANTABLE_MESSAGE :: "You cannot grant a room permission you do not hold"
ROOM_PERMISSIONS_NOT_FOR_EVERYONE_MESSAGE :: "Only roles can be given Manage messages"
ROOM_ACCESS_ROLE_UNKNOWN_MESSAGE :: "Unknown access role"

// What a new member of a room reads (protocol 15, rooms.history_visibility), chosen when the
// room is created and fixed afterwards. From join: only messages sent after the member was
// added (room_members.joined_at; someone removed and added again counts from the second
// addition). Full: everything the room has. A Public room always reads as Full.
RoomHistoryVisibility :: enum u8 {
	FromJoin = 1,
	Full     = 2,
}

roomHistoryVisibilityIsSupported :: proc(visibility: RoomHistoryVisibility) -> bool {
	return visibility == .FromJoin || visibility == .Full
}

// The history a room's new members read: a Public room always has Full history.
roomEffectiveHistoryVisibility :: proc(
	access: RoomAccess,
	visibility: RoomHistoryVisibility,
) -> RoomHistoryVisibility {
	return access == .Public ? .Full : visibility
}

// A room message. Every room message is signed by its sender (protocol 22, #90). In an
// unencrypted room it is content (1..CHAT_MESSAGE_MAX_BYTES bytes), a clientMessageId (16
// random bytes, never all zero) and signature, signPlaintextRoomMessage over this server's
// identity key, the room, the sender and clientMessageId, with no sealed bytes. The server
// refuses a plaintext message without a valid signature by the session's identity key
// (ROOM_MESSAGE_SIGNATURE_INVALID_MESSAGE) and a clientMessageId the sender used before
// (ROOM_MESSAGE_DUPLICATE_MESSAGE). In an encrypted room (protocol 19, e2ee-design.md 6.5)
// content is empty, signature is zero and sealed is a common/e2ee.odin SealedRoomMessage
// (at most SEALED_ROOM_MESSAGE_MAX_BYTES), carried as a CBOR byte string and stored byte for
// byte, whose AAD names this server, the room, the sender, its chain position and
// clientMessageId, and which carries its own signature. Since protocol 49 the server takes only
// version 2, which commits to its key; clients still open stored version 1 messages. The server
// refuses a sealed message whose epoch is not the room's current log version
// (ROOM_KEY_OUT_OF_DATE_MESSAGE), whose signature does not verify against the sender's identity
// key, or whose clientMessageId or chain index the sender used before
// (ROOM_MESSAGE_DUPLICATE_MESSAGE); plaintext in an encrypted room and sealed bytes in an
// unencrypted one are refused too.
//
// attachments (protocol 27, attachments plan D14-D16): 0..ATTACHMENTS_PER_MESSAGE_MAX files the
// sender uploaded to this room, which the server binds to the message in the statement that
// stores it (each the sender's, Ready, unbound, uploaded to this room, encrypted exactly when
// the room is; else ATTACHMENT_BIND_REFUSED_MESSAGE, and without AttachFiles
// ATTACHMENT_SEND_NOT_PERMITTED_MESSAGE). With attachments the content may be empty. A
// plaintext message's references are complete and signed (v2 or v3 label); a sealed
// message's carry only blobId and size, and the client compares them with the list inside the
// seal ("This message's attachments were changed on the server").
ClientChatMessagePayload :: struct {
	roomId:          int,
	content:         string,
	clientMessageId: ClientMessageID,
	sealed:          []u8,
	signature:       SignatureBytes, // Protocol 22: a plaintext message's; zero when sealed
	attachments:     [dynamic]AttachmentRef,
	// Protocol 54 (message_signer.odin): the device that signed it, whichever form it has.
	signer:          MessageSigner `cbor_tag:"signer"`,
}

ClientChatMessagePayload_deinit :: proc(payload: ^ClientChatMessagePayload) {
	wipeAndDeleteString(&payload.content)
	delete(payload.sealed)
	AttachmentRefs_deinit(&payload.attachments)
	payload.sealed = nil
}

ServerChatMessagePayload :: struct {
	id:              int,
	senderId:        int,
	senderNickname:  string, // Sender's nickname when the message was stored or read
	roomId:          int,
	timestamp:       string,
	content:         string,
	// As in ClientChatMessagePayload (protocol 19, 22). Clients show a message only when its
	// signature verifies against the sender's pinned identity key.
	clientMessageId: ClientMessageID,
	sealed:          []u8,
	signature:       SignatureBytes,
	// Protocol 27: as in ClientChatMessagePayload, with removed set by the server.
	attachments:     [dynamic]AttachmentRef,
	// Protocol 53 (message_sync.odin): a sealed message's; per recipient.
	change:          MessageChange,
	signer:          MessageSigner `cbor_tag:"signer"`, // Protocol 54, as sent
}

ServerChatMessagePayload_deinit :: proc(payload: ^ServerChatMessagePayload) {
	delete(payload.senderNickname)
	delete(payload.timestamp)
	wipeAndDeleteString(&payload.content)
	delete(payload.sealed)
	AttachmentRefs_deinit(&payload.attachments)
	payload^ = {}
}

// lastReadMessageId and unreadCount (protocol 11) are the requester's read state, filled only
// in ServerListRooms. Every other payload that embeds a RoomSummary (ServerCreateRoom,
// ServerEditRoom, ServerRoomMutationPayload) carries zero values there; a client keeps the
// read state it already has for that room.
RoomSummary :: struct {
	id:                int,
	name:              string,
	description:       string,
	// The newest message ID the requester marked read, 0 when they never marked this room.
	lastReadMessageId: int,
	// Messages from other users after the marker (without a marker: created after the
	// requester joined the room), capped at UNREAD_COUNT_CAP.
	unreadCount:       int,
	// Text, voice, or both (protocol 14). Every payload that embeds a RoomSummary carries it.
	roomType:          RoomType,
	// Who may join (protocol 15), and the history new members read: Full for every Public
	// room, whatever was chosen at creation. Every payload that embeds a RoomSummary carries
	// them.
	access:            RoomAccess,
	historyVisibility: RoomHistoryVisibility,
	// Encrypted (protocol 18): fixed at creation; an encrypted room is never Public. logVersion
	// is the version of the newest entry the server stored in the room's member log (0 for an
	// unencrypted room, and for an encrypted one whose creator has not appended Create yet). It
	// tells a client whether its verified log is behind; it proves nothing (e2ee-design.md 6.2).
	encrypted:         bool,
	logVersion:        int,
	// The requester's permissions in this room (protocol 24), computed per recipient. Filled only
	// in ServerListRooms and ServerAdminRooms, like the read state; every other payload carries
	// an empty set and a client keeps the one it has. Any change to them resends
	// ServerListRooms to the accounts concerned.
	myPermissions:     RoomPermissions,
	// Protocol 53 (message_sync.odin): in an encrypted room the change number of the newest item
	// the requester may read, 0 for none and for every other room. Filled only in
	// ServerListRooms; every other payload carries 0 and a client keeps what it has.
	lastChangeId:      int,
}

ClientListRoomsPayload :: struct {}

ServerListRoomsPayload :: struct {
	rooms: [dynamic]RoomSummary,
}

// omitSealed (protocol 53): leave the sealed bytes out, for a client that has them on its own disk
// (StoredChatMessage.sealedOmitted).
ClientFetchRoomHistoryPayload :: struct {
	roomId:          int,
	beforeMessageID: int,
	limit:           int,
	omitSealed:      bool,
}

StoredChatMessage :: struct {
	id:              int,
	senderId:        int,
	senderNickname:  string, // Joined from users; empty if the sender has no row
	roomId:          int,
	timestamp:       string,
	content:         string,
	// As in ClientChatMessagePayload: a plaintext message has content, clientMessageId and
	// signature (protocol 22); a sealed one has clientMessageId, sealed and an empty content
	// (protocol 19).
	clientMessageId: ClientMessageID,
	sealed:          []u8,
	signature:       SignatureBytes,
	// Protocol 27: the message's attachments in the order it listed them, with removed set by
	// the server (attachments.state Removed).
	attachments:     [dynamic]AttachmentRef,
	// Protocol 30 (#76, message_edits.odin): how many times the author edited it and the latest
	// version (zero when never), and whether it is a tombstone. A deleted message carries no
	// content, sealed bytes, signature, attachments or edit; deletion says how it was deleted.
	editCount:       int,
	lastEdit:        MessageEdit,
	deleted:         bool,
	deletion:        MessageDeletion,
	// Protocol 53: this is an encrypted message whose sealed bytes, and those of lastEdit, were
	// left out because the request asked for it (omitSealed).
	sealedOmitted:   bool,
	// Protocol 54: the message's own; unset for one from before, and for a tombstone.
	signer:          MessageSigner `cbor_tag:"signer"`,
}

StoredChatMessage_deinit :: proc(message: ^StoredChatMessage) {
	delete(message.senderNickname)
	delete(message.timestamp)
	wipeAndDeleteString(&message.content)
	delete(message.sealed)
	AttachmentRefs_deinit(&message.attachments)
	MessageEdit_deinit(&message.lastEdit)
	MessageDeletion_deinit(&message.deletion)
	message^ = {}
}

ServerRoomHistoryPayload :: struct {
	roomId:   int,
	messages: [dynamic]StoredChatMessage,
	hasOlder: bool,
}

// Room management is for accounts with the admin server role; anyone else gets
// ServerProtocolError "Admin permission required". ServerCreateRoom answers the creator with
// the new room, and every session of every member gets ServerRoomMembershipChanged{joined} (for
// a Public room every account, for an invite room the creator when they joined).
// ServerEditRoom and ServerDeleteRoom go to the room's members and to the admin who asked.
//
// roomType (protocol 14) must be Chat, Voice or ChatAndVoice; anything else is refused like
// bad metadata. A voice-only room refuses chat messages ("Chat is disabled in this room"), and
// a text-only room refuses voice joins ("voice is disabled in this room"); editing a room to
// text-only removes its voice participants with ServerVoiceLeft.
//
// Access modes (protocol 15): access is Public, MemberInvite or AdminInvite and
// historyVisibility FromJoin or Full (a Public room is always Full, whatever is sent). A Public
// room includes every account. An invite room includes only its creator, and only when
// creatorJoins is set: an admin who clears it creates a room they are not a member of, which
// they still manage (add, remove, edit, delete) from the Admin section. CBOR leaves a missing
// bool false, so clients always send creatorJoins (the create form starts with it on).
//
// Encrypted rooms (protocol 18, e2ee-design.md 6.1): encrypted needs Member invite or Admin
// invite (a Public one is refused with ENCRYPTED_ROOM_PUBLIC_MESSAGE). The server creates the
// room with no members at all and answers ServerCreateRoom (isMember false, logVersion 0): the
// room ID is part of every signed log entry, so the creator's client can sign the log's Create
// entry only now. It sends it with ClientAppendRoomLog; that entry names the managers and says
// whether the creator joins (creatorJoins here is ignored for an encrypted room), and the
// server adds the creator to room_members from it. Until then the room has no members and
// takes no messages; an admin can delete it.
//
// Role rooms (protocol 24): access Role needs 1..SERVER_ROLES_MAX distinct access roles in
// accessRoleIds (never the built-in admin role), and every other access none. The room's
// members are their holders (creatorJoins is ignored), each told with
// ServerRoomMembershipChanged. An encrypted Role room is refused (ROOM_ENCRYPTED_ROLE_MESSAGE).
// accessRoleIds is owned once decoded.
ClientCreateRoomPayload :: struct {
	name:              string,
	description:       string,
	roomType:          RoomType,
	access:            RoomAccess,
	historyVisibility: RoomHistoryVisibility,
	creatorJoins:      bool,
	encrypted:         bool,
	accessRoleIds:     [dynamic]int,
}

ClientCreateRoomPayload_deinit :: proc(payload: ^ClientCreateRoomPayload) {
	delete(payload.name)
	delete(payload.description)
	delete(payload.accessRoleIds)
	payload^ = {}
}

// access (protocol 15) changes the room's mode; the history setting cannot change. Switching a
// room to Public adds every account to it (each gets ServerRoomMembershipChanged); switching
// away from Public keeps every member.
//
// encrypted (protocol 18) must be the room's own flag, which never changes: an edit that would
// clear or set it is refused with ENCRYPTED_ROOM_FLAG_MESSAGE. An encrypted room's access
// changes only through a signed SetAccess log entry, so an edit with another access is refused
// with ENCRYPTED_ROOM_ACCESS_MESSAGE.
//
// Protocol 24: holders of ManageRooms may change everything here; a member holding only the
// room's EditRoom may change the name, description and type, and must send the room's access
// and access roles unchanged. accessRoleIds follows ClientCreateRoom's rules. A switch to Role
// (or a change of a Role room's access roles) makes the members exactly the roles' holders:
// whoever joins or leaves gets ServerRoomMembershipChanged. A switch away from Role keeps the
// members. accessRoleIds is owned once decoded.
ClientEditRoomPayload :: struct {
	roomId:        int,
	name:          string,
	description:   string,
	roomType:      RoomType,
	access:        RoomAccess,
	encrypted:     bool,
	accessRoleIds: [dynamic]int,
}

ClientEditRoomPayload_deinit :: proc(payload: ^ClientEditRoomPayload) {
	delete(payload.name)
	delete(payload.description)
	delete(payload.accessRoleIds)
	payload^ = {}
}

// Whether accessRoleIds fits access: 1..SERVER_ROLES_MAX distinct positive IDs for a Role
// room, none for any other.
roomAccessRolesAreValid :: proc(access: RoomAccess, accessRoleIds: []int) -> bool {
	if access != .Role {
		return len(accessRoleIds) == 0
	}
	if len(accessRoleIds) == 0 || len(accessRoleIds) > SERVER_ROLES_MAX {
		return false
	}
	for roleID, index in accessRoleIds {
		if roleID <= 0 {
			return false
		}
		for other in accessRoleIds[:index] {
			if other == roleID {
				return false
			}
		}
	}
	return true
}

// ClientAdminSetRoomPermissions (protocol 24): replaces the room's everyone grant and every
// role grant (roles: distinct, non-built-in roles, at most SERVER_ROLES_MAX; a role left out
// or sent with no permissions has no grant). Needs ManageRooms or the room's EditRoom, and
// every bit it adds or takes away must be one the requester holds in the room (ManageRooms
// counts as holding SendMessages, SpeakInVoice, EditRoom, AttachFiles, ShareCamera and
// ShareScreen); anything else is refused with ROOM_PERMISSIONS_NOT_GRANTABLE_MESSAGE, and an
// everyone grant outside ROOM_PERMISSIONS_EVERYONE, whoever sends it, with
// ROOM_PERMISSIONS_NOT_FOR_EVERYONE_MESSAGE. The requester gets ServerAdminRoomPermissions with
// the stored grants, and the room's members get a fresh ServerListRooms. roles is owned once
// decoded.
ClientAdminSetRoomPermissionsPayload :: struct {
	roomId:   int,
	everyone: RoomPermissions,
	roles:    [dynamic]RoomRoleGrant,
}

ClientAdminSetRoomPermissionsPayload_deinit :: proc(
	payload: ^ClientAdminSetRoomPermissionsPayload,
) {
	delete(payload.roles)
	payload.roles = nil
}

// Whether a ClientAdminSetRoomPermissions is well formed: a room, permissions inside
// ROOM_PERMISSIONS_ALL, and at most SERVER_ROLES_MAX distinct positive role IDs.
roomPermissionsRequestIsValid :: proc(request: ClientAdminSetRoomPermissionsPayload) -> bool {
	if request.roomId <= 0 || request.everyone - ROOM_PERMISSIONS_ALL != {} {
		return false
	}
	if len(request.roles) > SERVER_ROLES_MAX {
		return false
	}
	for grant, index in request.roles {
		if grant.roleId <= 0 || grant.permissions - ROOM_PERMISSIONS_ALL != {} {
			return false
		}
		for other in request.roles[:index] {
			if other.roleId == grant.roleId {
				return false
			}
		}
	}
	return true
}

// ClientAdminFetchRoomPermissions (protocol 24): the room's grants and access roles, for
// holders of ManageRooms or the room's EditRoom ("Room management permission required"
// otherwise).
ClientAdminFetchRoomPermissionsPayload :: struct {
	roomId: int,
}

// ServerAdminRoomPermissions: the answer to ClientAdminFetchRoomPermissions and to an applied
// ClientAdminSetRoomPermissions. roles (by role ID, only roles with a grant) and accessRoleIds
// (ascending, empty unless the room is a Role room) are owned once decoded. myPermissions is
// the requester's own set in the room.
ServerAdminRoomPermissionsPayload :: struct {
	roomId:        int,
	everyone:      RoomPermissions,
	roles:         [dynamic]RoomRoleGrant,
	accessRoleIds: [dynamic]int,
	myPermissions: RoomPermissions,
}

ServerAdminRoomPermissionsPayload_deinit :: proc(payload: ^ServerAdminRoomPermissionsPayload) {
	delete(payload.roles)
	delete(payload.accessRoleIds)
	payload.roles = nil
	payload.accessRoleIds = nil
}

ClientDeleteRoomPayload :: struct {
	roomId: int,
}

// ClientAddRoomMember and ClientRemoveRoomMember (protocol 15 rules). An add is allowed to an
// admin in a Member invite or Admin invite room, and to a member in a Member invite room; adds
// to Public rooms are refused ("Public rooms include every account"). Only admins remove
// members, in every mode. The requester gets ServerRoomMemberAdded or ServerRoomMemberRemoved
// (ServerRoomMutationPayload with roomId, userId, and changed false when nothing moved: the
// account already was, or was not, a member). Refusals are ServerProtocolError: "Admin
// permission required", "Not a room member", "Room not found", "Unknown user".
ClientRoomMembershipPayload :: struct {
	roomId: int,
	userId: int,
}

// ClientLeaveRoom (protocol 15): the requester leaves a non-public room. Leaving a Public room
// is refused ("You cannot leave a public room"), and so is a room the requester is not in.
ClientLeaveRoomPayload :: struct {
	roomId: int,
}

// ServerRoomMembershipChanged: userId (protocol 15) joined or left roomId. Sent to every
// session of userId, and for adds, removals and leaves also to the sessions of the room's
// other members and of the requester, so an open member list can refresh. A client refreshes
// its room list when userId is its own account.
ServerRoomMembershipChangedPayload :: struct {
	roomId: int,
	joined: bool,
	userId: int,
}

// isMember (protocol 15) is set on ServerCreateRoom: whether the creator is a member of the new
// room (false for an invite room created without joining). Other payloads leave it false.
ServerRoomMutationPayload :: struct {
	room:     RoomSummary,
	roomId:   int,
	userId:   int,
	changed:  bool,
	isMember: bool,
}

// ClientFetchRoomMembers (protocol 15): the room's members, for its members and for admins
// (members or not). Anyone else is refused with "Not a room member".
ClientFetchRoomMembersPayload :: struct {
	roomId: int,
}

// ServerRoomMembers: every member's user ID, ascending. userIds is owned once decoded.
ServerRoomMembersPayload :: struct {
	roomId:  int,
	userIds: [dynamic]int,
}

ServerRoomMembersPayload_deinit :: proc(payload: ^ServerRoomMembersPayload) {
	delete(payload.userIds)
	payload.userIds = nil
}

// ClientAdminListRooms (protocol 15): admins only ("Admin permission required" otherwise).
ClientAdminListRoomsPayload :: struct {}

// One room as the Admin section lists it. room carries no read state.
AdminRoomSummary :: struct {
	room:        RoomSummary,
	isMember:    bool, // Whether the requesting admin is a member
	memberCount: int,
}

// ServerAdminRooms: every room on the server, by name, whether the admin is in it or not.
// Every string and the array are owned once decoded.
ServerAdminRoomsPayload :: struct {
	rooms: [dynamic]AdminRoomSummary,
}

ServerAdminRoomsPayload_deinit :: proc(payload: ^ServerAdminRoomsPayload) {
	for &entry in payload.rooms {
		delete(entry.room.name)
		delete(entry.room.description)
	}
	delete(payload.rooms)
	payload.rooms = nil
}

// What changed about a room in ServerAdminRoomChanged (protocol 31). The values are the wire
// format, pinned in protocol_test.odin: never renumber them.
AdminRoomChange :: enum {
	Created     = 0, // A new room
	Edited      = 1, // Its name, description, type or access changed
	Deleted     = 2, // It is gone
	Members     = 3, // Someone joined or left it
	Permissions = 4, // Its grants changed
}

// ServerAdminRoomChanged (protocol 31, #73): a room changed. The server sends it to every
// session whose account holds ManageRooms or ManageRoomMembers (admins hold both), whether the
// account is in the room or not, because those accounts see every room through
// ClientAdminListRooms; a change of grants also goes to the room's members, whose EditRoom may
// show its Permissions page. It carries no room data: a client that keeps the admin room list
// or the room's grants fetches them again (ClientAdminListRooms,
// ClientAdminFetchRoomPermissions), so each recipient reads only what the server lets it read.
ServerAdminRoomChangedPayload :: struct {
	roomId: int,
	change: AdminRoomChange,
}

// Encrypted rooms and their member log (protocol 18, e2ee-design.md 6.1, 6.2). A log entry is
// common/e2ee.odin's RoomLogEntry binary layout, carried as a CBOR byte string and stored byte
// for byte, so its signed bytes never depend on a CBOR encoder.
//
// The server validates every appended entry with RoomLogDeviceState_validate against the head it
// stored (it has no pins: every identity key an entry names must be the named account's
// users.public_key), applies its own rules of design 5.1 on top (an Add needs the server's
// permission, an admin or a member of a Member invite room, as well as a valid signature; a
// SetAccess needs an admin), and stores it and applies it to room_members in one transaction.
// An entry whose version or prevHash does not follow the head is refused
// (ROOM_LOG_CONFLICT_MESSAGE), which serialises concurrent appends: the client fetches the log
// and tries again. An admin's ClientRemoveRoomMember on an encrypted room makes the server
// write an unsigned Remove itself. ClientAddRoomMember and ClientLeaveRoom are refused for
// encrypted rooms (ROOM_LOG_REQUIRED_MESSAGE); their members change only through the log.
//
// Since protocol 55 (#86, docs/plan/2026-12-24-multi-device.md 8.1) every new entry has format 2
// (common/room_log_devices.odin): devices sign, entries name device lists, and the server adds
// SetDevices whenever one of the lists it has says something new about a member or manager.
//
// The server stores what clients sign but proves nothing by it: clients replay the log against
// their own pins and refuse a log that forks or rolls back what they verified before.

// ClientAppendRoomLog: one entry, signed by the requester's device (its actor must be the
// session's account and device). Every accepted entry is fanned out as ServerRoomLog; refusals are
// ServerProtocolError with a sentence. ROOM_LOG_LIST_UNKNOWN_MESSAGE: the entry names a device list
// that the server does not have; the client uploads it (ClientStoreDeviceLists) and sends the
// entry again.
ClientAppendRoomLogPayload :: struct {
	roomId: int,
	entry:  []u8,
}

ClientAppendRoomLogPayload_deinit :: proc(payload: ^ClientAppendRoomLogPayload) {
	delete(payload.entry)
	payload.entry = nil
}

// ClientFetchRoomLog: the entries after afterVersion (0 for the whole log), at most
// ROOM_LOG_FETCH_MAX_ENTRIES of them. Allowed to the room's members, its managers (named by
// the log) and admins; anyone else gets "Not a room member", whether the room exists or not.
ClientFetchRoomLogPayload :: struct {
	roomId:       int,
	afterVersion: int,
}

// ServerRoomLog: entries afterVersion+1 .. afterVersion+len(entries), in order, and the
// server's head version. The answer to ClientFetchRoomLog (hasMore when more entries follow
// the last one sent), and the fan-out of each appended entry (afterVersion its version - 1) to
// every session of the room's members and managers after it, of the account it removed or
// that left, and to the session that sent it. Protocol 55: lists are the device lists that these
// entries name, each once and in no order, so that the log can be checked in one go. The reader
// finds each by its hash and checks it, so one that is missing or wrong only makes the entry
// that names it wait. entries, lists and what is in them are owned once decoded.
ServerRoomLogPayload :: struct {
	roomId:       int,
	afterVersion: int,
	entries:      [dynamic][]u8,
	headVersion:  int,
	hasMore:      bool,
	lists:        [dynamic][]u8,
}

ServerRoomLogPayload_deinit :: proc(payload: ^ServerRoomLogPayload) {
	deviceListsDelete(&payload.entries)
	deviceListsDelete(&payload.lists)
}

ROOM_LOG_FETCH_MAX_ENTRIES :: 128
// Protocol 55: a page ends with the entry that brings it over this many bytes, lists included.
ROOM_LOG_PAGE_BYTES :: 128 * 1024

ENCRYPTED_ROOM_PUBLIC_MESSAGE :: "Public rooms cannot be encrypted"
ENCRYPTED_ROOM_FLAG_MESSAGE :: "A room's encryption cannot change after it is created"
ENCRYPTED_ROOM_ACCESS_MESSAGE :: "An encrypted room's access changes through its member list"
ENCRYPTED_ROOM_FULL_MESSAGE :: "This encrypted room is full"
// A plaintext message to an encrypted room (protocol 19: only sealed messages are stored there).
ENCRYPTED_ROOM_CHAT_MESSAGE :: "This room is encrypted: messages must be sealed"
ROOM_LOG_REQUIRED_MESSAGE :: "This room is encrypted: its members change through its member list"
ROOM_LOG_INVALID_MESSAGE :: "Invalid member list entry"
ROOM_LOG_CONFLICT_MESSAGE :: "The member list changed on the server; try again"
ROOM_LOG_NOT_AUTHORIZED_MESSAGE :: "You may not make this change to the member list"
ROOM_LOG_NOT_ENCRYPTED_MESSAGE :: "This room is not encrypted"
ROOM_LOG_DAMAGED_MESSAGE :: "This room's member list is damaged on the server"
// Protocol 55 (#86).
ROOM_LOG_LIST_UNKNOWN_MESSAGE :: "The member list entry names an unknown device list"
// The room's member log does not have the session's device among its account's: refuses an entry,
// a sealed message or edit (which it names), a room key and a voice key. The server writes the
// devices of every member into the log by itself, so usually the client only has not read it yet;
// but a log has room for DEVICES_EVER_MAX devices of an account.
ROOM_DEVICE_UNKNOWN_MESSAGE :: "This device is not in the room's member list"

// Sender chains in encrypted rooms (protocol 19, e2ee-design.md 6.3-6.6). Each member that
// sends in an epoch (a member log version) seals its chain to every member of that epoch as
// its verified log shows them: one common/e2ee.odin SealedEnvelope of kind SenderKey with a
// wrap for each key of each member, signed by the sender, whose AAD (makeRoomKeyAAD) names this
// server, the room, the epoch, the sender and the chain. Envelopes are carried as CBOR byte
// strings, once per chain (and once more per answer to a key request). Since protocol 40 the
// server stores the core and the wraps apart.
//
// Since protocol 55 (#86, docs/plan/2026-12-24-multi-device.md 8.1, 8.2) a chain belongs to a
// device of the sender's, every envelope has a wrap for each device of each member, and its AAD
// (makeRoomKeyV2AAD, makeRoomKeyForwardV2AAD) also names the log's entry at that epoch and the
// chain's device. The server takes an envelope only if both are right: the entry is the one it
// has, a new chain is signed by its own device, and a known one still names the same device. A
// sealed message is taken only from the device its chain belongs to. Envelopes from before have
// neither (logHash and signer are empty) and are signed by the account key, whose device it was.
//
// The server checks an envelope's structure, kind and signature against the sender's identity
// key, that the sender is a member, that every wrap names a current member and (protocol 49) a
// current encryption key of it, and that epoch is the room's current log version; an older epoch
// is accepted only for a chain it already stores (a re-seal answering ClientRequestRoomKey). It
// delivers each stored envelope to the sessions of the accounts its wraps name, and
// ClientFetchRoomKeys returns only the envelopes with a wrap for the requester, so nothing of
// another room or recipient leaks.
//
// Full history (protocol 20, e2ee-design.md 6.6): in an encrypted room whose history
// visibility is Full, a member may forward a chain someone else sent (a RoomKeyForward
// envelope: senderId names the chain's sender, for one current member only, signed by the
// forwarding session under makeRoomKeyForwardAAD) for a chain the server already stores, in any
// epoch. A forward is refused in From join rooms (ROOM_KEY_FORWARD_NOT_ALLOWED_MESSAGE) and
// dropped without an answer when the recipient already has a wrap for that chain. Stored
// forwards carry forwarderId and are fetched and delivered like re-seals. In those rooms
// ClientRequestRoomKey goes to every online member, not only the chain's sender.

// ClientRoomKeyEnvelope: one SenderKey envelope for (roomId, epoch, the sender, chainId), the
// sender being the session's account. Protocol 20: with senderId set (another account), a
// RoomKeyForward envelope of senderId's chain that the session's account forwards. Refused with
// ROOM_KEY_ENVELOPE_INVALID_MESSAGE, ROOM_KEY_OUT_OF_DATE_MESSAGE,
// ROOM_KEY_FORWARD_NOT_ALLOWED_MESSAGE, ROOM_DEVICE_UNKNOWN_MESSAGE or "Not a room member", or
// answered with ServerSealRefused when a wrap is for an outdated key. Only version 3 envelopes are
// accepted (protocol 49).
//
// Protocol 55: logHash is the hash of the log's entry of version epoch, deviceKey the device whose
// chain it is, and signer the session's device, which signed the envelope. With leafHashes
// (envelope_parts.odin) envelope is the core alone, and the wraps follow in ClientEnvelopeWraps.
ClientRoomKeyEnvelopePayload :: struct {
	roomId:     int,
	epoch:      int,
	chainId:    ChainID,
	envelope:   []u8,
	senderId:   int, // Protocol 20: the chain's sender for a RoomKeyForward; 0 for a SenderKey
	logHash:    RoomLogHash,
	deviceKey:  DevicePublicKeyBytes,
	signer:     MessageSigner `cbor_tag:"signer"`,
	leafHashes: []u8,
}

ClientRoomKeyEnvelopePayload_deinit :: proc(payload: ^ClientRoomKeyEnvelopePayload) {
	delete(payload.envelope)
	payload.envelope = nil
	delete(payload.leafHashes)
	payload.leafHashes = nil
}

// One stored envelope. id is the server's row ID, the fetch cursor. senderId is the chain's
// sender. forwarderId (protocol 20) is 0 for a SenderKey envelope, which senderId sealed, and
// the forwarding account for a RoomKeyForward envelope. Protocol 40 (post-quantum design 5.3,
// PQ2): envelope is a version 2 or 3 envelope's core and wrap the recipient's own wrap from it
// (ENVELOPE_V2_WRAP_SIZE or ENVELOPE_V3_WRAP_SIZE bytes); for a version 1 envelope stored before
// protocol 40, envelope is the whole envelope and wrap is empty. Protocol 49: wrapPosition and
// wrapPath lead from a version 3 wrap to the root in the core (common/e2ee.odin; zero and empty
// for older ones, and the path of an only wrap is empty). Protocol 55: logHash, deviceKey and
// signer as in ClientRoomKeyEnvelope; for an envelope from before, logHash is zero, signer empty,
// and deviceKey the sender's account key. The byte strings are owned once decoded.
RoomKeyEnvelope :: struct {
	id:           int,
	roomId:       int,
	epoch:        int,
	senderId:     int,
	chainId:      ChainID,
	envelope:     []u8,
	forwarderId:  int,
	wrap:         []u8,
	wrapPosition: u16,
	wrapPath:     []u8,
	logHash:      RoomLogHash,
	deviceKey:    DevicePublicKeyBytes,
	signer:       MessageSigner `cbor_tag:"signer"`,
}

RoomKeyEnvelope_deinit :: proc(envelope: ^RoomKeyEnvelope) {
	delete(envelope.envelope)
	envelope.envelope = nil
	delete(envelope.wrap)
	envelope.wrap = nil
	delete(envelope.wrapPath)
	envelope.wrapPath = nil
}

// The recipient's part, as the opening procedures take it (borrowed).
RoomKeyEnvelope_ownWrap :: proc(envelope: RoomKeyEnvelope) -> EnvelopeRecipientWrap {
	return {envelope.wrap, int(envelope.wrapPosition), envelope.wrapPath}
}

// ServerRoomKeyEnvelope: a stored envelope, sent live to every session of the devices its wraps
// are for (the sender's own included, which every new chain has a wrap for).
ServerRoomKeyEnvelopePayload :: struct {
	envelope: RoomKeyEnvelope,
}

ServerRoomKeyEnvelopePayload_deinit :: proc(payload: ^ServerRoomKeyEnvelopePayload) {
	RoomKeyEnvelope_deinit(&payload.envelope)
}

// ClientFetchRoomKeys: the room's stored envelopes with a wrap for the requester's device (its
// current key, or one that it named in ClientHeldKeys; protocol 55), with epoch at least sinceEpoch
// and ID above afterId (0 for the first page), oldest first, at most
// ROOM_KEYS_FETCH_MAX_ENVELOPES. For members only ("Not a room member" otherwise, whether the
// room exists or not).
ClientFetchRoomKeysPayload :: struct {
	roomId:     int,
	sinceEpoch: int,
	afterId:    int,
}

// ServerRoomKeys: one page; hasMore when more follow the last one (fetch again after its id).
// upTo (protocol 53): with this page the requester has every envelope up to this ID that is meant
// for it, from sinceEpoch on: the last one's ID when hasMore, otherwise the newest ID that the
// server has given out, and never below afterId.
ServerRoomKeysPayload :: struct {
	roomId:     int,
	sinceEpoch: int,
	afterId:    int,
	envelopes:  [dynamic]RoomKeyEnvelope,
	hasMore:    bool,
	upTo:       int,
}

ServerRoomKeysPayload_deinit :: proc(payload: ^ServerRoomKeysPayload) {
	for &envelope in payload.envelopes {
		RoomKeyEnvelope_deinit(&envelope)
	}
	delete(payload.envelopes)
	payload.envelopes = nil
}

// ClientRequestRoomKey: the requester met a message of senderId's chain chainId in epoch and
// holds no key for it. The server checks that the requester is a member of the encrypted room
// and that it stores an envelope for that chain. In a From join room it relays the request to
// senderId (who must be a member too) as ServerRoomKeyRequest: to the device whose chain it is, or
// if that one is not signed in, to the account's other devices (protocol 55). In a Full history
// room (protocol 20) it goes to every session of every member, so whoever holds the chain can
// forward it. The requester's own device never gets it; its account's other devices do, also for a
// chain of the account's own (protocol 55: senderId may be the requester). Nothing is answered to
// the requester. Each client decides whether to answer from its verified log (room_chains.odin).
ClientRequestRoomKeyPayload :: struct {
	roomId:   int,
	epoch:    int,
	senderId: int,
	chainId:  ChainID,
}

ServerRoomKeyRequestPayload :: struct {
	roomId:      int,
	epoch:       int,
	chainId:     ChainID,
	requesterId: int,
	senderId:    int, // Protocol 20: the chain's sender (the recipient is not always it)
	// Protocol 55: the requester's device, which the answer is sealed for.
	deviceKey:   DevicePublicKeyBytes,
}

ROOM_KEYS_FETCH_MAX_ENVELOPES :: 32

// ClientRejectRoomKeyEnvelope (protocol 34, #78, e2ee-design.md 6.6): the requester's client
// opened envelope envelopeId (a stored envelope with a wrap for the requester, of a chain
// someone else sent) and its chain key did not open a message of that chain, or its wrap did
// not open at all. The server takes the requester off that envelope's wraps in the statement
// that checks it (it deletes the row when the requester was its only recipient, as for every
// forward), so the next forward or re-seal of the chain is stored for the requester and other
// recipients keep theirs. Nothing is answered; at most ROOM_KEY_REJECTS_PER_MINUTE per session
// (ROOM_KEY_REJECT_LIMIT_MESSAGE past it). Protocol 55: only the wraps for keys of the requester's
// device go, its account's other devices keep theirs; and a chain is rejected also when it names
// another device than the messages on it.
ClientRejectRoomKeyEnvelopePayload :: struct {
	envelopeId: int,
}

ROOM_KEY_REJECTS_PER_MINUTE :: 20

// Refusals of sealed room messages and key envelopes (protocol 19), as ServerProtocolError.
ROOM_KEY_OUT_OF_DATE_MESSAGE :: "Room key is out of date"
SEALED_ROOM_MESSAGE_INVALID_MESSAGE :: "Invalid encrypted room message"
ROOM_MESSAGE_DUPLICATE_MESSAGE :: "Duplicate room message"
// Protocol 22 (#90): a plaintext room message without a valid signature.
ROOM_MESSAGE_SIGNATURE_INVALID_MESSAGE :: "Invalid room message signature"
// Protocol 20: a RoomKeyForward envelope in a room whose history is not Full.
ROOM_KEY_FORWARD_NOT_ALLOWED_MESSAGE :: "This room does not share its history with new members"
ROOM_KEY_ENVELOPE_INVALID_MESSAGE :: "Invalid room key envelope"
ROOM_KEY_REQUEST_INVALID_MESSAGE :: "Invalid room key request"
// Protocol 34 (#78): a ClientRejectRoomKeyEnvelope past the session's limit.
ROOM_KEY_REJECT_LIMIT_MESSAGE :: "Too many room key rejections"
// A sealed message to a room that is not encrypted.
SEALED_ROOM_MESSAGE_NOT_ENCRYPTED_MESSAGE :: "This room is not encrypted"

// End-to-end encrypted voice (protocol 21, e2ee-voice-design.md 3-4). Each voice participant
// of an encrypted room makes a random voice key per generation, seals it in a VoiceKey envelope
// (common/e2ee.odin) with one wrap per other member of its verified log's current epoch, and
// sends it as ClientVoiceKey before any frame under it. The router (server/voice.odin) checks
// the envelope's structure, kind and signature against the session's identity key over the
// voice key AAD, that the session is in roomId's voice, and that epoch is the room's current
// log version; it keeps the latest one per participant in memory only (never in the database,
// never forwarded to anyone outside the room's voice), sends it to every other session in the
// room's voice as ServerVoiceKey, and hands each joiner every other participant's current key
// right after its ServerVoiceParticipants with recipientJoined. A refusal is a
// ServerProtocolError (VOICE_KEY_OUT_OF_DATE_MESSAGE for a stale epoch, so the client fetches
// the log and rekeys; VOICE_KEY_INVALID_MESSAGE otherwise); the session stays.
//
// voiceSessionId and envelope are CBOR byte strings; createdAt is the key's creation time
// (Unix seconds, the sender's clock), carried because the AAD binds it and the server checks
// the signature. A decoded payload owns envelope: free it with the *_deinit helper.
//
// Protocol 55 (#86): a wrap for each device of every other member. logHash is the hash of the
// log's entry of version epoch, which the signature covers, and signer the session's device. With
// leafHashes (envelope_parts.odin) envelope is the core alone and the wraps follow in
// ClientEnvelopeWraps; the server passes each on when it comes. Nobody takes a key without a
// logHash: no voice key is older than the call it is for.

ClientVoiceKeyPayload :: struct {
	roomId:         int,
	epoch:          int,
	voiceSessionId: VoiceSessionID,
	generation:     u32,
	createdAt:      i64,
	envelope:       []u8,
	logHash:        RoomLogHash,
	signer:         MessageSigner `cbor_tag:"signer"`,
	leafHashes:     []u8,
}

ClientVoiceKeyPayload_deinit :: proc(payload: ^ClientVoiceKeyPayload) {
	delete(payload.envelope)
	payload.envelope = nil
	delete(payload.leafHashes)
	payload.leafHashes = nil
}

// ServerVoiceKey: senderId's current voice key, to the other sessions in the room's voice.
// Protocol 40 (PQ2): envelope is the envelope's core and wrap the recipient's own wrap (empty when
// the sender sealed none for it, which the client opens as NoWrapForRecipient). Protocol 49:
// wrapPosition and wrapPath as in RoomKeyEnvelope. Protocol 55: logHash and signer as the speaker
// sent them. A key without a wrap may be followed by the same one with it, when the speaker is
// still uploading.
ServerVoiceKeyPayload :: struct {
	roomId:         int,
	senderId:       int,
	epoch:          int,
	voiceSessionId: VoiceSessionID,
	generation:     u32,
	createdAt:      i64,
	envelope:       []u8,
	wrap:           []u8,
	wrapPosition:   u16,
	wrapPath:       []u8,
	logHash:        RoomLogHash,
	signer:         MessageSigner `cbor_tag:"signer"`,
}

ServerVoiceKeyPayload_deinit :: proc(payload: ^ServerVoiceKeyPayload) {
	delete(payload.envelope)
	payload.envelope = nil
	delete(payload.wrap)
	payload.wrap = nil
	delete(payload.wrapPath)
	payload.wrapPath = nil
}

// The recipient's part, as openVoiceKey takes it (borrowed).
ServerVoiceKeyPayload_ownWrap :: proc(payload: ServerVoiceKeyPayload) -> EnvelopeRecipientWrap {
	return {payload.wrap, int(payload.wrapPosition), payload.wrapPath}
}

// ClientRequestVoiceKey: a listener in roomId's voice holds no usable key of senderId's. The
// server passes it to senderId's voice session as ServerVoiceKeyRequest, at most once per
// requester and speaker every VOICE_KEY_REQUEST_INTERVAL_SECONDS, and drops anything else
// silently. The speaker answers by rotating (a new key for every member of its epoch).
ClientRequestVoiceKeyPayload :: struct {
	roomId:   int,
	senderId: int,
}

ServerVoiceKeyRequestPayload :: struct {
	roomId:      int,
	requesterId: int,
}

// ServerSealRefused (protocol 49, forward secrecy design 7.1): the server stored nothing of an
// envelope, because it has a wrap for a key that is not a current encryption key of its account
// (encryptionKeyID). It names what the session sent: a sealed direct message or a sealed edit of
// one by its clientMessageId (the other fields are zero), or a ClientRoomKeyEnvelope by its room,
// epoch and chain (clientMessageId is zero). userIds (owned once decoded, distinct, ascending,
// never empty) are the accounts whose keys are outdated, the sender's own included when it is.
//
// The client fetches their bundles, which it checks against its pins as always, and seals again:
// at most SEAL_TRIES_MAX tries for each message and edit, and for each account in a chain, which
// then goes out without it (never without the sender's own). Voice keys are never refused like
// this: the router keeps them in memory and does not know the accounts' keys.
ServerSealRefusedPayload :: struct {
	clientMessageId: ClientMessageID,
	roomId:          int,
	epoch:           int,
	chainId:         ChainID,
	userIds:         [dynamic]int,
}

ServerSealRefusedPayload_deinit :: proc(payload: ^ServerSealRefusedPayload) {
	delete(payload.userIds)
	payload.userIds = nil
}

// Whether a decoded ServerSealRefused is one a server would send: accounts, and either a message
// or a chain.
sealRefusedPayloadIsValid :: proc(payload: ServerSealRefusedPayload) -> bool {
	if len(payload.userIds) == 0 || len(payload.userIds) > SEALED_ENVELOPE_MAX_WRAPS {
		return false
	}
	for userID, index in payload.userIds {
		if userID <= 0 || (index > 0 && userID <= payload.userIds[index - 1]) {
			return false
		}
	}
	namesMessage := clientMessageIDIsSet(payload.clientMessageId)
	namesChain := payload.roomId > 0 && payload.epoch > 0
	return namesMessage != namesChain
}

// How often a client seals one message or edit, or a chain for one account that the server keeps
// naming, the first time included.
SEAL_TRIES_MAX :: 3

VOICE_KEY_OUT_OF_DATE_MESSAGE :: "Voice key is out of date"
VOICE_KEY_INVALID_MESSAGE :: "Invalid voice key"

// Direct messages are per server, between any two accounts. Since protocol 17 (e2ee-design.md
// 4.5, 4.6) a message is either end-to-end encrypted (an envelope of common/e2ee.odin's binary
// layout, carried as a CBOR byte string and stored byte for byte) or a signed plaintext
// fallback the server can read. Messages from before protocol 17 had no signature; migration 10
// deleted them, and clients never show a direct message without its sender's valid signature
// (#82). Every string, byte string and dynamic array below is an owned CBOR allocation once
// decoded; free it or transfer it, as with room chat. Fixed-size byte fields (client message
// IDs, signatures) decode through CBOR's temporary allocator.

// ClientDirectMessage: the signed plaintext fallback (design 4.6). signature is
// signPlaintextDirectMessage over the server's identity key, both user IDs, clientMessageId and
// content. The server rejects an empty or oversized message, a zero clientMessageId, a missing
// or wrong signature (DIRECT_MESSAGE_SIGNATURE_INVALID_MESSAGE), a clientMessageId the sender
// used before (DIRECT_MESSAGE_DUPLICATE_MESSAGE), a message to the sender's own account, and a
// recipient that does not exist, with ServerProtocolError.
//
// attachments (protocol 27): as in ClientChatMessagePayload, uploaded to this conversation
// (recipientUserId) and not encrypted; with them content may be empty and the signature uses
// the v2 or v3 label.
ClientDirectMessagePayload :: struct {
	recipientUserId: int,
	content:         string, // 1..CHAT_MESSAGE_MAX_BYTES bytes of UTF-8 (0 with attachments)
	clientMessageId: ClientMessageID, // 16 random bytes, never all zero
	signature:       SignatureBytes,
	attachments:     [dynamic]AttachmentRef,
	signer:          MessageSigner `cbor_tag:"signer"`, // Protocol 54
}

ClientDirectMessagePayload_deinit :: proc(payload: ^ClientDirectMessagePayload) {
	wipeAndDeleteString(&payload.content)
	AttachmentRefs_deinit(&payload.attachments)
}

// ClientSealedDirectMessage (protocol 17): an encrypted direct message. envelope is a
// sealDirectMessage envelope (at most SEALED_ENVELOPE_MAX_BYTES) whose AAD names this server,
// the sender, the recipient, both identity keys and clientMessageId. The server checks it with
// verifyDirectMessageEnvelope against the identity keys it knows and refuses anything else with
// SEALED_DIRECT_MESSAGE_INVALID_MESSAGE; duplicates, self-addressed messages and unknown
// recipients are refused as for ClientDirectMessage. Since protocol 49 only a version 3 envelope is
// accepted, and one with a wrap for an outdated key is answered with ServerSealRefused.
//
// attachments (protocol 27): the encrypted files the seal lists, with only blobId and size
// (the stored ciphertext's), for the server's binding; each was uploaded encrypted to this
// conversation.
ClientSealedDirectMessagePayload :: struct {
	recipientUserId: int,
	clientMessageId: ClientMessageID,
	envelope:        []u8,
	attachments:     [dynamic]AttachmentRef,
	// Protocol 54: the device that signed the envelope, and the keys it leaves out on purpose
	// (direct_message_wraps.odin; at most DIRECT_MESSAGE_LEFT_OUT_KEYS_MAX).
	signer:          MessageSigner `cbor_tag:"signer"`,
	leftOutKeys:     [dynamic]EncryptionKeyID,
}

// One persisted direct message. Nicknames are the accounts' current nicknames, joined from
// users when the message is stored or read. timestamp is PostgreSQL timestamptz text.
//
// Protocol 17: an encrypted message has its envelope and an empty content; a plaintext one has
// content, no envelope, and the sender's signature. clientMessageId is the sender's ID for the
// message. (Rows from before protocol 17, with neither, were deleted by migration 10.)
StoredDirectMessage :: struct {
	id:                int, // Stable, increasing, and the history pagination cursor
	senderId:          int,
	senderNickname:    string,
	recipientId:       int,
	recipientNickname: string,
	timestamp:         string,
	content:           string,
	clientMessageId:   ClientMessageID,
	envelope:          []u8,
	signature:         SignatureBytes,
	// Protocol 27: as in StoredChatMessage (plaintext complete, sealed blobId and size only).
	attachments:       [dynamic]AttachmentRef,
	// Protocol 30: as in StoredChatMessage (a sealed edit's sealed bytes are its envelope).
	editCount:         int,
	lastEdit:          MessageEdit,
	deleted:           bool,
	deletion:          MessageDeletion,
	// Protocol 53: this is an encrypted message whose sealed bytes, and those of lastEdit, were
	// left out because the request asked for it (omitSealed).
	sealedOmitted:     bool,
	// Protocol 54: as in StoredChatMessage, and this device's part of an encrypted message
	// (direct_message_wraps.odin); envelope is then the core alone. An older message has its
	// whole envelope and nothing here.
	signer:            MessageSigner `cbor_tag:"signer"`,
	ownWrap:           []u8,
}

// ServerDirectMessage: a stored plaintext message, sent to every authenticated session of
// both the sender and the recipient. The sender sees its own message only through this echo
// (or ServerSealedDirectMessage for an encrypted one), so a client should not append a sent
// message locally. The conversation's peer is recipientId when senderId is the viewer's own
// ID, otherwise senderId. clientMessageId and signature as in StoredDirectMessage.
ServerDirectMessagePayload :: struct {
	id:                int,
	senderId:          int,
	senderNickname:    string,
	recipientId:       int,
	recipientNickname: string,
	timestamp:         string,
	content:           string,
	clientMessageId:   ClientMessageID,
	signature:         SignatureBytes,
	attachments:       [dynamic]AttachmentRef, // Protocol 27
	signer:            MessageSigner `cbor_tag:"signer"`, // Protocol 54
}

// ServerSealedDirectMessage (protocol 17): a stored encrypted message, fanned out like
// ServerDirectMessage. envelope is exactly what the sender sent.
ServerSealedDirectMessagePayload :: struct {
	id:                int,
	senderId:          int,
	senderNickname:    string,
	recipientId:       int,
	recipientNickname: string,
	timestamp:         string,
	clientMessageId:   ClientMessageID,
	envelope:          []u8,
	attachments:       [dynamic]AttachmentRef, // Protocol 27: blobId, size and removed only
	change:            MessageChange, // Protocol 53 (message_sync.odin)
	signer:            MessageSigner `cbor_tag:"signer"`, // Protocol 54
	ownWrap:           []u8,
}

// Refusals of a direct message (protocol 17), as ServerProtocolError messages.
DIRECT_MESSAGE_SIGNATURE_INVALID_MESSAGE :: "Invalid direct message signature"
SEALED_DIRECT_MESSAGE_INVALID_MESSAGE :: "Invalid encrypted direct message"
DIRECT_MESSAGE_DUPLICATE_MESSAGE :: "Duplicate direct message"

ServerDirectMessagePayload_deinit :: proc(payload: ^ServerDirectMessagePayload) {
	delete(payload.senderNickname)
	delete(payload.recipientNickname)
	delete(payload.timestamp)
	wipeAndDeleteString(&payload.content)
	AttachmentRefs_deinit(&payload.attachments)
	payload^ = {}
}

ServerSealedDirectMessagePayload_deinit :: proc(payload: ^ServerSealedDirectMessagePayload) {
	delete(payload.senderNickname)
	delete(payload.recipientNickname)
	delete(payload.timestamp)
	delete(payload.envelope)
	delete(payload.ownWrap)
	AttachmentRefs_deinit(&payload.attachments)
	payload^ = {}
}

ClientSealedDirectMessagePayload_deinit :: proc(payload: ^ClientSealedDirectMessagePayload) {
	delete(payload.envelope)
	payload.envelope = nil
	delete(payload.leftOutKeys)
	payload.leftOutKeys = nil
	AttachmentRefs_deinit(&payload.attachments)
}

// Whether a client message ID is set. The all-zero ID means "none" (messages from before
// protocol 17), so a sender never uses it.
clientMessageIDIsSet :: proc(id: ClientMessageID) -> bool {
	return id != ClientMessageID{}
}

// ClientFetchDirectHistory. Paginated exactly like room history: beforeMessageID 0 asks for
// the newest page, and an older page is requested with the oldest loaded message ID. limit
// must be 1..HISTORY_PAGE_MAX_MESSAGES. peerUserId must be another existing account.
// omitSealed as in ClientFetchRoomHistoryPayload.
ClientFetchDirectHistoryPayload :: struct {
	peerUserId:      int,
	beforeMessageID: int,
	limit:           int,
	omitSealed:      bool,
}

// ServerDirectHistory: messages in both directions between the requester and peerUserId,
// oldest first. hasOlder is true when messages older than messages[0] exist.
ServerDirectHistoryPayload :: struct {
	peerUserId: int,
	messages:   [dynamic]StoredDirectMessage,
	hasOlder:   bool,
}

// ClientUserList: no fields.
ClientListUsersPayload :: struct {}

// What the server holds of an account's encryption key bundle (UserSummary.encryptionKey,
// protocol 43, #260). The values are pinned in protocol_test.odin; a client reads one it does
// not know as None.
EncryptionKeyStatus :: enum u8 {
	None     = 0, // No bundle: the account never published one
	Outdated = 1, // Only a version 1 bundle: its client has not signed in since protocol 39
	Current  = 2, // A version 2 bundle, which ClientFetchUserKeys returns
}

UserSummary :: struct {
	id:       int,
	nickname: string,
	isOnline: bool, // At least one authenticated session for this account is connected
	// Protocol 14: whether the account holds the admin role, and whether it is banned. Every
	// account sees them; banned accounts stay listed because history names them.
	isAdmin:  bool,
	isBanned: bool,
	// Protocol 16 (e2ee-design.md 3.2): the account's identity key (users.public_key; all zeros
	// for an account that has none, such as a seeded keyless account), and what the server holds
	// of its encryption key bundle (protocol 43; a hasEncryptionKey bool before). A client
	// compares identityPublicKey with its pin and never trusts it on its own; bundles are fetched
	// with ClientFetchUserKeys. ServerUserPresence carries neither, so a directory entry added
	// from presence has zeros until the next list.
	identityPublicKey: IdentityPublicKeyBytes,
	encryptionKey:     EncryptionKeyStatus,
	// Protocol 23 (#95): the IDs of every role the account holds, the built-in admin role
	// included, ascending. Owned once decoded (UserSummary_deinit). ServerUserPresence carries
	// none.
	roleIds:           [dynamic]int,
	// Protocol 25 (#43, plan D11): whether the account is restricted. Restricted accounts see
	// only accounts they share a room with (plus admins), and are seen only by those, admins
	// and approvers (D17).
	isRestricted:      bool,
}

// Frees a UserSummary's owned fields: the nickname and roleIds.
UserSummary_deinit :: proc(user: ^UserSummary) {
	delete(user.nickname)
	user.nickname = ""
	delete(user.roleIds)
	user.roleIds = nil
}

// A deep copy of user, allocated with allocator.
UserSummary_clone :: proc(user: UserSummary, allocator := context.allocator) -> UserSummary {
	copy := user
	copy.nickname = strings.clone(user.nickname, allocator)
	copy.roleIds = make([dynamic]int, len(user.roleIds), allocator)
	for roleID, index in user.roleIds {
		copy.roleIds[index] = roleID
	}
	return copy
}

// ServerUserList: every account on the server, the requester included, ordered by nickname.
ServerUserListPayload :: struct {
	users: [dynamic]UserSummary,
}

// ClientListDirectConversations: no fields.
ClientListDirectConversationsPayload :: struct {}

// The latest message of one conversation, from the requester's point of view.
DirectConversationSummary :: struct {
	peerUserId:    int,
	peerNickname:  string,
	lastMessageID: int,
	lastSenderId:  int, // Either the requester's ID or peerUserId
	lastTimestamp: string,
	lastContent:   string,
	// Protocol 17: the latest message's client message ID, envelope (owned; empty for a
	// plaintext message, whose lastContent is set) and signature, as in StoredDirectMessage,
	// so the client can open or verify the preview.
	lastClientMessageId: ClientMessageID,
	lastEnvelope:        []u8,
	lastSignature:       SignatureBytes,
	// Protocol 27: the latest message's attachments, as in StoredDirectMessage, so a plaintext
	// preview's signature can be checked. Owned.
	lastAttachments:     [dynamic]AttachmentRef,
	// Protocol 30: the latest message's edits and tombstone, as in StoredDirectMessage, so the
	// preview shows its latest version or that it was deleted. Owned.
	lastEditCount:       int,
	lastEdit:            MessageEdit,
	lastDeleted:         bool,
	lastDeletion:        MessageDeletion,
	// Protocol 54: the latest message's signer and this device's wrap, as in StoredDirectMessage.
	lastSigner:          MessageSigner `cbor_tag:"signer"`,
	lastOwnWrap:         []u8,
	// Read state (protocol 11): the newest message ID the requester marked read in this
	// conversation (0 when never), and the peer's messages after it, capped at
	// UNREAD_COUNT_CAP. Without a marker every message from the peer is unread.
	lastReadMessageId: int,
	unreadCount:       int,
}

// ServerDirectConversations: the requester's conversations, most recent first, at most
// DIRECT_CONVERSATIONS_MAX of them.
ServerDirectConversationsPayload :: struct {
	conversations: [dynamic]DirectConversationSummary,
}

// ServerUserPresence: sent to every other authenticated session when an account's first
// session authenticates (isOnline true) and when its last authenticated session ends
// (isOnline false). Additional sessions of an already online account send nothing.
ServerUserPresencePayload :: struct {
	userId:   int,
	nickname: string,
	isOnline: bool,
}

// Voice control payloads (protocol 10, voice-rooms-design.md 3.4). Since protocol 13 an
// account has at most one voice session: a join from one of its sessions ends the voice
// session of any other (ServerVoiceLeft "joined voice on another device"), so a participant
// list names each user once.

// ClientJoinVoice: join roomId's voice session, leaving any other one this session is in.
// The server checks room membership and answers with ServerVoiceParticipants (which lists the
// joiner) or ServerVoiceJoinRejected.
//
// rejoin (protocol 13) is false for a join the user asked for, which takes voice over from the
// account's other sessions, and true for the client's automatic re-join after a reconnect, which
// may replace only a session of the same device (a stale one the server has not timed out yet) and
// is refused with "voice is active on another device" otherwise. A device is the key that a session
// signed in with (protocol 57).
ClientJoinVoicePayload :: struct {
	roomId:   int,
	muted:    bool,
	deafened: bool,
	rejoin:   bool,
}

// ClientLeaveVoice: leave the current voice session. It carries no fields; the server knows
// which room the session is in.
ClientLeaveVoicePayload :: struct {}

// ClientVoiceState: mute or deafen changed while joined. A client without a microphone says that
// it is muted (#320).
ClientVoiceStatePayload :: struct {
	muted:    bool,
	deafened: bool,
}

// One voice session in a room. nickname is owned.
VoiceParticipant :: struct {
	userId:   int,
	nickname: string,
	muted:    bool,
	deafened: bool,
}

// ServerVoiceParticipants: the full participant set of roomId, never a delta. Sent to every
// live session of every room member whenever the set or any participant's state changes, and
// to a joiner as the join acknowledgement. participants and each nickname are owned.
ServerVoiceParticipantsPayload :: struct {
	roomId:          int,
	participants:    [dynamic]VoiceParticipant,
	// Whether the session receiving this message is itself in roomId's voice (protocol 12).
	// The server sets it per recipient session. Participants carry user IDs, not sessions, so
	// without it a client could not tell the acknowledgement of its own join from a list that
	// names the same account on another device, or one sent before the server processed the
	// join; it completes a join only on a list with this set.
	recipientJoined: bool,
}

// ServerVoiceJoinRejected: a ClientJoinVoice for roomId was refused. reason is owned and
// meant for people ("not a room member", "voice room is full", "voice is disabled").
ServerVoiceJoinRejectedPayload :: struct {
	roomId: int,
	reason: string,
}

// ServerVoiceLeft: the server removed this session from roomId's voice session: removed from
// the room, the room was deleted, the session joined another room, or another session of the
// account joined voice (protocol 13, "joined voice on another device"). reason is owned.
ServerVoiceLeftPayload :: struct {
	roomId: int,
	reason: string,
}

// Frees what a VoiceParticipant owns and clears it.
VoiceParticipant_deinit :: proc(participant: ^VoiceParticipant) {
	delete(participant.nickname)
	participant.nickname = ""
}

// Frees every participant and the array, and clears the payload.
ServerVoiceParticipantsPayload_deinit :: proc(payload: ^ServerVoiceParticipantsPayload) {
	for &participant in payload.participants {
		VoiceParticipant_deinit(&participant)
	}
	delete(payload.participants)
	payload.participants = nil
}

ServerVoiceJoinRejectedPayload_deinit :: proc(payload: ^ServerVoiceJoinRejectedPayload) {
	delete(payload.reason)
	payload.reason = ""
}

ServerVoiceLeftPayload_deinit :: proc(payload: ^ServerVoiceLeftPayload) {
	delete(payload.reason)
	payload.reason = ""
}

// Read state (protocol 11). The server keeps one read marker per user and room and per user
// and direct conversation, so unread counts survive a restart and follow the account to
// every device. Clients and servers must be rebuilt together: older peers do not know these
// members or the read-state fields of RoomSummary and DirectConversationSummary.
ReadMarkerKind :: enum u8 {
	Room   = 0, // conversationId is a room ID
	Direct = 1, // conversationId is the peer's user ID
}

// ClientMarkRead: the requester has read the conversation up to messageId (> 0). Markers
// only move forward, and the server clamps messageId to the newest message the conversation
// holds. A room needs membership and a direct conversation an existing peer that is not the
// requester; anything else is refused with ServerProtocolError ("Not a room member", "Unknown
// user") and the session stays up.
ClientMarkReadPayload :: struct {
	kind:           ReadMarkerKind,
	conversationId: int,
	messageId:      int,
}

// ServerReadMarker: the requester's marker moved. Sent to every authenticated session of that
// account, the one that asked included, so reading on one device clears the badge on the
// others. A mark-read that moves nothing sends nothing. unreadCount is counted after the
// move, like the list payloads count it.
ServerReadMarkerPayload :: struct {
	kind:              ReadMarkerKind,
	conversationId:    int,
	lastReadMessageId: int,
	unreadCount:       int,
}

// Admin actions on accounts (protocol 14). The server checks the requester's right in the
// database in the same statement as the change. Granting and revoking admin (and restricting,
// protocol 25) need the admin role. Since protocol 47 (#113) kick, ban and unban, and rename
// (and since protocol 58 stopping video, which goes by the rules of a kick)
// need KickMembers, BanMembers or RenameMembers, and, for an account that is not an admin, a
// rank above the target's: an account's rank is its highest role (RoleSummary.position), and an
// account without roles ranks below every role. Refusals are ServerProtocolError with a sentence
// for people, and the session stays up:
//
// - "Admin permission required", or "You do not have permission to ...": the requester lacks the
//   right.
// - "Unknown user": no account has userId, or (protocol 47, not for admins) the requester may
//   not see it (D17).
// - The target ranks as high as the requester or higher; anyone's own account.
// - A ban without a reason by an account that is not an admin.
// - The requester as the target of a kick, a ban, or a role revoke (renaming yourself is
//   allowed), another admin as the target of a kick or a ban (revoke the role first), a
//   revoke that would leave the server without an admin, making a banned account an admin,
//   and a rename to a name another account holds.
//
// A success answers the requester with ServerAdminActionResult and is written to the moderation
// log (moderation.odin). A role change, a ban or unban,
// and a rename that changed something send ServerUserUpdated (the account's full UserSummary)
// to every authenticated session, and a role change or rename sends ServerAccountUpdated to
// every session of the target account.

// Which admin action a ServerAdminActionResult answers. An unban is a Ban with banned false.
AdminAction :: enum u8 {
	SetRole      = 0,
	Rename       = 1,
	Kick         = 2,
	Ban          = 3,
	// Protocol 23 (#95): role management.
	SaveRole     = 4,
	DeleteRole   = 5,
	SetUserRoles = 6,
	// Protocol 25 (#43): registration.
	RevokeInvite        = 7,
	SetRegistrationMode = 8,
	DecideRegistration  = 9,
	SetRestricted       = 10,
	// Protocol 28 (attachments F3): ClientAdminRemoveAttachment.
	RemoveAttachment    = 11,
	// Protocol 35 (#196): ClientAdminTruncateRoomLog.
	TruncateRoomLog     = 12,
	// Protocol 36 (#89): ClientAdminSetVideoSettings.
	SetVideoSettings    = 13,
	// Protocol 47 (#113): ClientAdminMoveRole.
	MoveRole            = 14,
	// Protocol 58 (#230): ClientAdminStopVideo.
	StopVideo           = 15,
	// Protocol 62 (#467): ClientAdminReplaceAccount, which ServerAdminReplacedAccount answers and
	// no ServerAdminActionResult.
	ReplaceAccount      = 16,
}

// ClientAdminSetRole: grant (isAdmin true) or revoke the admin role.
ClientAdminSetRolePayload :: struct {
	userId:  int,
	isAdmin: bool,
}

// ClientAdminRenameUser: renames the account and sets its nickname lock. nickname is
// NICKNAME_MIN_BYTES..NICKNAME_MAX_BYTES bytes, or empty to keep the name and change only the
// lock. While locked, a sign-in keeps the account's name whatever the client asks for, so the
// next connection does not undo the rename; with locked false the account's user can change it.
// nickname is owned once decoded.
ClientAdminRenameUserPayload :: struct {
	userId:   int,
	nickname: string,
	locked:   bool,
}

// ClientAdminKickUser: ends every session of the account with ServerSessionEnded{Kicked}. It
// can sign in again at once; its client waits until the user asks. reason is optional
// (adminReasonIsValid) and owned once decoded.
ClientAdminKickUserPayload :: struct {
	userId: int,
	reason: string,
}

// ClientAdminStopVideo (protocol 58, #230): ends every stream the account sends, camera and screen,
// and refuses it new ones for VIDEO_STOP_BLOCK_MINUTES, in every room and from every device of the
// account. Voice and chat go on. Who may do it to whom, the limit and the reason are a kick's. The
// answer is the same whether the account was sharing or not, so it tells nobody of streams in rooms
// they do not see. The sender hears the reason in ServerVideoStreamEnded; a start meanwhile is
// refused with ServerVideoStartRejected. reason is owned once decoded.
ClientAdminStopVideoPayload :: struct {
	userId: int,
	reason: string,
}

// ClientAdminBanUser: banned true bans the account (users.banned_at, users.ban_reason), ends
// every session of it with ServerSessionEnded{Banned}, and refuses its sign-in with
// ServerAuthFailure "This account is banned from this server" (plus ": reason" when set).
// banned false lifts the ban. On an Open server a banned person can still connect with a new
// key as a new account; registration (protocol 25) closes that. reason is owned once decoded.
//
// Protocol 32 (#72): a ban (also of an account already banned) removes the account from every
// encrypted room it is a member of, in the ban's transaction; an unban adds it back to none.
//
// Protocol 47 (#113): a ban by an account that is not an admin needs a reason that shows
// something (reasonNormalized). An unban's reason is optional and only logged.
ClientAdminBanUserPayload :: struct {
	userId: int,
	banned: bool,
	reason: string,
}

// ServerAdminActionResult: the requester's action succeeded. message is a sentence for people
// and owned once decoded. roleId (protocol 23) names the role a SaveRole, DeleteRole or
// (protocol 47) MoveRole acted on (a created role's new ID); userId is 0 for them.
//
// Protocol 25: inviteId names the code a RevokeInvite revoked and requestId the request a
// DecideRegistration decided; userId is the target of SetRestricted.
//
// Protocol 28: blobId names the attachment a RemoveAttachment removed, and userId its owner.
//
// Protocol 32 (#72): a ban also removes the account from every encrypted room it is a member
// of (the server's unsigned Remove in each room's log, in the ban's transaction).
// failedRoomIds (owned once decoded, ascending) names the encrypted rooms whose member log it
// could not change (a damaged log, or a room another connection held locked); the ban still
// applies, and an admin deals with those rooms by hand (protocol 35: ClientAdminRoomLogStatus
// and ClientAdminTruncateRoomLog). Empty for every other action.
//
// Protocol 35 (#196): roomId names the room a TruncateRoomLog repaired; 0 otherwise.
ServerAdminActionResultPayload :: struct {
	action:        AdminAction,
	userId:        int,
	message:       string,
	roleId:        int,
	inviteId:      int,
	requestId:     int,
	blobId:        AttachmentBlobID,
	failedRoomIds: [dynamic]int,
	roomId:        int,
}

// ServerUserUpdated: an account's directory entry changed (role, ban, or an admin rename), to
// every authenticated session. user.nickname is owned once decoded.
ServerUserUpdatedPayload :: struct {
	user: UserSummary,
}

// ServerAccountUpdated: the receiving session's own account changed role or name (#41), to
// every session of that account. nickname is owned once decoded. Protocol 23 (#95): permissions
// is the account's effective set after the change; it is also sent when only that set changed
// (a role granted or taken away, a held role edited or deleted).
//
// Protocol 25: isRestricted is the account's restriction after the change (an admin set or
// lifted it with ClientAdminSetRestricted).
ServerAccountUpdatedPayload :: struct {
	isAdmin:        bool,
	nickname:       string,
	nicknameLocked: bool,
	permissions:    ServerPermissions,
	isRestricted:   bool,
}

// Roles and server permissions (protocol 23, #95, plan 2026-11-18 D1-D4).
//
// A server permission is a fixed bit: there are no custom names, and its value is its bit
// number in ServerPermissions (a u64 on the wire and server_roles.permissions BIGINT in the
// database), pinned in protocol_test.odin. Never renumber them; add new ones at the end.
// An account's effective permissions are the union of its roles' permissions; the built-in
// admin role holds every permission. Only SERVER_PERMISSIONS_ASSIGNABLE may be given to other
// roles; the rest stay with admin (D2).
//
// Kick, ban, rename and role management have had their bits since protocol 23, for admins only.
// Protocol 47 (#113) made them assignable; what they allow is limited by rank (RoleSummary).
ServerPermission :: enum u8 {
	ManageRooms          = 0, // Create, edit and delete rooms
	ManageRoomMembers    = 1, // Add and remove members of invite rooms, see every room
	CreateInvites        = 2, // Create invite codes (registration, G1)
	ApproveRegistrations = 3, // Accept or decline sign-up requests (registration, G1)
	ManageRoles          = 4, // Create, edit, delete, move and give roles below one's own rank
	ManageRegistration   = 5, // Admin only: change the registration mode (G1)
	KickMembers          = 6, // Kick accounts one outranks
	BanMembers           = 7, // Ban (with a reason) and unban accounts one outranks
	RenameMembers        = 8, // Rename accounts one outranks and lock their names
	// Protocol 45 (#154): RoomPermission.ManageMessages in every room the account is a member of.
	ManageMessages       = 9,
}

ServerPermissions :: bit_set[ServerPermission;u64]

SERVER_PERMISSIONS_ALL :: ServerPermissions {
	.ManageRooms,
	.ManageRoomMembers,
	.CreateInvites,
	.ApproveRegistrations,
	.ManageRoles,
	.ManageRegistration,
	.KickMembers,
	.BanMembers,
	.RenameMembers,
	.ManageMessages,
}

// The permissions a role other than admin may hold.
SERVER_PERMISSIONS_ASSIGNABLE :: ServerPermissions {
	.ManageRooms,
	.ManageRoomMembers,
	.CreateInvites,
	.ApproveRegistrations,
	.ManageRoles,
	.KickMembers,
	.BanMembers,
	.RenameMembers,
	.ManageMessages,
}

// The name of the built-in role (server_roles.builtin). It cannot be renamed, deleted or given
// fewer permissions, and every admin guard is keyed to it.
ADMIN_ROLE_NAME :: "admin"
// Role names are ROLE_NAME_MIN_BYTES..ROLE_NAME_MAX_BYTES bytes of UTF-8 with at least
// ROLE_NAME_MIN_BYTES characters (server_roles.name is VARCHAR(32), 3..32 characters).
ROLE_NAME_MIN_BYTES :: 3
ROLE_NAME_MAX_BYTES :: 32
// Most roles a server keeps, the built-in admin role included; also the most role IDs a
// ClientAdminSetUserRoles may name.
SERVER_ROLES_MAX :: 32

// The set a database mask stands for: bits outside SERVER_PERMISSIONS_ALL are dropped, so a
// mask of -1 (what the database reports for an admin) is every permission.
serverPermissionsFromMask :: proc(mask: i64) -> ServerPermissions {
	return transmute(ServerPermissions)u64(mask) & SERVER_PERMISSIONS_ALL
}

// The database mask of a set.
serverPermissionsMask :: proc(permissions: ServerPermissions) -> i64 {
	return i64(transmute(u64)permissions)
}

// Whether name may be a role's name: ROLE_NAME_MIN_BYTES..ROLE_NAME_MAX_BYTES bytes, at least
// ROLE_NAME_MIN_BYTES characters, and clear (nameIsClear).
roleNameIsValid :: proc(name: string) -> bool {
	if len(name) < ROLE_NAME_MIN_BYTES || len(name) > ROLE_NAME_MAX_BYTES {
		return false
	}
	return utf8.rune_count_in_string(name) >= ROLE_NAME_MIN_BYTES && nameIsClear(name)
}

// One role. builtin is true only for admin, whose permissions read as SERVER_PERMISSIONS_ALL.
// name is owned once decoded.
//
// position orders the list, ascending, and since protocol 47 (#113) it is the role's rank: the
// smaller, the higher. admin is always 0 and no two roles share a position; the numbers between
// say nothing. An account ranks by its highest role, ACCOUNT_RANK_NONE without one, and acts
// only on accounts that rank strictly below it (admins on everyone, with their own guards).
RoleSummary :: struct {
	id:          int,
	name:        string,
	permissions: ServerPermissions,
	builtin:     bool,
	position:    int,
}

// The rank of an account without roles: below every role.
ACCOUNT_RANK_NONE :: 2147483647

RoleSummary_deinit :: proc(role: ^RoleSummary) {
	delete(role.name)
	role.name = ""
}

RoleSummary_clone :: proc(role: RoleSummary, allocator := context.allocator) -> RoleSummary {
	copy := role
	copy.name = strings.clone(role.name, allocator)
	return copy
}

// ClientAdminListRoles: no fields. Any authenticated account may list the roles (their names
// show next to accounts); only admins and holders of ManageRoles change them.
//
// Protocol 47 (#113): what a holder of ManageRoles who is not an admin may do. The server decides
// in the statement that makes the change.
//
// - Only roles strictly below its own rank, and only on accounts strictly below it, never its
//   own.
// - It adds to a role, or takes from it, only permissions it holds itself, and gives a role
//   only when it has everything the role gives: its server permissions, its room permissions,
//   and the Role rooms it opens. What one could not put back, one cannot take apart either, so
//   deleting a role needs the same.
// - It changes nothing for anyone who ranks as high as itself or higher: an edit that would
//   change what such a holder may do, and the deletion of a role such an account holds, are
//   refused.
ClientAdminListRolesPayload :: struct {}

// ServerRoleList: every role, highest first. The answer to ClientAdminListRoles, and since
// protocol 47 sent to every authenticated session when a role was moved. Owned once decoded.
ServerRoleListPayload :: struct {
	roles: [dynamic]RoleSummary,
}

// ClientAdminSaveRole: ManageRoles. roleId 0 creates a role, which ranks below every other;
// another ID edits that role, which keeps its place. permissions must be a subset of
// SERVER_PERMISSIONS_ASSIGNABLE, except for the built-in admin role, whose name and
// SERVER_PERMISSIONS_ALL must be sent unchanged. name is owned once decoded.
ClientAdminSaveRolePayload :: struct {
	roleId:      int,
	name:        string,
	permissions: ServerPermissions,
}

// ClientAdminMoveRole (protocol 47): ManageRoles. Puts roleId directly below belowRoleId; the
// admin role's ID puts it at the top. admin itself never moves. Named by a neighbour and not by
// a number, so that a move means the same when the order changed meanwhile. Answered by
// ServerAdminActionResult{MoveRole, roleId}, and ServerRoleList to everyone when the order
// changed.
ClientAdminMoveRolePayload :: struct {
	roleId:      int,
	belowRoleId: int,
}

// ClientAdminDeleteRole: ManageRoles; the built-in admin role cannot be deleted. The role's
// holders lose it.
ClientAdminDeleteRolePayload :: struct {
	roleId: int,
}

// ClientAdminSetUserRoles: ManageRoles. roleIds (distinct, at most SERVER_ROLES_MAX, owned once
// decoded) becomes every role of the account other than admin, which ClientAdminSetRole grants
// and revokes.
ClientAdminSetUserRolesPayload :: struct {
	userId:  int,
	roleIds: [dynamic]int,
}

// ServerRoleUpdated: a role was created or edited, to every authenticated session. role.name is
// owned once decoded.
ServerRoleUpdatedPayload :: struct {
	role: RoleSummary,
}

// ServerRoleDeleted: a role was deleted, to every authenticated session. Every account that held
// it no longer does; no ServerUserUpdated follows for them, so clients drop roleId from their
// directory entries themselves.
ServerRoleDeletedPayload :: struct {
	roleId: int,
}

ServerRoleListPayload_deinit :: proc(payload: ^ServerRoleListPayload) {
	for &role in payload.roles {
		RoleSummary_deinit(&role)
	}
	delete(payload.roles)
	payload.roles = nil
}

ClientAdminSaveRolePayload_deinit :: proc(payload: ^ClientAdminSaveRolePayload) {
	delete(payload.name)
	payload.name = ""
}

ClientAdminSetUserRolesPayload_deinit :: proc(payload: ^ClientAdminSetUserRolesPayload) {
	delete(payload.roleIds)
	payload.roleIds = nil
}

ServerRoleUpdatedPayload_deinit :: proc(payload: ^ServerRoleUpdatedPayload) {
	RoleSummary_deinit(&payload.role)
}

// Why the server ended a session.
SessionEndedKind :: enum u8 {
	Kicked = 0,
	Banned = 1,
}

// ServerSessionEnded: sent right before the server disconnects the session. A client treats it
// as a failure that retrying cannot fix until the user asks to connect again. reason is the
// admin's reason (may be empty) and owned once decoded.
ServerSessionEndedPayload :: struct {
	kind:   SessionEndedKind,
	reason: string,
}

// Account encryption keys (protocol 16, e2ee-design.md 2.2, 3.1-3.4). The bundle's signed bytes
// are makeEncryptionKeyBundleV2SignedBytes in e2ee.odin (version 2 since protocol 39,
// docs/plan/2026-12-04-post-quantum.md 4.2: an ML-KEM-768 key next to the X25519 key); every
// key is a fixed-size CBOR byte string.

// ClientPublishEncryptionKey: this profile's encryption key bundle, sent once per session after
// ServerAuthSuccess. The server verifies the signature against the session's identity key and
// stores it in user_encryption_keys: an identical bundle is a no-op, a different valid one
// replaces it and every authenticated session gets ServerUserKeyChanged. A bundle that does not
// verify is refused with ServerProtocolError ENCRYPTION_KEY_INVALID_MESSAGE, and so (protocol
// 39) is a bundle whose kemAlgorithm is not MLKEM768 or whose ML-KEM key fails its encoding
// check.
//
// Protocol 50 (#86): the bundle is version 3 (DeviceKeyBundle), signed by the session's device
// for this server, and deviceLists names the account's newest lists. The server refuses one whose
// lists it does not know or that do not contain every removal it knows
// (ENCRYPTION_KEY_LISTS_MESSAGE), a key that another active device of the account has
// (ENCRYPTION_KEY_OTHER_DEVICE_MESSAGE; the client makes a new one), and other keys than the
// device has that are not newer by createdAt (ENCRYPTION_KEY_OLDER_MESSAGE).
ClientPublishEncryptionKeyPayload :: struct {
	encryptionPublicKey: EncryptionPublicKeyBytes,
	createdAt:           u64, // Unix seconds
	signature:           SignatureBytes,
	kemAlgorithm:        KEMAlgorithm, // protocol 39: MLKEM768
	kemPublicKey:        KEMPublicKeyBytes, // protocol 39: the ML-KEM-768 encapsulation key
	deviceLists:         DeviceListNames, // protocol 50
}

// ClientFetchUserKeys: 1..USER_KEYS_FETCH_MAX positive, distinct account IDs. userIds is owned
// once decoded (ClientFetchUserKeysPayload_deinit). Anything else is refused with
// ServerProtocolError USER_KEYS_INVALID_REQUEST_MESSAGE.
ClientFetchUserKeysPayload :: struct {
	userIds: [dynamic]int,
}

// One device's bundle. identityPublicKey is the account's key (users.public_key), which the client
// also compares with its pin. Always with an ML-KEM key since protocol 39 (kemAlgorithm MLKEM768).
//
// Protocol 50 (#86): bundleVersion says who signed. KEY_BUNDLE_VERSION_ACCOUNT (2) is the account
// key alone, from a client before protocol 50; deviceTag and deviceLists are zero then.
// KEY_BUNDLE_VERSION_DEVICE (3) is the device that deviceTag names, and deviceLists are the lists
// it knew. checkUserKeyBundle checks both.
UserKeyBundle :: struct {
	userId:              int,
	identityPublicKey:   IdentityPublicKeyBytes,
	encryptionPublicKey: EncryptionPublicKeyBytes,
	createdAt:           u64,
	signature:           SignatureBytes,
	kemAlgorithm:        KEMAlgorithm,
	kemPublicKey:        KEMPublicKeyBytes,
	bundleVersion:       u8,
	deviceTag:           DeviceTag,
	deviceLists:         DeviceListNames,
}

// ServerUserKeys: the bundles of the requested accounts that have one, and missingUserIds, the
// requested accounts that have none (unknown accounts, and accounts the requester may not see,
// included), so the client can tell "not set up yet" and "the server is not providing it"
// (design 4.6) from an answer that is still on its way. outdatedUserIds (protocol 43, #260;
// among the missing before) are the accounts whose stored bundle is version 1, without an ML-KEM
// key: nothing can be encrypted to them until their client publishes a version 2 bundle (PQ1).
// Every requested ID is in exactly one of the three. All arrays are owned once decoded
// (ServerUserKeysPayload_deinit).
//
// Protocol 50 (#86): an account has a bundle for each device that counts (activeDevices) and has
// published one. deviceLists holds, for every requested account that the requester may see and
// that has lists, those that its bundles name and its newest ones, at most
// DEVICE_LISTS_SERVED_MAX, also for an account without a bundle.
ServerUserKeysPayload :: struct {
	keys:            [dynamic]UserKeyBundle,
	missingUserIds:  [dynamic]int,
	outdatedUserIds: [dynamic]int,
	deviceLists:     [dynamic]UserDeviceList,
}

// ClientFetchUserKeyDigests (protocol 43, #259): the digests of 1..USER_KEYS_FETCH_MAX positive,
// distinct accounts' bundles, under the rules, the visibility and the refusal of
// ClientFetchUserKeys. A client asks for its pinned accounts at sign-in and fetches only the
// bundles that differ. userIds is owned once decoded (ClientFetchUserKeyDigestsPayload_deinit).
ClientFetchUserKeyDigestsPayload :: struct {
	userIds: [dynamic]int,
}

// One account's devices and bundles by name: accountKeyDigest over what the server has of it. Not
// signed, so it never changes a pin; a client only decides from it whether to fetch the bundles
// and lists themselves. (Before protocol 50 it was the digest of the account's one bundle.)
UserKeyDigest :: struct {
	userId: int,
	digest: EncryptionKeyBundleDigest,
}

// ServerUserKeyDigests: the answer. digests holds the accounts ServerUserKeys would return a
// bundle or (protocol 50) a device list for, and the other two lists the rest. All arrays are
// owned once decoded (ServerUserKeyDigestsPayload_deinit).
ServerUserKeyDigestsPayload :: struct {
	digests:         [dynamic]UserKeyDigest,
	missingUserIds:  [dynamic]int,
	outdatedUserIds: [dynamic]int,
}

// ServerUserKeyChanged: an account stored a bundle it did not have before (a first publish or
// a replacement), to every authenticated session. No owned fields.
ServerUserKeyChangedPayload :: struct {
	bundle: UserKeyBundle,
}

ENCRYPTION_KEY_INVALID_MESSAGE :: "Invalid encryption key"
// Protocol 49: a device changed its bundle more often than its allowance. Publishing the bundle
// the server has costs nothing. The client tries again after ENCRYPTION_KEY_RETRY_SECONDS.
ENCRYPTION_KEY_RATE_MESSAGE :: "Too many encryption key changes; try again in a minute"
ENCRYPTION_KEY_CHANGES_MAX :: 10
ENCRYPTION_KEY_RETRY_SECONDS :: 60
// Protocol 50 (#86). Two active devices of an account never have the same key, or one wrap would be
// for both.
ENCRYPTION_KEY_OTHER_DEVICE_MESSAGE :: "This encryption key belongs to another device"
// The bundle names no device list although the account has some, one that the server does not have,
// or only lists from before a removal. The client brings its lists, fetches the account's newest
// ones and signs again.
ENCRYPTION_KEY_LISTS_MESSAGE :: "This encryption key does not name the newest device lists"
// The server has other keys of this device that are not older: an old copy of the profile, or a
// clock that went back. Contacts would refuse them. The client signs its keys again as of now, once
// a session, and tells the user (State_e2eePublishAsNewer).
ENCRYPTION_KEY_OLDER_MESSAGE :: "This device has a newer encryption key on this server"
USER_KEYS_INVALID_REQUEST_MESSAGE :: "Invalid user key request"

ClientFetchUserKeysPayload_deinit :: proc(payload: ^ClientFetchUserKeysPayload) {
	delete(payload.userIds)
	payload.userIds = nil
}

ServerUserKeysPayload_deinit :: proc(payload: ^ServerUserKeysPayload) {
	userDeviceListsDelete(&payload.deviceLists)
	delete(payload.keys)
	delete(payload.missingUserIds)
	delete(payload.outdatedUserIds)
	payload^ = {}
}

ClientFetchUserKeyDigestsPayload_deinit :: proc(payload: ^ClientFetchUserKeyDigestsPayload) {
	delete(payload.userIds)
	payload.userIds = nil
}

ServerUserKeyDigestsPayload_deinit :: proc(payload: ^ServerUserKeyDigestsPayload) {
	delete(payload.digests)
	delete(payload.missingUserIds)
	delete(payload.outdatedUserIds)
	payload^ = {}
}

// The digest of an account that has no list, only its account key as a device and this bundle, as
// ServerUserKeyDigests carries it.
UserKeyBundle_digest :: proc(bundle: UserKeyBundle) -> UserKeyDigest {
	digest := encryptionKeyBundleDigest(
		bundle.identityPublicKey,
		bundle.encryptionPublicKey,
		bundle.kemAlgorithm,
		kemPublicKeyDigest(bundle.kemPublicKey),
		bundle.createdAt,
	)
	deviceKey := DevicePublicKeyBytes(bundle.identityPublicKey)
	return UserKeyDigest {
		userId = bundle.userId,
		digest = accountKeyDigest(
			bundle.identityPublicKey,
			nil,
			{DeviceBundleDigest{deviceKey = deviceKey, digest = digest}},
		),
	}
}

// The bundle as e2ee.odin's verifier takes it.
UserKeyBundle_toEncryptionKeyBundle :: proc(bundle: UserKeyBundle) -> EncryptionKeyBundle {
	return EncryptionKeyBundle {
		identityPublicKey = bundle.identityPublicKey,
		encryptionPublicKey = bundle.encryptionPublicKey,
		kemAlgorithm = bundle.kemAlgorithm,
		kemPublicKey = bundle.kemPublicKey,
		createdAt = bundle.createdAt,
		signature = bundle.signature,
	}
}

// A signed bundle as ServerUserKeys carries it for userID.
UserKeyBundle_fromEncryptionKeyBundle :: proc(
	bundle: EncryptionKeyBundle,
	userID: int,
) -> UserKeyBundle {
	return UserKeyBundle {
		userId = userID,
		identityPublicKey = bundle.identityPublicKey,
		encryptionPublicKey = bundle.encryptionPublicKey,
		kemAlgorithm = bundle.kemAlgorithm,
		kemPublicKey = bundle.kemPublicKey,
		createdAt = bundle.createdAt,
		signature = bundle.signature,
		bundleVersion = KEY_BUNDLE_VERSION_ACCOUNT,
	}
}

// Whether userIds is a valid ClientFetchUserKeys or ClientFetchUserKeyDigests list:
// 1..USER_KEYS_FETCH_MAX positive, distinct IDs. Quadratic in at most 64 entries, so it
// allocates nothing.
userKeysFetchIsValid :: proc(userIds: []int) -> bool {
	if len(userIds) == 0 || len(userIds) > USER_KEYS_FETCH_MAX {
		return false
	}
	for userID, index in userIds {
		if userID <= 0 {
			return false
		}
		for earlier in userIds[:index] {
			if earlier == userID {
				return false
			}
		}
	}
	return true
}

ServerAuthSuccessPayload_deinit :: proc(payload: ^ServerAuthSuccessPayload) {
	delete(payload.message)
	delete(payload.nickname)
	payload.message = ""
	payload.nickname = ""
	delete(payload.device.listNames)
	payload.device = {}
}

ClientAdminRenameUserPayload_deinit :: proc(payload: ^ClientAdminRenameUserPayload) {
	delete(payload.nickname)
	payload.nickname = ""
}

ClientAdminKickUserPayload_deinit :: proc(payload: ^ClientAdminKickUserPayload) {
	delete(payload.reason)
	payload.reason = ""
}

ClientAdminStopVideoPayload_deinit :: proc(payload: ^ClientAdminStopVideoPayload) {
	delete(payload.reason)
	payload.reason = ""
}

ClientAdminBanUserPayload_deinit :: proc(payload: ^ClientAdminBanUserPayload) {
	delete(payload.reason)
	payload.reason = ""
}

ServerAdminActionResultPayload_deinit :: proc(payload: ^ServerAdminActionResultPayload) {
	delete(payload.message)
	payload.message = ""
	delete(payload.failedRoomIds)
	payload.failedRoomIds = nil
}

ServerUserUpdatedPayload_deinit :: proc(payload: ^ServerUserUpdatedPayload) {
	UserSummary_deinit(&payload.user)
}

ServerAccountUpdatedPayload_deinit :: proc(payload: ^ServerAccountUpdatedPayload) {
	delete(payload.nickname)
	payload.nickname = ""
}

ServerSessionEndedPayload_deinit :: proc(payload: ^ServerSessionEndedPayload) {
	delete(payload.reason)
	payload.reason = ""
}

// Database IPC between the server router and its database worker. Requests and results are
// tagged unions, so every switch over them must handle each variant; adding a query without
// routing or cleanup is a compile error rather than a silent leak or dropped reply.
DatabaseQueryRequest :: union {
	DatabaseUserIdentityRequest,
	DatabaseRoomListRequest,
	DatabaseRoomMemberListRequest,
	DatabasePostRoomChatMessageRequest,
	DatabaseRoomHistoryRequest,
	DatabaseCreateRoomRequest,
	DatabaseEditRoomRequest,
	DatabaseDeleteRoomRequest,
	DatabaseRoomMemberActionRequest,
	DatabasePostDirectMessageRequest,
	DatabaseDirectHistoryRequest,
	DatabaseDirectConversationListRequest,
	DatabaseUserDirectoryRequest,
	DatabaseMarkReadRequest,
	DatabaseAdminUserRequest,
	DatabaseAdminRoomListRequest,
	DatabasePublishEncryptionKeyRequest,
	DatabaseFetchUserKeysRequest,
	DatabaseAppendRoomLogRequest,
	DatabaseFetchRoomLogRequest,
	DatabaseStoreRoomKeyEnvelopeRequest,
	DatabaseFetchRoomKeysRequest,
	DatabaseRoomKeyRequestCheckRequest,
	DatabaseRoleRequest,
	DatabaseRoomPermissionsRequest,
	// Registration (protocol 25, common/registration.odin).
	DatabaseRegisterRequest,
	DatabaseInviteRequest,
	DatabaseRegistrationRequestsRequest,
	DatabaseRegistrationModeRequest,
	DatabaseSharedRoomsRequest,
	DatabaseRestrictedUsersRequest,
	DatabaseRestrictedChangesRequest,
	// Accounts and roles changed in the database (#75).
	DatabaseKnownAccountsRequest,
	DatabaseAccountChangesRequest,
	// Attachments (protocol 26, common/attachment_protocol.odin).
	DatabaseAttachmentRequest,
	// Message edits and deletes (protocol 30, common/message_edits.odin).
	DatabaseMessageChangeRequest,
	// #329: what became of a message, an edit or another such change whose answer was lost.
	DatabaseUnknownOutcomeRequest,
	// Protocol 48 (#267, common/message_reports.odin).
	DatabaseReportMessageRequest,
	DatabaseListMessageReportsRequest,
	DatabaseCloseMessageReportRequest,
	DatabaseSweepMessageReportsRequest,
	// Protocol 34 (#78): a rejected key envelope.
	DatabaseRejectRoomKeyEnvelopeRequest,
	// Member log repair (protocol 35, common/room_log_repair.odin).
	DatabaseRoomLogRepairRequest,
	// The moderation log and the bans (protocol 47, common/moderation.odin).
	DatabaseModerationRequest,
	// Video settings (protocol 36, common/video_protocol.odin): the startup load and an admin's
	// change.
	DatabaseVideoSettingsRequest,
	// Device lists and sign-in numbers (protocol 50, common/device_protocol.odin).
	DatabaseDevicesRequest,
	// Devices in the member logs, at a start and after a lost connection (protocol 55).
	DatabaseRepairDevicesRequest,
	// Messages between an account's devices (protocol 59, common/own_device_protocol.odin).
	DatabaseOwnDevicesRequest,
	// The server's help against somebody whom a lost device let in (protocol 60, lost_device.odin).
	DatabaseRemoveAddedByLostRequest,
	// A new account in the place of an old one (protocol 62, common/replace_account.odin).
	DatabaseReplaceAccountRequest,
	// Message sync (protocol 53, common/message_sync.odin).
	DatabaseSyncMessagesRequest,
	DatabaseChangedDirectsRequest,
	DatabaseSyncMarksRequest,
}

DatabaseUserIdentityRequest :: struct {
	nickname:          string, // As the client sent it; the statement's caller cleans it
	publicKey:         IdentityPublicKeyBytes,
	// Only this key may claim a keyless account that already holds server roles.
	adminPublicKey:    IdentityPublicKeyBytes,
	hasAdminPublicKey: bool,
	// Protocol 25: the client asked to sign up with a code (ClientSignInClaims).
	registering:       bool,
	// Protocol 50 (#86): the device that signs in, whether the account takes nickname
	// (ClientSignInClaims), and the lists the session has brought (owned), all valid and of
	// this account.
	deviceKey:         DevicePublicKeyBytes,
	renameAccount:     bool,
	deviceLists:       [dynamic][]u8,
	// Protocol 55: for the entries that a new list makes in the account's encrypted rooms.
	serverIdentityPublicKey: IdentityPublicKeyBytes,
}

DatabaseRoomListRequest :: struct {
	userId: int,
}

// userId (protocol 24), when set, is the account whose room permissions the result reports
// (the voice join check reads SpeakInVoice from it).
DatabaseRoomMemberListRequest :: struct {
	roomId: int,
	userId: int,
}

// Checks membership, stores the message, and lists recipients in one statement, so the
// membership check and the insert cannot race.
//
// Protocol 19: a sealed message (owned sealed bytes, already checked by the router against the
// sender's identity key) carries its clientMessageId and the chain position the router decoded
// from it; the statement stores it only in an encrypted room whose log version is epoch, and
// the unique indexes refuse a reused clientMessageId or chain index.
DatabasePostRoomChatMessageRequest :: struct {
	roomId:          int,
	senderId:        int,
	content:         string,
	clientMessageId: ClientMessageID,
	sealed:          []u8,
	epoch:           int,
	chainId:         ChainID,
	chainIndex:      int,
	signature:       SignatureBytes, // Protocol 22: a plaintext message's, checked by the router
	// Protocol 27: the attachments to bind (owned), checked for shape by the router.
	attachments:     [dynamic]AttachmentRef,
	// Protocol 54: the session's device, which signed the message, and the signer it named.
	deviceKey:       DevicePublicKeyBytes,
	signer:          MessageSigner,
}

// Protocol 19: one SenderKey envelope (owned) the router checked, with the user IDs its wraps
// name (owned). Protocol 20: forwarderId is the session's account for a RoomKeyForward
// envelope of senderId's chain (one wrap), 0 for a SenderKey envelope sealed by senderId.
// Protocol 49: envelope is a whole version 3 envelope (checkEnvelopeV3Structure), its first
// coreLength bytes the core and the rest its wraps; the statement stores the core, the wraps' leaf
// hashes and one wraps row per wrap, only while every wrap names a current key of its account, and
// takes the recipients from the wraps. Protocol 55: logHash, deviceKey and signer as in
// ClientRoomKeyEnvelope, and sessionDeviceKey the device that signed it.
DatabaseStoreRoomKeyEnvelopeRequest :: struct {
	senderId:         int,
	roomId:           int,
	epoch:            int,
	chainId:          ChainID,
	envelope:         []u8,
	forwarderId:      int,
	coreLength:       int,
	logHash:          RoomLogHash,
	deviceKey:        DevicePublicKeyBytes,
	sessionDeviceKey: DevicePublicKeyBytes,
	signer:           MessageSigner,
}

// Protocol 19: a page of the envelopes with a wrap for userId. Protocol 55: for its device reader.
DatabaseFetchRoomKeysRequest :: struct {
	userId:     int,
	roomId:     int,
	sinceEpoch: int,
	afterId:    int,
	reader:     MessageReaderDevice,
}

// Protocol 19: whether requesterId may ask for a stored chain of senderId (protocol 20: and who
// is asked).
DatabaseRoomKeyRequestCheckRequest :: struct {
	requesterId: int,
	roomId:      int,
	epoch:       int,
	senderId:    int,
	chainId:     ChainID,
}

// Protocol 34 (#78): userId rejects its copy of envelope envelopeId. Protocol 55: the copies of
// its device reader.
DatabaseRejectRoomKeyEnvelopeRequest :: struct {
	userId:     int,
	envelopeId: int,
	reader:     MessageReaderDevice,
}

// Returns a history page only when userId is a member of the room.
DatabaseRoomHistoryRequest :: struct {
	roomId:          int,
	userId:          int,
	beforeMessageID: int,
	limit:           int,
	omitSealed:      bool, // Protocol 53
}

// Protocol 15: a Public room includes every account (and stores Full history); an invite room
// includes the creator only when creatorJoins is set.
//
// Protocol 23 (#95): the statement checks that creatorUserId holds ManageRooms itself and
// creates nothing otherwise (DatabaseRoomMutationResult.notPermitted).
DatabaseCreateRoomRequest :: struct {
	creatorUserId:     int,
	name:              string,
	description:       string,
	roomType:          RoomType,
	access:            RoomAccess,
	historyVisibility: RoomHistoryVisibility,
	creatorJoins:      bool,
	// Protocol 18: an encrypted room starts with no members; its log's Create adds the creator.
	encrypted:         bool,
	// Protocol 24: a Role room's access roles (owned); its members are their holders.
	accessRoleIds:     [dynamic]int,
}

// Switching access to Public adds every account in the same statement. encrypted (protocol
// 18) must match the room's flag, and an encrypted room's access cannot change here; the
// statement refuses both (DatabaseRoomMutationResult.refusal).
//
// Protocol 24: an actor without ManageRooms but with the room's EditRoom may edit when access
// and accessRoleIds (owned, ascending) are the room's own. A Role room's members become
// exactly its access roles' holders in the same statement.
DatabaseEditRoomRequest :: struct {
	actorUserId:   int, // Protocol 23: must hold ManageRooms, checked in the edit statement
	roomId:        int,
	name:          string,
	description:   string,
	roomType:      RoomType,
	access:        RoomAccess,
	encrypted:     bool,
	accessRoleIds: [dynamic]int,
}

// Protocol 23: the statement checks ManageRooms and returns the members before the delete.
DatabaseDeleteRoomRequest :: struct {
	actorUserId: int,
	roomId:      int,
}

// What a DatabaseRoomMemberActionRequest does (protocol 15). Fetch changes nothing.
RoomMemberAction :: enum u8 {
	Add,
	Remove,
	Leave,
	Fetch,
}

// One statement checks who actorUserId is (admin, member) against the room's access mode, and
// for Add and Remove that targetUserId exists, and makes the change; Leave and Fetch ignore
// targetUserId (Leave acts on the actor).
//
// Protocol 18: Add and Leave are refused for an encrypted room (EncryptedRoom); a Remove of a
// member of an encrypted room makes the worker write the log's unsigned Remove entry and apply
// it in one transaction, for which it replays the stored log against serverIdentityPublicKey.
DatabaseRoomMemberActionRequest :: struct {
	action:                  RoomMemberAction,
	actorUserId:             int,
	roomId:                  int,
	targetUserId:            int,
	serverIdentityPublicKey: IdentityPublicKeyBytes,
}

// Every admin's view of every room.
DatabaseAdminRoomListRequest :: struct {
	actorUserId: int,
}

// Which room permissions statement a DatabaseRoomPermissionsRequest runs (protocol 24).
DatabaseRoomPermissionsAction :: enum u8 {
	Fetch,
	Set,
}

// Fetch reads a room's grants and access roles; Set replaces its grants with everyone and roles
// (owned). Both check, in the statement, that actorUserId holds ManageRooms or the room's
// EditRoom, and Set that every changed bit is one the actor may grant.
DatabaseRoomPermissionsRequest :: struct {
	action:      DatabaseRoomPermissionsAction,
	actorUserId: int,
	roomId:      int,
	everyone:    RoomPermissions,
	roles:       [dynamic]RoomRoleGrant,
}

// Checks that the recipient exists and is not the sender, stores the message, and reads both
// nicknames in one statement, so the check and the insert cannot race.
//
// Protocol 17: a plaintext message (content, owned) carries the signature the router already
// verified; an encrypted one has an empty content and its envelope (owned). For an envelope the
// database worker reads the recipient's identity key, checks the envelope with
// verifyDirectMessageEnvelope (serverIdentityPublicKey, both user IDs, senderIdentityPublicKey
// (the session's), that key and clientMessageId), and stores it only while the recipient still
// has that key, in the same statement as the insert. A clientMessageId the sender used before
// stores nothing (DirectMessagePostOutcome.Duplicate).
DatabasePostDirectMessageRequest :: struct {
	senderId:                int,
	recipientId:             int,
	content:                 string,
	clientMessageId:         ClientMessageID,
	signature:               SignatureBytes,
	envelope:                []u8,
	serverIdentityPublicKey: IdentityPublicKeyBytes,
	senderIdentityPublicKey: IdentityPublicKeyBytes,
	// Protocol 27: the attachments to bind (owned), checked for shape by the router.
	attachments:             [dynamic]AttachmentRef,
	// Protocol 54: as in DatabasePostRoomChatMessageRequest, and the keys left out (owned).
	deviceKey:               DevicePublicKeyBytes,
	signer:                  MessageSigner,
	leftOutKeys:             [dynamic]EncryptionKeyID,
}

// What DatabaseUnknownOutcomeRequest looks for.
UnknownOutcomeKind :: enum u8 {
	PostRoom,
	PostDirect,
	EditRoom,
	DeleteRoom,
	EditDirect,
	DeleteDirect,
	RemoveFile,
	RegistrationMode,
}

// Looks whether a change was stored whose answer was lost with the database connection (#329). It
// changes nothing. actorUserId asked for the change: a message in the room roomId or to peerUserId,
// an edit or a delete there (clientMessageId is the new message's or the edit's own, messageId the
// message that was edited or deleted), an admin's removal of the file blobId, or the server's
// registrationMode. The answer is the result the lost request would have had
// (DatabasePostRoomChatMessageResult, DatabasePostDirectMessageResult, DatabaseMessageChangeResult,
// DatabaseAttachmentResult or DatabaseRegistrationModeResult), with notStored, NotStored,
// NotApplied, NotFound or changed false when nothing was.
DatabaseUnknownOutcomeRequest :: struct {
	kind:             UnknownOutcomeKind,
	actorUserId:      int,
	roomId:           int,
	peerUserId:       int,
	messageId:        int,
	clientMessageId:  ClientMessageID,
	blobId:           AttachmentBlobID,
	registrationMode: RegistrationMode,
}

// Returns a page of the conversation between userId and peerUserId, in both directions.
DatabaseDirectHistoryRequest :: struct {
	userId:          int,
	peerUserId:      int,
	beforeMessageID: int,
	limit:           int,
	omitSealed:      bool, // Protocol 53
	reader:          MessageReaderDevice, // Protocol 54
}

// Returns the latest message per peer for userId, newest first.
DatabaseDirectConversationListRequest :: struct {
	userId: int,
	reader: MessageReaderDevice, // Protocol 54
}

// Returns every account viewerUserId may see (protocol 25, plan D17). Online flags come from
// the router, not the database.
DatabaseUserDirectoryRequest :: struct {
	viewerUserId: int,
}

// Checks membership (or the peer), clamps, and moves the marker forward in one statement.
DatabaseMarkReadRequest :: struct {
	userId:         int,
	kind:           ReadMarkerKind,
	conversationId: int,
	messageId:      int,
}

// One admin action on an account (protocol 14). The statement checks that actorUserId may take
// it (the admin role, or since protocol 47 the action's permission and a rank above the
// target's) and applies the guards of the action in the same statement as the change, so a role
// change between a check and the action cannot slip through. isAdmin is for SetRole, nickname
// (owned; empty keeps the name) and locked for Rename, banned for Ban, and reason (owned,
// normalized) for Kick, Ban and StopVideo.
DatabaseAdminUserRequest :: struct {
	action:       AdminAction,
	actorUserId:  int,
	targetUserId: int,
	isAdmin:      bool,
	nickname:     string,
	locked:       bool,
	banned:       bool,
	reason:       string,
	// Protocol 25: SetRestricted's new restriction.
	restricted:   bool,
	// Protocol 32 (#72): a ban replays each encrypted room's log against the server's key.
	serverIdentityPublicKey: IdentityPublicKeyBytes,
}

// Stores a bundle of deviceKey, a device of bundle.userId, whose signature the router already
// verified. An identical stored bundle is left alone.
DatabasePublishEncryptionKeyRequest :: struct {
	deviceKey: DevicePublicKeyBytes,
	bundle:    UserKeyBundle,
}

// Why a bundle was not stored (protocol 50, #86).
EncryptionKeyRefusal :: enum u8 {
	None,
	OtherDevice, // ENCRYPTION_KEY_OTHER_DEVICE_MESSAGE
	Lists, // ENCRYPTION_KEY_LISTS_MESSAGE
	Older, // ENCRYPTION_KEY_OLDER_MESSAGE
	NotADevice, // The device was removed a moment ago; its session is about to end.
}

// Reads the bundles of userIds (owned), at most USER_KEYS_FETCH_MAX of them, that
// requesterUserId may see (protocol 25, D17, #103); the rest are missing like unknown IDs.
// digestsOnly (protocol 43, #259) asks for their digests instead: the same statement rules with
// the ML-KEM key hashed in the database.
DatabaseFetchUserKeysRequest :: struct {
	requesterUserId: int,
	userIds:         [dynamic]int,
	digestsOnly:     bool,
}

// What was written to an encrypted room's member log in one go, for the router's fan-out
// (ServerRoomLogPayload): the entries after afterVersion, the device lists that they name, and the
// room's members and managers after them (ascending). No entries: nothing was written. Everything
// is owned.
RoomLogUpdate :: struct {
	roomId:         int,
	afterVersion:   int,
	entries:        [dynamic][]u8,
	lists:          [dynamic][]u8,
	memberUserIDs:  [dynamic]int,
	managerUserIDs: [dynamic]int,
}

RoomLogUpdate_deinit :: proc(update: ^RoomLogUpdate) {
	deviceListsDelete(&update.entries)
	deviceListsDelete(&update.lists)
	delete(update.memberUserIDs)
	delete(update.managerUserIDs)
	update^ = {}
}

roomLogUpdatesDelete :: proc(updates: ^[dynamic]RoomLogUpdate) {
	for &update in updates {
		RoomLogUpdate_deinit(&update)
	}
	delete(updates^)
	updates^ = nil
}

// Protocol 18: one member log entry (owned) that actorUserId sent. The worker locks the room,
// replays its stored log against serverIdentityPublicKey, validates the entry as the next one
// (every identity key it names must be the named account's users.public_key), checks the
// server's own rules, and stores and applies it in one transaction.
DatabaseAppendRoomLogRequest :: struct {
	actorUserId:             int,
	roomId:                  int,
	entry:                   []u8,
	serverIdentityPublicKey: IdentityPublicKeyBytes,
	deviceKey:               DevicePublicKeyBytes, // Protocol 55: the session's device
}

// Protocol 18: the entries after afterVersion, for a member, a manager or an admin.
DatabaseFetchRoomLogRequest :: struct {
	actorUserId:  int,
	roomId:       int,
	afterVersion: int,
}

// message holds the error text when success is false. All strings and arrays are owned.
DatabaseQueryResponse :: struct {
	success: bool,
	message: string,
	result:  DatabaseQueryResult,
	// Set only for a sign-in (#328): PostgreSQL refused it for a reason that passes by itself.
	passing: bool,
}

DatabaseQueryResult :: union {
	DatabaseUserIdentityResult,
	DatabaseRoomListResult,
	DatabaseRoomMemberListResult,
	DatabasePostRoomChatMessageResult,
	DatabaseRoomHistoryResult,
	DatabaseRoomMutationResult,
	DatabasePostDirectMessageResult,
	DatabaseDirectHistoryResult,
	DatabaseDirectConversationListResult,
	DatabaseUserDirectoryResult,
	DatabaseMarkReadResult,
	DatabaseAdminUserResult,
	DatabaseRoomMemberActionResult,
	DatabaseAdminRoomListResult,
	DatabasePublishEncryptionKeyResult,
	DatabaseFetchUserKeysResult,
	DatabaseAppendRoomLogResult,
	DatabaseFetchRoomLogResult,
	DatabaseStoreRoomKeyEnvelopeResult,
	DatabaseFetchRoomKeysResult,
	DatabaseRoomKeyRequestCheckResult,
	DatabaseRoleResult,
	DatabaseRoomPermissionsResult,
	DatabaseRegisterResult,
	DatabaseInviteResult,
	DatabaseRegistrationRequestsResult,
	DatabaseRegistrationModeResult,
	DatabaseSharedRoomsResult,
	DatabaseRestrictedUsersResult,
	DatabaseRestrictedChangesResult,
	DatabaseKnownAccountsResult,
	DatabaseAccountChangesResult,
	DatabaseAttachmentResult,
	DatabaseMessageChangeResult,
	// Protocol 48 (#267, common/message_reports.odin).
	DatabaseReportMessageResult,
	DatabaseListMessageReportsResult,
	DatabaseCloseMessageReportResult,
	DatabaseSweepMessageReportsResult,
	DatabaseRejectRoomKeyEnvelopeResult,
	DatabaseRoomLogRepairResult,
	DatabaseModerationResult,
	DatabaseVideoSettingsResult,
	DatabaseDevicesResult,
	DatabaseRepairDevicesResult, // Protocol 55
	DatabaseOwnDevicesResult, // Protocol 59
	DatabaseRemoveAddedByLostResult, // Protocol 60
	DatabaseReplaceAccountResult, // Protocol 62
	DatabaseSyncMessagesResult,
	DatabaseChangedDirectsResult,
	DatabaseSyncMarksResult,
}

// userId is 0 when the identity could not be resolved, for example when the nickname is bound
// to a different key. renamed is true when the key's account took a new nickname on this
// login; previousNickname (owned, empty otherwise) is the nickname it had before.
// isAdmin is whether the resolved account holds the admin server role, read in the same
// statement so ServerAuthSuccess needs no second query.
//
// Protocol 14: nickname (owned) is the account's name after this login, which differs from the
// requested one when an admin locked it (nicknameLocked). banned is true for a banned account,
// with banReason (owned, may be empty); the router refuses its sign-in.
//
// permissions (protocol 23) is the account's effective server permissions.
DatabaseUserIdentityResult :: struct {
	userId:           int,
	renamed:          bool,
	previousNickname: string,
	isAdmin:          bool,
	permissions:      ServerPermissions,
	nickname:         string,
	nicknameLocked:   bool,
	banned:           bool,
	banReason:        string,
	// Protocol 25 (#43): needsRegistration is set (userId 0) when the key has no account and
	// the server will not create one for it: the router answers ServerRegistrationRequired.
	// requestStatus is the key's sign-up request (decisionReason, owned, a decline's reason).
	// registrationMode is the server's mode and isRestricted the account's restriction.
	needsRegistration: bool,
	registrationMode:  RegistrationMode,
	requestStatus:     RegistrationRequestStatus,
	decisionReason:    string,
	isRestricted:      bool,
	// Protocol 27 (D18): the account's stored attachment bytes (rows not Removed), for
	// ServerAuthSuccess.attachments.usedBytes.
	attachmentUsedBytes: u64,
	// #102: created is set when this sign-in created the account (or claimed a keyless one),
	// with roleIds (owned) the IDs of every role it holds, ascending, so the router can send
	// other sessions its full UserSummary.
	created:             bool,
	roleIds:             [dynamic]int,
	// #165: when this statement declined the key's approved request because its room went
	// away (#115), declinedRequest (owned) is that request after the decline and pendingCount
	// the number of pending requests, for ServerRegistrationRequestUpdated to approvers; the
	// request's id is 0 otherwise.
	declinedRequest:     RegistrationRequestSummary,
	pendingCount:        int,
	// Protocol 50 (#86): the device. Unless its status is Accepted nothing else is set.
	device:              DatabaseSignInDevice,
}

DatabaseRoomListResult :: struct {
	rooms: [dynamic]RoomSummary,
}

// roomFound is false when no room has the requested ID; roomType is the room's type
// (protocol 14), which the voice join check reads.
// encrypted (protocol 18) refuses voice joins until encrypted voice exists (E6).
DatabaseRoomMemberListResult :: struct {
	userIDs:    [dynamic]int,
	roomFound:  bool,
	roomType:   RoomType,
	encrypted:  bool,
	// Protocol 21: the head of the room's member log (version 0 for an unencrypted room). A voice
	// key must name its version, the epoch, and (protocol 55) its hash (server/voice.odin).
	logHead:    RoomLogHead,
	// Protocol 24: the request's userId's permissions in the room (empty without a userId).
	permissions: RoomPermissions,
}

// When isMember is false, or chatDisabled is true (a voice-only room, protocol 14), nothing was
// stored and the other fields are empty.
// encryptedRoom (protocol 18): the room is encrypted, which takes no plaintext message.
// Protocol 19: notEncrypted refuses a sealed message to an unencrypted room, staleEpoch a sealed
// message whose epoch is not the room's log version, duplicate a reused clientMessageId or
// chain index.
//
// Protocol 24: sendDenied refuses a member (plaintext or sealed) without SendMessages.
//
// #329: notStored answers a DatabaseUnknownOutcomeRequest, whose storedMessage is as the message is
// now: it may have been edited or deleted since.
//
// Protocol 55 (#86): chain says whether a sealed message is on a chain of the device that signed
// it; anything but Ok stored nothing, and Unknown sets staleEpoch too.
DatabasePostRoomChatMessageResult :: struct {
	isMember:         bool,
	notStored:        bool,
	chatDisabled:     bool,
	sendDenied:       bool,
	encryptedRoom:    bool,
	notEncrypted:     bool,
	staleEpoch:       bool,
	duplicate:        bool,
	// Protocol 27: the message lists attachments but the sender lacks AttachFiles in the room
	// (attachDenied), or a listed blob cannot be bound (attachmentsRefused); nothing was stored.
	attachDenied:     bool,
	attachmentsRefused: bool,
	storedMessage:    StoredChatMessage,
	recipientUserIDs: [dynamic]int,
	// Protocol 53: the message's change number, and what comes before it for each of
	// recipientUserIDs, in their order (owned). 0 and all 0 in an unencrypted room.
	changeId:          int,
	previousChangeIds: [dynamic]int,
	signer:           MessageSignerVerdict, // Protocol 54: anything but Known stored nothing
	chain:            RoomChainVerdict,
	// The same for storedMessage.lastEdit, which only a DatabaseUnknownOutcomeRequest's answer has.
	editChangeId:          int,
	previousEditChangeIds: [dynamic]int,
}

RoomChainVerdict :: enum u8 {
	Ok,
	UnknownDevice, // The member log does not have the device among those of its account
	Unknown, // The server has no envelope of the chain at that epoch
	OtherDevice, // It has, and the chain is another device's
}

DatabaseRoomHistoryResult :: struct {
	isMember: bool,
	messages: [dynamic]StoredChatMessage,
	hasOlder: bool,
}

// Protocol 15: isMember is the creator's membership of a created room; addedUserIDs (owned)
// lists the accounts an edit to Public added.
// Why an edit was refused (protocol 18); None for every other mutation.
RoomEditRefusal :: enum u8 {
	None,
	EncryptionFlag, // The edit would set or clear the room's encrypted flag
	EncryptedAccess, // The edit would change an encrypted room's access
	UnknownAccessRole, // Protocol 24: an access role is unknown or the built-in one
}

// Protocol 15: isMember is the creator's membership of a created room; addedUserIDs (owned)
// lists the accounts an edit to Public added. Protocol 18: refusal says why an edit of an
// existing room changed nothing (changed false).
//
// Protocol 23: notPermitted is true when the requester does not hold ManageRooms; nothing
// changed then. A delete lists the room's members before it in memberUserIDs (owned).
//
// Protocol 24: a create of a Role room lists its members (the access roles' holders) in
// addedUserIDs, and an edit that made a Role room's members its holders lists the accounts it
// removed in removedUserIDs (owned).
//
// #164: a delete, and an edit that leaves the room Public or Role, revokes the room's invite
// codes. revokedInviteCreatorIDs (owned) lists who made the codes it revoked, each once, with 0
// for one made without an account (deploy/sql/create-invite.sql); it is empty when no code was
// revoked.
DatabaseRoomMutationResult :: struct {
	room:                    RoomSummary,
	changed:                 bool,
	isMember:                bool,
	addedUserIDs:            [dynamic]int,
	notPermitted:            bool,
	memberUserIDs:           [dynamic]int,
	refusal:                 RoomEditRefusal,
	removedUserIDs:          [dynamic]int,
	revokedInviteCreatorIDs: [dynamic]int,
}

// How a room member statement ended (protocol 15). Applied means the rules passed (changed says
// whether a row moved); every other value is a refusal and nothing changed.
DatabaseRoomMemberOutcome :: enum u8 {
	Applied,
	AdminRequired, // An Admin invite add or any removal by someone who is not an admin
	NotMember, // A non-admin who is not a member (or the room does not exist, to non-admins)
	UnknownRoom, // To admins: no room has the ID
	UnknownUser, // No account has the target ID
	PublicRoom, // An add to, or a leave of, a Public room
	RoleRoom, // Protocol 24: an add, removal or leave of a Role room (its roles decide)
	EncryptedRoom, // Protocol 18: an add or leave of an encrypted room (use the member log)
	LogDamaged, // Protocol 18: an encrypted room's stored log does not replay
	RestrictedTarget, // Protocol 25 (D11): a restricted target, by someone not managing members
}

// memberUserIDs (owned) are the room's members after the action, ascending; access is the
// room's mode. Both are set only when outcome is Applied.
//
// Protocol 18: a removal from an encrypted room also returns what the server wrote to its member
// log (update, owned): the unsigned Remove, and before it whatever was missing there.
DatabaseRoomMemberActionResult :: struct {
	outcome:       DatabaseRoomMemberOutcome,
	changed:       bool,
	access:        RoomAccess,
	memberUserIDs: [dynamic]int,
	update:        RoomLogUpdate,
}

// allowed false means the requester holds neither ManageRooms nor ManageRoomMembers (protocol
// 23) and rooms is empty. rooms is owned.
DatabaseAdminRoomListResult :: struct {
	allowed: bool,
	rooms:   [dynamic]AdminRoomSummary,
}

// How a direct message post ended. Only Stored stored anything.
DirectMessagePostOutcome :: enum u8 {
	Stored,
	UnknownRecipient, // No such account, or the sender itself
	InvalidEnvelope, // The envelope does not verify against the accounts' identity keys
	Duplicate, // The sender already stored a message with this clientMessageId
	Restricted, // Protocol 25 (D17): a restricted account on a side and no shared room
	// Protocol 27: a listed blob cannot be bound (not the sender's, not Ready and unbound, not
	// uploaded to this conversation, another encryption, size or hash).
	AttachmentsRefused,
	// Protocol 49: a wrap names no current key of its account, or (protocol 54) a current key of
	// either account has no wrap and is not one that the sender left out (ServerSealRefused).
	OutdatedKeys,
	UnknownDeviceList, // Protocol 54: MessageSignerVerdict.UnknownList
	DeviceRefused, // Protocol 54: MessageSignerVerdict.Refused
	NotStored, // #329: the answer to a DatabaseUnknownOutcomeRequest
}

// storedMessage (owned) is set only when outcome is Stored (of a DatabaseUnknownOutcomeRequest: as
// the message is now, so maybe edited or deleted since), outdatedUserIDs (owned, ascending) only
// when it is OutdatedKeys. A stored envelope is the core, and wraps (owned) has the wrap of every
// device it was sealed for (protocol 54), for the sessions that are connected now.
DatabasePostDirectMessageResult :: struct {
	outcome:         DirectMessagePostOutcome,
	storedMessage:   StoredDirectMessage,
	outdatedUserIDs: [dynamic]int,
	change:          MessageChange, // Protocol 53; zero for a plaintext message
	wraps:           [dynamic]DirectMessageDeviceWrap,
	editChange:      MessageChange, // The same for storedMessage.lastEdit, as in a room
	editWraps:       [dynamic]DirectMessageDeviceWrap, // The same as wraps for that edit
}

// When peerExists is false the peer account does not exist and messages is empty.
DatabaseDirectHistoryResult :: struct {
	peerExists: bool,
	messages:   [dynamic]StoredDirectMessage,
	hasOlder:   bool,
}

DatabaseDirectConversationListResult :: struct {
	conversations: [dynamic]DirectConversationSummary,
}

// isOnline is always false here; the router fills it from its live sessions.
DatabaseUserDirectoryResult :: struct {
	users: [dynamic]UserSummary,
}

// allowed is false when the requester is not a member of the room, or the peer does not exist
// (or is the requester); nothing changed then. changed is false when the marker was already at
// or past the clamped message ID. lastReadMessageId and unreadCount are set only when changed.
DatabaseMarkReadResult :: struct {
	allowed:           bool,
	changed:           bool,
	lastReadMessageId: int,
	unreadCount:       int,
}

// How the admin statement ended. Applied means the guards passed (changed says whether a row
// moved); every other value is a refusal and nothing changed.
DatabaseAdminOutcome :: enum u8 {
	Applied,
	NotAdmin, // The requester does not hold the admin role
	UnknownUser, // No account has the target ID
	SelfTarget, // Kick, video stop, ban, or role revoke aimed at the requester
	AdminTarget, // Kick, video stop or ban aimed at an admin
	LastAdmin, // The revoke would leave the server without an admin
	NicknameTaken, // Another account holds the new nickname
	BannedTarget, // Granting the admin role to a banned account
	// Protocol 23 (#95), role management.
	UnknownRole, // No role has the ID, or a role to assign is the built-in one
	BuiltinRole, // The change would rename, reduce or delete the built-in admin role
	RoleNameTaken, // Another role has the name
	TooManyRoles, // The server already keeps SERVER_ROLES_MAX roles
	AdminOnlyPermission, // A role other than admin would hold an admin-only permission
	// Protocol 47 (#113), for requesters who are not admins.
	NotPermitted, // The requester lacks the action's permission
	Outranked, // The target ranks as high as the requester or higher
	ReasonRequired, // A ban without a reason
	RoleOutranks, // The role is the requester's highest one or above it
	NotGrantable, // The role would hold, or gives, something the requester does not have
	HolderOutranks, // The change would reach a holder who ranks as high or higher
	RestrictedRoom, // The role opens a room to a restricted account, whose members others manage
	SameAccount, // Protocol 62 (#467): an account in its own place
	AlreadyReplaced, // Protocol 62 (#467): a banned account that has a new one already
}

// user (nickname owned) is the target's directory entry after the action, isOnline false (the
// router fills it in); previousNickname (owned) is its name before a rename. Both are set only
// when outcome is Applied.
//
// Protocol 23: user.roleIds (owned) is the target's roles after the action and permissions its
// effective set after it.
DatabaseAdminUserResult :: struct {
	outcome:          DatabaseAdminOutcome,
	changed:          bool,
	user:             UserSummary,
	nicknameLocked:   bool,
	previousNickname: string,
	permissions:      ServerPermissions,
	// Protocol 25: the Public rooms a lifted restriction joined (owned, ascending).
	addedRoomIDs:     [dynamic]int,
	// Protocol 32 (#72): a ban's removals from encrypted rooms (owned, by room ID), and the
	// encrypted rooms whose log it could not change (owned, ascending).
	banRemovals:      [dynamic]DatabaseBanRoomRemoval,
	failedRoomIDs:    [dynamic]int,
}

// One encrypted room a ban removed the account from (protocol 32, #72): what the server wrote to
// its member log (owned), as for an admin's ClientRemoveRoomMember: the unsigned Remove of a member
// (wasMember), and (protocol 33, #195) then the unsigned RemoveManager of a manager (wasManager).
DatabaseBanRoomRemoval :: struct {
	wasMember:  bool,
	wasManager: bool,
	update:     RoomLogUpdate,
}

// Which role statement a DatabaseRoleRequest runs (protocol 23, server/database_roles.odin).
DatabaseRoleAction :: enum u8 {
	List,
	Save,
	Delete,
	SetUserRoles,
	Move, // Protocol 47 (#113)
}

// One role request. List needs an authenticated account only; the others check that actorUserId
// manages roles and apply the guards in the same statement as the change. Save uses roleId (0
// creates), name (owned) and permissions; Delete roleId; Move roleId and belowRoleId;
// SetUserRoles targetUserId and roleIds (owned, distinct, without the built-in role).
DatabaseRoleRequest :: struct {
	action:       DatabaseRoleAction,
	actorUserId:  int,
	roleId:       int,
	name:         string,
	permissions:  ServerPermissions,
	belowRoleId:  int,
	targetUserId: int,
	roleIds:      [dynamic]int,
}

// An account whose effective permissions a role change altered, with what
// ServerAccountUpdated needs. nickname is owned.
DatabaseAccountPermissions :: struct {
	userId:         int,
	nickname:       string,
	nicknameLocked: bool,
	isAdmin:        bool,
	permissions:    ServerPermissions,
}

// One room membership a role change made (protocol 24, Role rooms): userId joined or left
// roomId; memberUserIDs (owned, ascending) are the room's members after the change.
DatabaseRoomMembershipChange :: struct {
	roomId:        int,
	userId:        int,
	joined:        bool,
	memberUserIDs: [dynamic]int,
}

DatabaseRoomMembershipChange_deinit :: proc(change: ^DatabaseRoomMembershipChange) {
	delete(change.memberUserIDs)
	change.memberUserIDs = nil
}

// The answer to a DatabaseRoleRequest. Everything is owned. List fills roles, and so does Move
// (every role after it) with role the moved one and changed. Save fills role (the stored role)
// and changed; Delete changed. SetUserRoles fills user (the target's directory
// entry after it, isOnline false) and changed. affected lists, for every Applied change, the
// accounts whose effective permissions changed.
//
// Protocol 24: membershipChanges lists the Role room memberships SetUserRoles and Delete added
// or removed in the same statement, and roomPermissionUserIDs the accounts whose room
// permissions may have changed (the target of SetUserRoles, the holders of a deleted role).
DatabaseRoleResult :: struct {
	outcome:               DatabaseAdminOutcome,
	changed:               bool,
	roles:                 [dynamic]RoleSummary,
	role:                  RoleSummary,
	user:                  UserSummary,
	affected:              [dynamic]DatabaseAccountPermissions,
	membershipChanges:     [dynamic]DatabaseRoomMembershipChange,
	roomPermissionUserIDs: [dynamic]int,
}

// #75: what clients are told about an account and SQL can change: its name and name lock, its
// ban, its roles and its effective server permissions. The router keeps one per account
// (server/router_known_accounts.odin) and compares it with what the database holds. nickname and
// roleIds (ascending) are owned.
DatabaseAccountState :: struct {
	userId:         int,
	nickname:       string,
	nicknameLocked: bool,
	isBanned:       bool,
	roleIds:        [dynamic]int,
	permissions:    ServerPermissions,
}

DatabaseAccountState_deinit :: proc(account: ^DatabaseAccountState) {
	delete(account.nickname)
	delete(account.roleIds)
	account^ = {}
}

// #75: every account and every role as the database has them, read when the router starts and
// after every reconnect of the change listener. Changes nothing.
DatabaseKnownAccountsRequest :: struct {}

DatabaseKnownAccountsResult :: struct {
	accounts: [dynamic]DatabaseAccountState,
	roles:    [dynamic]RoleSummary,
}

// #75: accounts and roles that changed outside the router (an operator's SQL, told by the
// database's change notifications, server/database_notifications.odin), or that a resync found
// changed. userIds are the accounts to read again and roleIds the roles, whose holders are read
// too; bannedUserIds the accounts of either kind the router already counts as banned. All owned,
// distinct. The statements bring the accounts' Role room memberships in line with their roles,
// as a ClientAdminSetUserRoles does, and take an account that is banned but not in
// bannedUserIds out of its encrypted rooms, as a ClientAdminBanUser does (protocol 32, 33),
// for which serverIdentityPublicKey names the server in the member logs.
DatabaseAccountChangesRequest :: struct {
	userIds:                 [dynamic]int,
	roleIds:                 [dynamic]int,
	bannedUserIds:           [dynamic]int,
	serverIdentityPublicKey: IdentityPublicKeyBytes,
}

// One account as it is now: outcome Applied, changed true, and the fields of a Ban
// DatabaseAdminUserResult, with banRemovals and failedRoomIDs for a ban the router did not know.
// banReason is owned.
DatabaseAccountChange :: struct {
	account:   DatabaseAdminUserResult,
	banReason: string,
}

// Everything is owned: the accounts that exist, by ID, the roles of roleIds that exist and the
// IDs of those that do not, and the Role room memberships added and removed.
DatabaseAccountChangesResult :: struct {
	accounts:          [dynamic]DatabaseAccountChange,
	roles:             [dynamic]RoleSummary,
	deletedRoleIds:    [dynamic]int,
	membershipChanges: [dynamic]DatabaseRoomMembershipChange,
}

// How a room permissions statement ended (protocol 24). Only Applied read or changed anything.
DatabaseRoomPermissionsOutcome :: enum u8 {
	Applied,
	NotPermitted, // Neither ManageRooms nor the room's EditRoom (or no such room, to others)
	UnknownRoom, // To holders of ManageRooms: no room has the ID
	UnknownRole, // A grant names an unknown role or the built-in one
	NotGrantable, // A changed bit is one the requester may not grant
	NotForEveryone, // The everyone grant holds a bit outside ROOM_PERMISSIONS_EVERYONE
}

// Set when outcome is Applied: the room's grants and access roles after the statement (owned),
// whether a grant changed, the requester's own permissions, and (Set) the room's members
// (owned), whose room lists the router refreshes.
DatabaseRoomPermissionsResult :: struct {
	outcome:       DatabaseRoomPermissionsOutcome,
	changed:       bool,
	everyone:      RoomPermissions,
	roles:         [dynamic]RoomRoleGrant,
	accessRoleIds: [dynamic]int,
	myPermissions: RoomPermissions,
	memberUserIDs: [dynamic]int,
}

// stored is true when the row changed (a first publish or a replacement) and false when the
// stored bundle was already identical; replaced says it was a replacement. bundle is the bundle
// that is stored now, with the account's identity key, set unless it was refused.
DatabasePublishEncryptionKeyResult :: struct {
	refusal:  EncryptionKeyRefusal,
	stored:   bool,
	replaced: bool,
	bundle:   UserKeyBundle,
}

// keys (or, for digestsOnly, digests) holds every requested account with a version 2 bundle,
// outdatedUserIds those with only a version 1 bundle, and missingUserIds the others, unknown
// accounts and accounts without an identity key included. All arrays are owned.
DatabaseFetchUserKeysResult :: struct {
	keys:            [dynamic]UserKeyBundle,
	digests:         [dynamic]UserKeyDigest,
	missingUserIds:  [dynamic]int,
	outdatedUserIds: [dynamic]int,
	deviceLists:     [dynamic]UserDeviceList, // protocol 50 (ServerUserKeysPayload)
}

DatabaseFetchUserKeysResult_deinit :: proc(result: ^DatabaseFetchUserKeysResult) {
	delete(result.keys)
	delete(result.digests)
	delete(result.missingUserIds)
	delete(result.outdatedUserIds)
	userDeviceListsDelete(&result.deviceLists)
}

// How a member log append ended (protocol 18). Only Applied stored anything.
RoomLogAppendOutcome :: enum u8 {
	Applied,
	NotMember, // No such room, or the requester may not see it
	NotEncrypted, // The room has no member log
	Invalid, // The entry does not decode or the log's rules refuse it (logError says which)
	Conflict, // Its version or prevHash does not follow the stored head
	NotAuthorized, // The server's own rules refuse it, or its actor is not the requester
	RoomFull, // An Add past ENCRYPTED_ROOM_MEMBERS_MAX
	Damaged, // The stored log does not replay
	// Protocol 55 (#86):
	UnknownList, // The entry names a device list that the server does not have
	UnknownDevice, // The log does not have the session's device among those of its account
}

// update (owned) is what was written, whatever the outcome: with Applied the entry, and around it
// the server's SetDevices for whatever the log lacked (protocol 55). These are written before the
// entry is looked at, so an entry can be refused with Conflict because of them.
//
// Set when outcome is Applied: the entry's version and action, its target, whether a room_members
// row changed, and the room's access after it.
DatabaseAppendRoomLogResult :: struct {
	outcome:           RoomLogAppendOutcome,
	logError:          RoomLogError,
	update:            RoomLogUpdate,
	version:           int,
	action:            RoomLogAction,
	targetUserId:      int,
	membershipChanged: bool,
	access:            RoomAccess,
}

// outcome is Applied, NotMember or NotEncrypted. entries and lists (owned) as in
// ServerRoomLogPayload.
DatabaseFetchRoomLogResult :: struct {
	outcome:     RoomLogAppendOutcome,
	entries:     [dynamic][]u8,
	lists:       [dynamic][]u8,
	headVersion: int,
	hasMore:     bool,
}

// How a key envelope store ended (protocol 19). Only Stored stored anything.
RoomKeyEnvelopeOutcome :: enum u8 {
	Stored,
	NotMember, // No such room, or the sender is not a member
	NotEncrypted,
	// epoch is not the log version, and no envelope of the chain is stored. Protocol 55: or logHash
	// is not the hash of the log's entry of that version.
	StaleEpoch,
	WrongRecipients, // A wrap names an account that is not a member
	// Protocol 20, forwards only.
	NotFullHistory, // A RoomKeyForward in a room whose history is not Full
	AlreadyHeld, // The recipient already has a wrap for the chain; dropped without an answer
	OutdatedKeys, // Protocol 49: a wrap names no current key of its account (ServerSealRefused)
	// Protocol 55 (#86):
	UnknownDevice, // The log does not have the session's device among those of its account
	// The chain is another device's than the envelope says, or the session's device was removed.
	OtherDevice,
	UnknownSigner, // The signer names a device list that the server does not have
}

// stored (owned), wraps (owned) and recipients (owned) are set when outcome is Stored. Protocol 40:
// stored.envelope is the core and stored.wrap empty; wraps holds every wrap of the envelope
// (ENVELOPE_V3_WRAP_SIZE bytes each), so the router sends each recipient the core and its own wrap.
// outdatedUserIDs (owned, ascending) is set when outcome is OutdatedKeys. Protocol 55: recipients
// are the stored wraps' devices, in wrap order. Of a forward only those are stored whose key does
// not have the chain yet.
DatabaseStoreRoomKeyEnvelopeResult :: struct {
	outcome:         RoomKeyEnvelopeOutcome,
	stored:          RoomKeyEnvelope,
	wraps:           []u8,
	recipients:      [dynamic]EnvelopeRecipientDevice,
	outdatedUserIDs: [dynamic]int,
}

// Whom one wrap of a stored key envelope is for, and where it is in the envelope.
EnvelopeRecipientDevice :: struct {
	userId:    int,
	deviceKey: DevicePublicKeyBytes,
	position:  int,
}

// Protocol 34 (#78): rejected when the requester was taken off the envelope's wraps (deleted
// when that removed the row), with the envelope's room and chain for the log. Not rejected:
// no such envelope with a wrap for the requester, or a chain the requester sent.
DatabaseRejectRoomKeyEnvelopeResult :: struct {
	rejected:    bool,
	deleted:     bool,
	roomId:      int,
	epoch:       int,
	senderId:    int,
	forwarderId: int,
}

// envelopes (owned) are in ID order when isMember. sinceEpoch and afterId echo the request.
DatabaseFetchRoomKeysResult :: struct {
	sinceEpoch: int,
	afterId:    int,
	isMember:  bool,
	envelopes: [dynamic]RoomKeyEnvelope,
	hasMore:   bool,
	upTo:       int, // ServerRoomKeysPayload.upTo
}

// allowed: the room is encrypted, the requester is a member, an envelope of the chain is
// stored, and (From join) the sender is a member. fullHistory (protocol 20): the room's history
// is Full, and memberUserIDs (owned) are the members to ask, the requester included (for its other
// devices, protocol 55); otherwise only the sender is asked. chainDeviceKey is the device whose
// chain it is. The request's fields come back so the router needs no pending state.
DatabaseRoomKeyRequestCheckResult :: struct {
	allowed:        bool,
	request:        DatabaseRoomKeyRequestCheckRequest,
	fullHistory:    bool,
	memberUserIDs:  [dynamic]int,
	chainDeviceKey: DevicePublicKeyBytes,
}

// ServerProtocolError. Protocol 42 (#137): clientMessageId names the send it refuses, copied from
// that request: a ClientChatMessage (plaintext or sealed), a ClientDirectMessage or a
// ClientSealedDirectMessage the session sent, so its client takes back that message and no other.
// Zero when the error answers anything else, or a send too malformed to read an ID from. Refusals
// of edits and deletes name their message in the text instead (messageRefusal): what they refuse
// is a change of a stored message, which has a server ID. message is owned once decoded.
ProtocolErrorResponse :: struct {
	message:         string,
	clientMessageId: ClientMessageID,
}

// A ProtocolErrorResponse that names a message and refuses nothing (#329): the server lost its
// database connection before the answer came, and looks once it has another. The message stays in
// flight. The next answer is its echo or another refusal, MESSAGE_NOT_STORED_MESSAGE as a rule;
// when the connection to the server ends before that, the conversation's history has the answer.
// So it is with a server that is stopping, which says the same.
MESSAGE_OUTCOME_UNKNOWN_MESSAGE ::
	"The server does not know yet whether this message was stored; " +
	"it will appear in its conversation if it was"
// The server looked: nothing was stored, and nothing will be. An edit's or a delete's names the
// message (messageRefusal).
MESSAGE_NOT_STORED_MESSAGE :: "This message was not stored; you can send it again"
MESSAGE_CHANGE_NOT_STORED_MESSAGE :: "This change was not stored; you can try it again"
