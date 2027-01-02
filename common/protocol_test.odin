package common

import "core:encoding/cbor"
import "core:fmt"
import "core:strings"
import "core:testing"

// Wire values of every MessageType member the client or server sends or dispatches today.
// MessageType numbers itself automatically, so inserting or removing a member upstream of
// these silently renumbers them and breaks every peer built from the old enum. Add a member
// here when it goes on the wire; never edit an existing value. testEveryLiveMessageTypeIsPinned
// checks that none is missing.
PINNED_MESSAGE_TYPE_VALUES := [?]struct {
	messageType: MessageType,
	value:       int,
} {
	{.None, 0},
	// Ping is an accepted keepalive nothing answers; Pong is a retired placeholder (#106).
	{.Ping, 10},
	{.Pong, 11},
	{.ClientHello, 12},
	{.ServerHello, 13},
	{.ClientRegister, 14},
	{.ServerRegisterResponse, 15},
	{.ServerAuthChallenge, 16},
	{.ClientAuthRequest, 17},
	{.ServerAuthSuccess, 18},
	{.ServerAuthFailure, 19},
	{.EncryptedPacket, 20},
	{.ClientListRooms, 44},
	{.ServerListRooms, 45},
	{.ClientFetchRoomHistory, 46},
	{.ServerRoomHistory, 47},
	{.ClientLeaveRoom, 36},
	{.ClientCreateRoom, 51},
	{.ServerCreateRoom, 52},
	{.ClientDeleteRoom, 53},
	{.ServerDeleteRoom, 54},
	{.ClientEditRoom, 55},
	{.ServerEditRoom, 56},
	{.ClientAddRoomMember, 57},
	{.ClientRemoveRoomMember, 58},
	{.ServerRoomMemberAdded, 59},
	{.ServerRoomMemberRemoved, 60},
	{.ServerRoomMembershipChanged, 61},
	{.ClientChatMessage, 62},
	{.ServerChatMessage, 63},
	{.ClientDirectMessage, 68},
	{.ServerDirectMessage, 69},
	{.ClientUserList, 106},
	{.ServerUserList, 107},
	{.ClientStoreFile, 120},
	{.ServerStoreFileResponse, 121},
	{.ServerProtocolError, 122},
	// Retired placeholders (attachments plan D24): never sent, pinned so nothing reuses them.
	{.ClientUploadFile, 123},
	{.ServerUploadFileResponse, 124},
	{.ClientDownloadFile, 125},
	{.ServerDownloadFileResponse, 126},
	{.ClientDeleteFile, 127},
	{.ServerDeleteFileResponse, 128},
	{.ClientFetchDirectHistory, 136},
	{.ServerDirectHistory, 137},
	{.ClientListDirectConversations, 138},
	{.ServerDirectConversations, 139},
	{.ServerUserPresence, 140},
	{.ClientJoinVoice, 141},
	{.ClientLeaveVoice, 142},
	{.ClientVoiceState, 143},
	{.ServerVoiceParticipants, 144},
	{.ServerVoiceJoinRejected, 145},
	{.ServerVoiceLeft, 146},
	{.ClientMarkRead, 147},
	{.ServerReadMarker, 148},
	{.ClientAdminSetRole, 149},
	{.ClientAdminRenameUser, 150},
	{.ClientAdminKickUser, 151},
	{.ClientAdminBanUser, 152},
	{.ServerAdminActionResult, 153},
	{.ServerUserUpdated, 154},
	{.ServerAccountUpdated, 155},
	{.ServerSessionEnded, 156},
	{.ClientFetchRoomMembers, 157},
	{.ServerRoomMembers, 158},
	{.ClientAdminListRooms, 159},
	{.ServerAdminRooms, 160},
	{.ClientPublishEncryptionKey, 161},
	{.ClientFetchUserKeys, 162},
	{.ServerUserKeys, 163},
	{.ServerUserKeyChanged, 164},
	{.ClientSealedDirectMessage, 165},
	{.ServerSealedDirectMessage, 166},
	{.ClientAppendRoomLog, 167},
	{.ClientFetchRoomLog, 168},
	{.ServerRoomLog, 169},
	{.ClientRoomKeyEnvelope, 170},
	{.ServerRoomKeyEnvelope, 171},
	{.ClientFetchRoomKeys, 172},
	{.ServerRoomKeys, 173},
	{.ClientRequestRoomKey, 174},
	{.ServerRoomKeyRequest, 175},
	{.ClientVoiceKey, 176},
	{.ServerVoiceKey, 177},
	{.ClientRequestVoiceKey, 178},
	{.ServerVoiceKeyRequest, 179},
	{.ClientAdminListRoles, 180},
	{.ServerRoleList, 181},
	{.ClientAdminSaveRole, 182},
	{.ClientAdminDeleteRole, 183},
	{.ClientAdminSetUserRoles, 184},
	{.ServerRoleUpdated, 185},
	{.ServerRoleDeleted, 186},
	{.ClientAdminSetRoomPermissions, 187},
	{.ClientAdminFetchRoomPermissions, 188},
	{.ServerAdminRoomPermissions, 189},
	// Protocol 25 (#43 G1): registration.
	{.ServerRegistrationRequired, 190},
	{.ClientAdminSetRegistrationMode, 191},
	{.ServerRegistrationMode, 192},
	{.ClientCreateInvite, 193},
	{.ServerInviteCreated, 194},
	{.ClientListInvites, 195},
	{.ServerInviteList, 196},
	{.ClientRevokeInvite, 197},
	{.ClientListRegistrationRequests, 198},
	{.ServerRegistrationRequests, 199},
	{.ClientDecideRegistration, 200},
	{.ServerRegistrationRequestUpdated, 201},
	{.ClientAdminSetRestricted, 202},
	// Protocol 26 (attachments F1).
	{.ClientAttachmentUploadBegin, 203},
	{.ServerAttachmentUploadReady, 204},
	{.ClientAttachmentUploadResume, 205},
	{.ClientAttachmentUploadFinish, 206},
	{.ServerAttachmentUploadDone, 207},
	{.ClientAttachmentDownload, 208},
	{.ServerAttachmentDownloadBegin, 209},
	{.ClientAttachmentCancel, 210},
	{.ServerAttachmentRefused, 211},
	// Protocol 28 (attachments F3).
	{.ClientAdminAttachmentUsage, 212},
	{.ServerAdminAttachmentUsage, 213},
	{.ClientAdminRemoveAttachment, 214},
	{.ServerAttachmentRemoved, 215},
	// Protocol 29 (#138: the attachment removal log).
	{.ClientAdminListAttachmentRemovals, 216},
	{.ServerAdminAttachmentRemovals, 217},
	// Protocol 30 (#76: editing and deleting messages).
	{.ClientEditRoomMessage, 218},
	{.ServerRoomMessageEdited, 219},
	{.ClientDeleteRoomMessage, 220},
	{.ServerRoomMessageDeleted, 221},
	{.ClientEditDirectMessage, 222},
	{.ServerDirectMessageEdited, 223},
	{.ClientDeleteDirectMessage, 224},
	{.ServerDirectMessageDeleted, 225},
	{.ClientFetchMessageEdits, 226},
	{.ServerMessageEdits, 227},
	// Protocol 31 (#73: room changes for room managers).
	{.ServerAdminRoomChanged, 228},
	// Protocol 34 (#78: rejecting a key envelope that does not open).
	{.ClientRejectRoomKeyEnvelope, 229},
	// Protocol 35 (#196: repairing a damaged member log).
	{.ClientAdminRoomLogStatus, 230},
	{.ServerAdminRoomLogStatus, 231},
	{.ClientAdminTruncateRoomLog, 232},
	// Protocol 36 (#89: video and screen sharing; reserved until the video packages land).
	{.ClientVideoStart, 233},
	{.ClientVideoStop, 234},
	{.ServerVideoStartRejected, 235},
	{.ServerVideoStreams, 236},
	{.ServerVideoStreamEnded, 237},
	{.ClientVideoSubscribe, 238},
	{.ClientVideoKeyframeRequest, 239},
	{.ServerVideoKeyframeRequest, 240},
	{.ServerVideoBitrate, 241},
	{.ClientVideoReceiverReport, 242},
	{.ClientAdminSetVideoSettings, 243},
	{.ServerVideoSettings, 244},
	// Protocol 37 (#237: the server's video load in Admin → Video).
	{.ClientAdminVideoLoad, 245},
	{.ServerAdminVideoLoad, 246},
	// Protocol 43 (#259: the digests of the pinned accounts' bundles at sign-in).
	{.ClientFetchUserKeyDigests, 247},
	{.ServerUserKeyDigests, 248},
	// Protocol 44 (#232: the relay's drops, told to the sender).
	{.ServerVideoDrops, 249},
	// Protocol 47 (#113: the role hierarchy, the moderation log and the bans).
	{.ClientAdminMoveRole, 250},
	{.ClientAdminListModerationLog, 251},
	{.ServerAdminModerationLog, 252},
	{.ClientAdminListBans, 253},
	{.ServerAdminBans, 254},
	// Protocol 48 (#267: message reports).
	{.ClientReportMessage, 255},
	{.ServerMessageReportResult, 256},
	{.ClientListMessageReports, 257},
	{.ServerMessageReports, 258},
	{.ClientCloseMessageReport, 259},
	{.ServerMessageReportChanged, 260},
	// Protocol 49 (#85, F0: an envelope with a wrap for an outdated key is refused by name).
	{.ServerSealRefused, 261},
	// Protocol 50 (#86: several devices per account).
	{.ClientConfirmSignIn, 262},
	{.ServerDeviceListRequired, 263},
	{.ServerDeviceRefused, 264},
	{.ClientStoreDeviceLists, 265},
	{.ClientFetchDeviceLists, 266},
	{.ServerDeviceLists, 267},
	{.ServerUserDevicesChanged, 268},
	// Protocol 53 (#85, F2: message sync).
	{.ClientSyncMessages, 269},
	{.ServerSyncedMessages, 270},
	{.ClientFetchChangedDirects, 271},
	{.ServerChangedDirects, 272},
	{.ClientSyncMarks, 273},
	{.ClientHeldKeys, 274},
	{.ClientEnvelopeWraps, 275},
	{.ServerAccountDevices, 276},
	// Protocol 58 (#230: a moderator stops somebody's video).
	{.ClientAdminStopVideo, 277},
	// Protocol 59: messages between an account's own devices.
	{.ClientOwnDeviceMessage, 278},
	{.ServerOwnDeviceMessageResult, 279},
	{.ClientFetchOwnDeviceMessages, 280},
	{.ServerOwnDeviceMessages, 281},
	{.ClientConfirmOwnDeviceMessages, 282},
	// Protocol 60: whom a lost device let into an encrypted room.
	{.ClientRemoveAddedByLost, 283},
	{.ServerRemoveAddedByLostResult, 284},
	// Protocol 62 (#467: a new account in the place of an old one).
	{.ClientAdminListNewAccounts, 285},
	{.ServerAdminNewAccounts, 286},
	{.ClientAdminReplaceAccount, 287},
	{.ServerAdminReplacedAccount, 288},
}

// Enums carried as numbers inside payloads (protocol 14). Like MessageType, their values are
// the wire format: never renumber them.
@(test)
testPayloadEnumWireValuesArePinned :: proc(t: ^testing.T) {
	_ = t
	assert(
		int(RoomType.Container) == 0 &&
		int(RoomType.Chat) == 1 &&
		int(RoomType.Voice) == 2 &&
		int(RoomType.ChatAndVoice) == 3 &&
		int(RoomType.Forum) == 4,
		"expected RoomType to stay Container 0, Chat 1, Voice 2, ChatAndVoice 3, Forum 4",
	)
	assert(
		int(AdminAction.SetRole) == 0 &&
		int(AdminAction.Rename) == 1 &&
		int(AdminAction.Kick) == 2 &&
		int(AdminAction.Ban) == 3,
		"expected AdminAction to stay SetRole 0, Rename 1, Kick 2, Ban 3",
	)
	assert(
		int(AdminAction.SetRestricted) == 10 && int(AdminAction.RemoveAttachment) == 11,
		fmt.tprintf(
			"expected AdminAction SetRestricted 10 and RemoveAttachment 11, got %d and %d",
			int(AdminAction.SetRestricted),
			int(AdminAction.RemoveAttachment),
		),
	)
	assert(
		int(AdminAction.TruncateRoomLog) == 12,
		fmt.tprintf("expected AdminAction TruncateRoomLog 12, got %d", int(AdminAction.TruncateRoomLog)),
	)
	assert(
		int(AdminAction.SetVideoSettings) == 13,
		fmt.tprintf(
			"expected AdminAction SetVideoSettings 13, got %d",
			int(AdminAction.SetVideoSettings),
		),
	)
	assert(
		int(AdminAction.StopVideo) == 15,
		fmt.tprintf("expected AdminAction StopVideo 15, got %d", int(AdminAction.StopVideo)),
	)
	assert(
		int(AdminAction.ReplaceAccount) == 16,
		fmt.tprintf("expected ReplaceAccount 16, got %d", int(AdminAction.ReplaceAccount)),
	)
	// Protocol 36 (#89): the video enums carried as numbers in payloads and fragments.
	assert(
		int(VideoQuality.Off) == 0 &&
		int(VideoQuality.Paused) == 1 &&
		int(VideoQuality.Low) == 2 &&
		int(VideoQuality.Full) == 3,
		"expected VideoQuality to stay Off 0, Paused 1, Low 2, Full 3",
	)
	assert(
		int(VideoStreamKind.Camera) == 0 &&
		int(VideoStreamKind.Screen) == 1 &&
		int(VideoStreamKind.ScreenSound) == 2,
		"expected VideoStreamKind to stay Camera 0, Screen 1, ScreenSound 2",
	)
	assert(
		int(VideoCodec.VP9) == 1 && int(VideoCodec.Opus) == 2,
		"expected VideoCodec to stay VP9 1, Opus 2",
	)
	// Protocol 43 (#260): UserSummary.encryptionKey, also the number the server's SQL writes
	// (DATABASE_ENCRYPTION_KEY_STATUS_SQL).
	assert(
		int(EncryptionKeyStatus.None) == 0 &&
		int(EncryptionKeyStatus.Outdated) == 1 &&
		int(EncryptionKeyStatus.Current) == 2,
		"expected EncryptionKeyStatus to stay None 0, Outdated 1, Current 2",
	)
	// Protocol 44 (#232): ServerVideoDrops carries drop reasons as numbers. Append new reasons at
	// the end of the enum.
	dropReasons := [?]VideoDropReason {
		.UnknownPeer,
		.NotInRoom,
		.RateLimited,
		.ByteLimited,
		.Malformed,
		.Replayed,
		.TooOld,
		.BadTag,
		.Inactive,
		.MalformedFragment,
		.UnknownKind,
		.UnknownCodec,
		.WrongRoom,
		.NoStream,
		.WrongCodec,
		.NotSealed,
		.UnexpectedSeal,
		.StreamRateLimited,
	}
	for reason, value in dropReasons {
		assert(
			int(reason) == value,
			fmt.tprintf("expected VideoDropReason %v to stay %d, got %d", reason, value, int(reason)),
		)
	}
	assert(
		len(VideoDropReason) == len(dropReasons),
		"expected every VideoDropReason value pinned here",
	)
	// Protocol 35 (#196): RoomLogStatus.error carries a RoomLogError as a number. Append new
	// errors at the end of the enum.
	assert(
		int(RoomLogError.None) == 0 &&
		int(RoomLogError.Truncated) == 3 &&
		int(RoomLogError.VersionNotNext) == 18 &&
		int(RoomLogError.BadSignature) == 25 &&
		int(RoomLogError.Rollback) == 41 &&
		int(RoomLogError.ManagerStillMember) == 42 &&
		int(RoomLogError.FormatNotAllowed) == 43 &&
		int(RoomLogError.NoDeviceChange) == 52 &&
		len(RoomLogError) == 53,
		fmt.tprintf(
			"expected RoomLogError None 0, Truncated 3, VersionNotNext 18, BadSignature 25, " +
			"Rollback 41, ManagerStillMember 42, FormatNotAllowed 43, NoDeviceChange 52 and " +
			"53 values, got %d, %d, %d, %d, %d, %d, %d, %d and %d",
			int(RoomLogError.None),
			int(RoomLogError.Truncated),
			int(RoomLogError.VersionNotNext),
			int(RoomLogError.BadSignature),
			int(RoomLogError.Rollback),
			int(RoomLogError.ManagerStillMember),
			int(RoomLogError.FormatNotAllowed),
			int(RoomLogError.NoDeviceChange),
			len(RoomLogError),
		),
	)
	assert(
		int(SessionEndedKind.Kicked) == 0 && int(SessionEndedKind.Banned) == 1,
		"expected SessionEndedKind to stay Kicked 0, Banned 1",
	)
	// Protocol 15, and rooms.access / rooms.history_visibility in the database.
	assert(
		int(RoomAccess.Public) == 1 &&
		int(RoomAccess.MemberInvite) == 2 &&
		int(RoomAccess.AdminInvite) == 3 &&
		int(RoomAccess.Role) == 4,
		"expected RoomAccess to stay Public 1, MemberInvite 2, AdminInvite 3, Role 4",
	)
	assert(
		int(RoomHistoryVisibility.FromJoin) == 1 && int(RoomHistoryVisibility.Full) == 2,
		"expected RoomHistoryVisibility to stay FromJoin 1, Full 2",
	)
	// Protocol 31 (#73).
	assert(
		int(AdminRoomChange.Created) == 0 &&
		int(AdminRoomChange.Edited) == 1 &&
		int(AdminRoomChange.Deleted) == 2 &&
		int(AdminRoomChange.Members) == 3 &&
		int(AdminRoomChange.Permissions) == 4,
		"expected AdminRoomChange to stay Created 0, Edited 1, Deleted 2, Members 3, Permissions 4",
	)
}

@(test)
testRoomAccessModesAndHistoryVisibility :: proc(t: ^testing.T) {
	_ = t
	for access in RoomAccess {
		assert(roomAccessIsSupported(access), fmt.tprintf("expected %v supported", access))
	}
	assert(
		!roomAccessIsSupported(RoomAccess(0)) && !roomAccessIsSupported(RoomAccess(5)),
		"expected 0 and 5 to be no access mode",
	)
	assert(
		!roomHistoryVisibilityIsSupported(RoomHistoryVisibility(0)) &&
		!roomHistoryVisibilityIsSupported(RoomHistoryVisibility(3)),
		"expected 0 and 3 to be no history setting",
	)
	assert(
		roomEffectiveHistoryVisibility(.Public, .FromJoin) == .Full &&
		roomEffectiveHistoryVisibility(.MemberInvite, .FromJoin) == .FromJoin &&
		roomEffectiveHistoryVisibility(.AdminInvite, .Full) == .Full,
		"expected Public rooms to read full history and invite rooms their own setting",
	)
}

// The protocol 15 payloads survive CBOR, and the owned ones free cleanly.
@(test)
testRoomAccessPayloadsRoundTrip :: proc(t: ^testing.T) {
	_ = t
	{
		encoded, err := cbor.marshal(
			ClientCreateRoomPayload {
				name = "secret",
				roomType = .Chat,
				access = .AdminInvite,
				historyVisibility = .Full,
				creatorJoins = true,
			},
		)
		assert(err == nil, "expected ClientCreateRoomPayload encoding to succeed")
		defer delete(encoded)
		decoded: ClientCreateRoomPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected the create to decode")
		defer delete(decoded.name)
		defer delete(decoded.description)
		assert(
			decoded.access == .AdminInvite &&
			decoded.historyVisibility == .Full &&
			decoded.creatorJoins,
			fmt.tprintf("expected the access fields to survive, got %v", decoded),
		)
	}
	{
		userIDs := make([dynamic]int)
		defer delete(userIDs)
		append(&userIDs, 3, 5)
		encoded, err := cbor.marshal(ServerRoomMembersPayload{roomId = 9, userIds = userIDs})
		assert(err == nil, "expected ServerRoomMembersPayload encoding to succeed")
		defer delete(encoded)
		decoded: ServerRoomMembersPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected the members to decode")
		defer ServerRoomMembersPayload_deinit(&decoded)
		assert(
			decoded.roomId == 9 &&
			len(decoded.userIds) == 2 &&
			decoded.userIds[0] == 3 &&
			decoded.userIds[1] == 5,
			fmt.tprintf("expected room 9 with 3 and 5, got %v", decoded),
		)
	}
	{
		rooms := make([dynamic]AdminRoomSummary)
		defer delete(rooms)
		append(
			&rooms,
			AdminRoomSummary {
				room = {id = 4, name = "ops", access = .AdminInvite, historyVisibility = .FromJoin},
				memberCount = 2,
			},
		)
		encoded, err := cbor.marshal(ServerAdminRoomsPayload{rooms = rooms})
		assert(err == nil, "expected ServerAdminRoomsPayload encoding to succeed")
		defer delete(encoded)
		decoded: ServerAdminRoomsPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected the admin rooms to decode")
		defer ServerAdminRoomsPayload_deinit(&decoded)
		assert(
			len(decoded.rooms) == 1 &&
			decoded.rooms[0].room.name == "ops" &&
			decoded.rooms[0].room.access == .AdminInvite &&
			!decoded.rooms[0].isMember &&
			decoded.rooms[0].memberCount == 2,
			fmt.tprintf("expected the ops room, got %v", decoded),
		)
	}
}

@(test)
testOnlyChatVoiceAndBothRoomTypesAreSupported :: proc(t: ^testing.T) {
	_ = t
	Case :: struct {
		roomType:  RoomType,
		supported: bool,
		chat:      bool,
		voice:     bool,
	}
	cases := [?]Case {
		{.Container, false, false, false},
		{.Chat, true, true, false},
		{.Voice, true, false, true},
		{.ChatAndVoice, true, true, true},
		{.Forum, false, false, false},
		{RoomType(9), false, false, false},
	}
	for testCase in cases {
		assert(
			roomTypeIsSupported(testCase.roomType) == testCase.supported &&
			roomTypeAllowsChat(testCase.roomType) == testCase.chat &&
			roomTypeAllowsVoice(testCase.roomType) == testCase.voice,
			fmt.tprintf("expected %v to be %v", testCase.roomType, testCase),
		)
	}
}

// Every admin payload survives CBOR with its owned strings (protocol 14).
@(test)
testAdminPayloadsRoundTripOverCBOR :: proc(t: ^testing.T) {
	_ = t
	{
		encoded, err := cbor.marshal(ClientAdminSetRolePayload{userId = 7, isAdmin = true})
		assert(err == nil, "expected ClientAdminSetRolePayload encoding to succeed")
		defer delete(encoded)
		decoded: ClientAdminSetRolePayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected set-role decoding")
		assert(
			decoded == ClientAdminSetRolePayload{userId = 7, isAdmin = true},
			fmt.tprintf("expected user 7 made admin, got %v", decoded),
		)
	}
	{
		original := ClientAdminRenameUserPayload {
			userId   = 7,
			nickname = "renamed",
			locked   = true,
		}
		encoded, err := cbor.marshal(original)
		assert(err == nil, "expected ClientAdminRenameUserPayload encoding to succeed")
		defer delete(encoded)
		decoded: ClientAdminRenameUserPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected rename decoding")
		defer ClientAdminRenameUserPayload_deinit(&decoded)
		assert(
			decoded.userId == 7 && decoded.nickname == "renamed" && decoded.locked,
			fmt.tprintf("expected user 7 renamed and locked, got %v", decoded),
		)
	}
	{
		encoded, err := cbor.marshal(ClientAdminKickUserPayload{userId = 7, reason = "calm down"})
		assert(err == nil, "expected ClientAdminKickUserPayload encoding to succeed")
		defer delete(encoded)
		decoded: ClientAdminKickUserPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected kick decoding")
		defer ClientAdminKickUserPayload_deinit(&decoded)
		assert(
			decoded.userId == 7 && decoded.reason == "calm down",
			fmt.tprintf("expected user 7 kicked, got %v", decoded),
		)
	}
	{
		encoded, err := cbor.marshal(
			ClientAdminStopVideoPayload{userId = 7, reason = "not in this room"},
		)
		assert(err == nil, "expected ClientAdminStopVideoPayload encoding to succeed")
		defer delete(encoded)
		decoded: ClientAdminStopVideoPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected video stop decoding")
		defer ClientAdminStopVideoPayload_deinit(&decoded)
		assert(
			decoded.userId == 7 && decoded.reason == "not in this room",
			fmt.tprintf("expected user 7's video stopped, got %v", decoded),
		)
	}
	{
		encoded, err := cbor.marshal(
			ClientAdminBanUserPayload{userId = 7, banned = true, reason = "spam"},
		)
		assert(err == nil, "expected ClientAdminBanUserPayload encoding to succeed")
		defer delete(encoded)
		decoded: ClientAdminBanUserPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected ban decoding")
		defer ClientAdminBanUserPayload_deinit(&decoded)
		assert(
			decoded.userId == 7 && decoded.banned && decoded.reason == "spam",
			fmt.tprintf("expected user 7 banned for spam, got %v", decoded),
		)
	}
	{
		// Protocol 32 (#72): the encrypted rooms a ban could not remove the account from.
		failed := make([dynamic]int, 0, 2)
		defer delete(failed)
		append(&failed, 4, 9)
		original := ServerAdminActionResultPayload {
			action        = .Ban,
			userId        = 7,
			message       = "bob is banned",
			failedRoomIds = failed,
		}
		encoded, err := cbor.marshal(original)
		assert(err == nil, "expected ServerAdminActionResultPayload encoding to succeed")
		defer delete(encoded)
		decoded: ServerAdminActionResultPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected admin result decoding")
		defer ServerAdminActionResultPayload_deinit(&decoded)
		assert(
			decoded.action == .Ban && decoded.userId == 7 && decoded.message == "bob is banned" &&
			len(decoded.failedRoomIds) == 2 &&
			decoded.failedRoomIds[0] == 4 &&
			decoded.failedRoomIds[1] == 9,
			fmt.tprintf("expected the ban result with rooms 4 and 9, got %v", decoded),
		)
	}
	{
		original := ServerUserUpdatedPayload {
			user = {id = 7, nickname = "bob", isOnline = true, isAdmin = true, isBanned = false},
		}
		encoded, err := cbor.marshal(original)
		assert(err == nil, "expected ServerUserUpdatedPayload encoding to succeed")
		defer delete(encoded)
		decoded: ServerUserUpdatedPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected user update decoding")
		defer ServerUserUpdatedPayload_deinit(&decoded)
		assert(
			decoded.user.id == 7 &&
			decoded.user.nickname == "bob" &&
			decoded.user.isOnline &&
			decoded.user.isAdmin &&
			!decoded.user.isBanned,
			fmt.tprintf("expected bob online and admin, got %v", decoded),
		)
	}
	{
		original := ServerAccountUpdatedPayload {
			isAdmin        = true,
			nickname       = "bob",
			nicknameLocked = true,
		}
		encoded, err := cbor.marshal(original)
		assert(err == nil, "expected ServerAccountUpdatedPayload encoding to succeed")
		defer delete(encoded)
		decoded: ServerAccountUpdatedPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected account update decoding")
		defer ServerAccountUpdatedPayload_deinit(&decoded)
		assert(
			decoded.isAdmin && decoded.nickname == "bob" && decoded.nicknameLocked,
			fmt.tprintf("expected an admin with a locked name, got %v", decoded),
		)
	}
	for kind in SessionEndedKind {
		encoded, err := cbor.marshal(ServerSessionEndedPayload{kind = kind, reason = "bye"})
		assert(err == nil, "expected ServerSessionEndedPayload encoding to succeed")
		defer delete(encoded)
		decoded: ServerSessionEndedPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected session end decoding")
		defer ServerSessionEndedPayload_deinit(&decoded)
		assert(
			decoded.kind == kind && decoded.reason == "bye",
			fmt.tprintf("expected %v with reason bye, got %v", kind, decoded),
		)
	}
}

@(test)
testMessageTypeWireValuesArePinned :: proc(t: ^testing.T) {
	_ = t
	for pinned in PINNED_MESSAGE_TYPE_VALUES {
		actual := int(pinned.messageType)
		assert(
			actual == pinned.value,
			fmt.tprintf(
				"expected MessageType.%v to stay %d on the wire, got %d",
				pinned.messageType,
				pinned.value,
				actual,
			),
		)
	}
}

// Every live member is pinned above, so a new one fails here until it is. Members nobody sends
// are retired placeholders (#33), which may be pinned too, as fixed points in the numbering.
@(test)
testEveryLiveMessageTypeIsPinned :: proc(t: ^testing.T) {
	_ = t
	for messageType in MessageType {
		if messageTypeIsRetired(messageType) {
			continue
		}
		pinned := false
		for entry in PINNED_MESSAGE_TYPE_VALUES {
			pinned ||= entry.messageType == messageType
		}
		assert(
			pinned,
			fmt.tprintf("expected live MessageType.%v (%d) pinned", messageType, int(messageType)),
		)
	}
}

@(test)
testStoredChatMessageCarriesSenderNicknameOverCBOR :: proc(t: ^testing.T) {
	_ = t
	original := ServerChatMessagePayload {
		id             = 7,
		senderId       = 3,
		senderNickname = "hay-user",
		roomId         = GENERAL_ROOM_ID,
		timestamp      = "2026-11-05 00:00:00+00",
		content        = "hello",
	}
	encoded, encodeErr := cbor.marshal(original)
	assert(encodeErr == nil, "expected chat payload encoding to succeed")
	defer delete(encoded)

	decoded: ServerChatMessagePayload
	assert(cbor.unmarshal(encoded, &decoded) == nil, "expected chat payload decoding to succeed")
	defer ServerChatMessagePayload_deinit(&decoded)
	assert(
		decoded.senderNickname == original.senderNickname,
		fmt.tprintf("expected nickname %q, got %q", original.senderNickname, decoded.senderNickname),
	)
	assert(decoded.senderId == original.senderId, "expected sender ID to survive the round trip")
}

@(test)
testProtocolVersionIsEighteenForEncryptedRoomLogs :: proc(t: ^testing.T) {
	_ = t
	// 8 added ServerAuthSuccess.isAdmin; 9 changed the transport key schedule; 10 added the
	// voice control messages and the kind-bound voice AAD; 11 added read markers; 12 added
	// ServerVoiceParticipants.recipientJoined; 13 added ClientJoinVoice.rejoin and deviceId for
	// one voice session per user; 14 added the admin actions, ServerAuthSuccess.nickname and
	// nicknameLocked, UserSummary.isAdmin and isBanned, and room types; 15 added room access
	// modes, history visibility, member fetches, leaving, and the admin room list; 16 added
	// the account encryption keys (ClientPublishEncryptionKey, ClientFetchUserKeys,
	// ServerUserKeys, ServerUserKeyChanged) and UserSummary.identityPublicKey and
	// hasEncryptionKey; 17 added encrypted direct messages (ClientSealedDirectMessage,
	// ServerSealedDirectMessage), the envelope, client message ID and signature fields of
	// stored messages and conversation summaries, and the signed plaintext fallback; 18 added
	// encrypted rooms and their member log (ClientAppendRoomLog, ClientFetchRoomLog,
	// ServerRoomLog, RoomSummary.encrypted and logVersion, ClientCreateRoomPayload.encrypted,
	// ClientEditRoomPayload.encrypted); 19 added sender chains in encrypted rooms (sealed and
	// clientMessageId on chat messages, ClientRoomKeyEnvelope, ServerRoomKeyEnvelope,
	// ClientFetchRoomKeys, ServerRoomKeys, ClientRequestRoomKey, ServerRoomKeyRequest); 20 added
	// Full history in encrypted rooms (RoomKeyForward envelopes: ClientRoomKeyEnvelope.senderId,
	// RoomKeyEnvelope.forwarderId, ServerRoomKeyRequest.senderId, and key requests relayed to
	// every member); 21 added end-to-end encrypted voice in encrypted rooms (ClientVoiceKey,
	// ServerVoiceKey, ClientRequestVoiceKey, ServerVoiceKeyRequest, the VoiceKey envelope kind and
	// sealed voice payloads); 22 signs every plaintext room message (signature in
	// ClientChatMessage, ServerChatMessage and StoredChatMessage, #90), so peers on 21 or older
	// cannot talk to this build; 23 added roles and server permissions (#95: ServerPermission,
	// RoleSummary, UserSummary.roleIds, permissions in ServerAuthSuccess and
	// ServerAccountUpdated, ClientAdminListRoles ... ServerRoleDeleted, the SaveRole, DeleteRole
	// and SetUserRoles admin actions) and retired the old role placeholders; 24 added room
	// permissions and role rooms (#96: RoomPermission, RoomSummary.myPermissions,
	// RoomAccess.Role, accessRoleIds on ClientCreateRoom and ClientEditRoom,
	// ClientAdminSetRoomPermissions, ClientAdminFetchRoomPermissions, ServerAdminRoomPermissions);
	// 25 added registration (#43 G1: ServerRegistrationRequired, ClientAuthRequest.registering,
	// encrypted ClientRegister{inviteCode, reason} and ServerRegisterResponse{status, message,
	// auth}, invites, sign-up requests, the registration mode, restricted accounts:
	// UserSummary.isRestricted, registrationMode and isRestricted in ServerAuthSuccess, and
	// ClientAdminSetRegistrationMode ... ClientAdminSetRestricted); 26 added attachment
	// transfers (F1: transport v3 with the file channel's keys, ENet channel 5,
	// ClientAttachmentUploadBegin ... ServerAttachmentRefused, the binary chunks of
	// attachment_wire.odin) and retired ClientUploadFile ... ServerDeleteFileResponse; 27 put
	// attachments on messages (F2: AttachmentRef on every room and direct message payload and
	// DirectConversationSummary.lastAttachments, the v2 plaintext signatures, the sealed
	// "attachments" key, RoomPermission.AttachFiles and ServerAuthSuccess.attachments); 28 added
	// attachment moderation (F3: ClientAdminAttachmentUsage ... ServerAttachmentRemoved,
	// AdminAction.RemoveAttachment and ServerAdminActionResult.blobId); 29 added the removal log
	// (#138: ClientAdminListAttachmentRemovals, ServerAdminAttachmentRemovals, and
	// chatMessageId and directMessageId in ServerAttachmentRemoved); 30 added editing and
	// deleting messages (#76: ClientEditRoomMessage ... ServerMessageEdits, and editCount,
	// lastEdit, deleted and deletion on stored messages and conversation summaries); 31 added
	// ServerAdminRoomChanged (#73), so room managers' lists follow every room's changes; 32
	// added ServerAdminActionResult.failedRoomIds (#72: a ban removes the account from every
	// encrypted room it is in and names the rooms it could not change); 33 changed the member
	// log's rules (#195: the server's unsigned RemoveManager, which a ban writes); 34 added
	// ClientRejectRoomKeyEnvelope (#78), so a newcomer drops a forward that does not open and
	// the next one is stored; 35 added repairing a damaged member log (#196:
	// ClientAdminRoomLogStatus, ServerAdminRoomLogStatus, ClientAdminTruncateRoomLog,
	// AdminAction.TruncateRoomLog and ServerAdminActionResult.roomId); 36 added the video wire
	// (#89, V-A: transport v4 with the video channel's keys, ENet channel 3 fragments,
	// ClientVideoStart ... ServerVideoSettings, RoomPermission.ShareCamera and ShareScreen,
	// AdminAction.SetVideoSettings and ServerAuthSuccess.video); 37 added the server's video
	// load for admins (#237: ClientAdminVideoLoad and ServerAdminVideoLoad with VideoLoad); 38
	// made the transport handshake hybrid (#245: transport v5, ClientHello.clientKemPublicKey,
	// ServerHello.serverKemCiphertext and both in ServerHelloProof and ClientAuthProof); 39
	// added the encryption key bundle v2 (#246: kemAlgorithm and kemPublicKey on
	// ClientPublishEncryptionKeyPayload and UserKeyBundle, signed under
	// "haychat-e2ee-encryption-key-v2"); 40 made every envelope version 2 with hybrid
	// ML-KEM-768 + X25519 wraps and delivered room and voice keys split (#247: RoomKeyEnvelope.wrap
	// and ServerVoiceKeyPayload.wrap carry the recipient's own wrap beside the core); 41 added
	// VideoStreamInfo.temporalLayers (#233) and ServerAuthSuccess.videoSession (#231); 42 said why
	// a file was removed (#153, #167: AttachmentRemovalKind in ServerAttachmentRemoved.kind,
	// AttachmentRef.removalKind and ServerAttachmentRefused.removed and removalKind) and which
	// send an error refuses (#137: ProtocolErrorResponse.clientMessageId); 43 added the key
	// digests of the sign-in (#259: ClientFetchUserKeyDigests, ServerUserKeyDigests) and accounts
	// with only a version 1 bundle apart from accounts without one (#260: outdatedUserIds, and
	// UserSummary.encryptionKey in place of hasEncryptionKey); 44
	// added the VideoNack datagram, VideoReceiverReportEntry's fragment counts (#223) and
	// ServerVideoDrops (#232); 45 added ServerPermission.ManageMessages and
	// RoomPermission.ManageMessages (#154), whose holders delete other people's room messages; 46
	// sealed the answer to the sign-in (#290: ServerAuthSuccess, ServerRegistrationRequired and
	// ServerAuthFailure once the session has keys; no payload or enum changed); 47 made role
	// management, kick, ban and rename permissions for roles, limited by rank (#113:
	// RoleSummary.position, ClientAdminMoveRole in place of ClientAdminSaveRole.position), and
	// added the moderation log and the bans; 48 added message reports (#267: ClientReportMessage to
	// ServerMessageReportChanged, message_reports.odin); 49 made every envelope version 3, whose
	// wraps name the key they are for under one tree root and which commits to its message key, as
	// sealed room messages do since their version 2 (#85, F0: RoomKeyEnvelope and
	// ServerVoiceKeyPayload carry wrapPosition and wrapPath), and added ServerSealRefused;
	// 50 added several devices per account (#86:
	// device_protocol.odin with seven messages, ClientHello's clientDeviceKey in place of the
	// identity key, ClientAuthRequest.claims under the signature, key bundles version 3 and the
	// account's key digest without a createdAt); 51 added the moderation log's filter and
	// ModerationAction.InviteRoles, and pages to the bans (#303, moderation.odin); 52 added a
	// picture's size (#142: AttachmentRef.width and height, SealedAttachment's in the seal, the v3
	// labels of plaintext messages); 53 added message sync (#85, F2, message_sync.odin:
	// ClientSyncMessages to ClientSyncMarks, MessageChange on live messages, edits and deletes,
	// RoomSummary.lastChangeId, ServerAuthSuccess.historyId, ServerRoomKeys.upTo, omitSealed on the
	// history requests and sealedOmitted on their rows); 54 made a device sign every message, edit
	// and delete and sealed direct messages for every device of both accounts (#86, MD3,
	// message_signer.odin and direct_message_wraps.odin: signer and ownWrap, leftOutKeys,
	// ClientHeldKeys); 55 put devices into the member log and the room and voice keys (#86, MD4,
	// room_log_devices.odin and envelope_parts.odin: ServerRoomLog.lists, logHash, deviceKey and
	// signer of the key envelopes, ServerRoomKeyRequest.deviceKey, ClientEnvelopeWraps); 56 sealed
	// who signs in (#290, handshake.odin: ClientIdentityPayload in ClientAuthRequest in place of
	// ClientHello's name and device key and the claims, no ServerAuthChallenge, padded answers); 57
	// tells an account's devices which of them are online (#86, MD5: ServerAccountDevices), took
	// deviceId off ClientJoinVoice, and lets an account have several devices; 58 lets who may kick
	// an account stop its video (#230: ClientAdminStopVideo, AdminAction.StopVideo and
	// ModerationAction.StopVideo); 59 added messages between an account's own devices (#86, MD6:
	// own_device_protocol.odin, ClientOwnDeviceMessage to ClientConfirmOwnDeviceMessages); 60 added
	// the server's help against people whom a lost device let into an encrypted room (#86, MD6:
	// lost_device.odin, ClientRemoveAddedByLost and ServerRemoveAddedByLostResult); 61 added the
	// sound of a shared screen (#226: VideoStreamKind.ScreenSound, VideoCodec.Opus and the two
	// screenSound fields of VideoSettings); 62 lets an admin put somebody's new account in the
	// place of their old one (#467, replace_account.odin, four messages, AdminAction and
	// ModerationAction.ReplaceAccount, and three fields of ModerationLogEntry).
	assert(
		protocolVersion == 62,
		fmt.tprintf("expected protocol version 62 for #467, got %d", protocolVersion),
	)
}

// Protocol 42 (#137): ServerProtocolError names the send it refuses. The ID is a byte string
// under this key, all zero when the error answers no message send, and a peer whose error has
// no such key (any older build's handshake refusal) reads as zero.
@(test)
testProtocolErrorNamesTheRefusedSend :: proc(t: ^testing.T) {
	_ = t
	id: ClientMessageID
	for index in 0 ..< len(id) {
		id[index] = u8(index + 1)
	}
	encoded, err := cbor.marshal(
		ProtocolErrorResponse{message = "Room key is out of date", clientMessageId = id},
	)
	assert(err == nil, "expected the error to encode")
	defer delete(encoded)
	assert(
		strings.contains(string(encoded), "clientMessageId"),
		"expected the wire key clientMessageId",
	)
	decoded: ProtocolErrorResponse
	assert(
		cbor.unmarshal(encoded, &decoded, temp_allocator = context.allocator) == nil,
		"expected the error to decode",
	)
	defer delete(decoded.message)
	assert(
		decoded.clientMessageId == id && decoded.message == "Room key is out of date",
		fmt.tprintf("expected the error to round-trip, got %v", decoded),
	)

	Older :: struct {
		message: string,
	}
	older, olderErr := cbor.marshal(Older{message = "Unsupported protocol version"})
	assert(olderErr == nil, "expected the older error to encode")
	defer delete(older)
	fromOlder: ProtocolErrorResponse
	assert(
		cbor.unmarshal(older, &fromOlder, temp_allocator = context.allocator) == nil,
		"expected the older error to decode",
	)
	defer delete(fromOlder.message)
	assert(!clientMessageIDIsSet(fromOlder.clientMessageId), "expected no send to be named")
	toOlder: Older
	assert(cbor.unmarshal(encoded, &toOlder) == nil, "expected an older client to read it")
	defer delete(toOlder.message)
	assert(toOlder.message == "Room key is out of date", "expected the sentence")
}

// Protocol 22 (#90): a plaintext room message carries its client message ID and signature in
// both directions and in history pages.
@(test)
testSignedRoomMessagePayloadsRoundTrip :: proc(t: ^testing.T) {
	_ = t
	id: ClientMessageID
	id[3] = 9
	signature: SignatureBytes
	signature[0] = 1
	signature[63] = 0xfe
	{
		original := ClientChatMessagePayload {
			roomId          = 3,
			content         = "hello",
			clientMessageId = id,
			signature       = signature,
		}
		data, err := cbor.marshal(original)
		assert(err == nil, "expected ClientChatMessagePayload encoding to succeed")
		defer delete(data)
		decoded: ClientChatMessagePayload
		assert(
			cbor.unmarshal(data, &decoded, temp_allocator = context.allocator) == nil,
			"expected the client chat payload to decode",
		)
		defer ClientChatMessagePayload_deinit(&decoded)
		assert(
			decoded.content == "hello" &&
			decoded.clientMessageId == id &&
			decoded.signature == signature,
			fmt.tprintf("expected the signed client message unchanged, got %v", decoded),
		)
	}
	{
		original := ServerChatMessagePayload {
			id              = 5,
			roomId          = 3,
			senderId        = 2,
			content         = "hello",
			clientMessageId = id,
			signature       = signature,
		}
		data, err := cbor.marshal(original)
		assert(err == nil, "expected ServerChatMessagePayload encoding to succeed")
		defer delete(data)
		decoded: ServerChatMessagePayload
		assert(
			cbor.unmarshal(data, &decoded, temp_allocator = context.allocator) == nil,
			"expected the server chat payload to decode",
		)
		defer ServerChatMessagePayload_deinit(&decoded)
		assert(
			decoded.clientMessageId == id && decoded.signature == signature,
			fmt.tprintf("expected the signed server message unchanged, got %v", decoded),
		)
	}
	{
		original := ServerRoomHistoryPayload {
			roomId   = 3,
			messages = make([dynamic]StoredChatMessage, 0, 1),
		}
		defer delete(original.messages)
		append(
			&original.messages,
			StoredChatMessage {
				id = 5,
				senderId = 2,
				roomId = 3,
				content = "hello",
				clientMessageId = id,
				signature = signature,
			},
		)
		data, err := cbor.marshal(original)
		assert(err == nil, "expected ServerRoomHistoryPayload encoding to succeed")
		defer delete(data)
		decoded: ServerRoomHistoryPayload
		assert(
			cbor.unmarshal(data, &decoded, temp_allocator = context.allocator) == nil,
			"expected the history page to decode",
		)
		defer {
			for &message in decoded.messages {
				StoredChatMessage_deinit(&message)
			}
			delete(decoded.messages)
		}
		assert(
			len(decoded.messages) == 1 &&
			decoded.messages[0].clientMessageId == id &&
			decoded.messages[0].signature == signature,
			"expected the stored message's signature unchanged",
		)
	}
}

// Protocol 19: sealed chat messages and key envelopes carry their bytes as byte strings,
// unchanged, and own them once decoded.
@(test)
testRoomChainPayloadsCarryBytesUnchanged :: proc(t: ^testing.T) {
	sealed := []u8{1, 2, 3, 0xff}
	wrap := []u8{7, 8, 9}
	path := []u8{10, 11}
	id: ClientMessageID
	id[0] = 7
	{
		original := ServerChatMessagePayload {
			id = 5,
			roomId = 3,
			senderId = 2,
			clientMessageId = id,
			sealed = sealed,
		}
		data, err := cbor.marshal(original)
		assert(err == nil, "expected ServerChatMessagePayload encoding to succeed")
		defer delete(data)
		decoded: ServerChatMessagePayload
		assert(cbor.unmarshal(data, &decoded) == nil, "expected chat payload to decode")
		defer ServerChatMessagePayload_deinit(&decoded)
		assert(string(decoded.sealed) == string(sealed), "expected sealed bytes unchanged")
		assert(decoded.clientMessageId == id, "expected the client message ID unchanged")
	}
	{
		chainID: ChainID
		chainID[15] = 9
		original := ServerRoomKeysPayload {
			roomId    = 3,
			envelopes = make([dynamic]RoomKeyEnvelope, 0, 1),
			hasMore   = true,
		}
		defer delete(original.envelopes)
		append(
			&original.envelopes,
			RoomKeyEnvelope {
				id = 11,
				roomId = 3,
				epoch = 2,
				senderId = 4,
				chainId = chainID,
				envelope = sealed,
				forwarderId = 6,
				wrap = wrap,
				wrapPosition = 99,
				wrapPath = path,
			},
		)
		data, err := cbor.marshal(original)
		assert(err == nil, "expected ServerRoomKeysPayload encoding to succeed")
		defer delete(data)
		decoded: ServerRoomKeysPayload
		assert(cbor.unmarshal(data, &decoded) == nil, "expected room keys payload to decode")
		defer ServerRoomKeysPayload_deinit(&decoded)
		assert(len(decoded.envelopes) == 1, "expected one envelope")
		got := decoded.envelopes[0]
		assert(
			got.id == 11 && got.epoch == 2 && got.senderId == 4 && got.chainId == chainID,
			"expected the envelope's fields unchanged",
		)
		assert(got.forwarderId == 6, "expected the forwarder unchanged (protocol 20)")
		assert(string(got.envelope) == string(sealed), "expected envelope bytes unchanged")
		assert(string(got.wrap) == string(wrap), "expected the wrap unchanged (protocol 40)")
		own := RoomKeyEnvelope_ownWrap(got)
		assert(
			string(own.wrap) == string(wrap) &&
			own.position == 99 &&
			string(own.path) == string(path),
			"expected the wrap's position and path unchanged (protocol 49)",
		)
		assert(decoded.hasMore, "expected hasMore unchanged")
	}
	{
		// Protocol 40: a voice key arrives as the core and the recipient's own wrap.
		original := ServerVoiceKeyPayload {
			roomId       = 3,
			senderId     = 4,
			epoch        = 2,
			generation   = 1,
			createdAt    = 1_731_600_000,
			envelope     = sealed,
			wrap         = wrap,
			wrapPosition = 1,
			wrapPath     = path,
		}
		data, err := cbor.marshal(original)
		assert(err == nil, "expected ServerVoiceKeyPayload encoding to succeed")
		defer delete(data)
		decoded: ServerVoiceKeyPayload
		assert(cbor.unmarshal(data, &decoded) == nil, "expected the voice key to decode")
		defer ServerVoiceKeyPayload_deinit(&decoded)
		assert(string(decoded.envelope) == string(sealed), "expected the core unchanged")
		assert(string(decoded.wrap) == string(wrap), "expected the wrap unchanged")
		own := ServerVoiceKeyPayload_ownWrap(decoded)
		assert(
			own.position == 1 && string(own.path) == string(path),
			"expected the wrap's position and path unchanged (protocol 49)",
		)
	}
}

// Protocol 49: ServerSealRefused names a message or a chain and the accounts with an outdated
// key, survives CBOR, and anything else is not one.
@(test)
testSealRefusedPayload :: proc(t: ^testing.T) {
	_ = t
	messageID: ClientMessageID
	messageID[7] = 5
	chainID: ChainID
	chainID[3] = 8
	{
		original := ServerSealRefusedPayload {
			clientMessageId = messageID,
			roomId          = 3,
			epoch           = 4,
			chainId         = chainID,
			userIds         = make([dynamic]int, 0, 2),
		}
		append(&original.userIds, 7, 12)
		defer ServerSealRefusedPayload_deinit(&original)
		data, err := cbor.marshal(original)
		assert(err == nil, "expected ServerSealRefusedPayload encoding to succeed")
		defer delete(data)
		decoded: ServerSealRefusedPayload
		assert(cbor.unmarshal(data, &decoded) == nil, "expected the refusal to decode")
		defer ServerSealRefusedPayload_deinit(&decoded)
		assert(
			decoded.clientMessageId == messageID &&
			decoded.roomId == 3 &&
			decoded.epoch == 4 &&
			decoded.chainId == chainID,
			"expected every name unchanged",
		)
		assert(
			len(decoded.userIds) == 2 && decoded.userIds[0] == 7 && decoded.userIds[1] == 12,
			fmt.tprintf("expected accounts 7 and 12, got %v", decoded.userIds[:]),
		)
	}
	many: [SEALED_ENVELOPE_MAX_WRAPS + 1]int
	for &userID, index in many {
		userID = index + 1
	}
	cases := [?]struct {
		what:    string,
		message: ClientMessageID,
		roomID:  int,
		epoch:   int,
		userIDs: []int,
		valid:   bool,
	} {
		{"a message", messageID, 0, 0, {7}, true},
		{"a chain", {}, 3, 4, {7, 12}, true},
		{"a full room", {}, 3, 4, many[:SEALED_ENVELOPE_MAX_WRAPS], true},
		{"too many accounts", {}, 3, 4, many[:], false},
		{"no account", messageID, 0, 0, {}, false},
		{"neither a message nor a chain", {}, 0, 0, {7}, false},
		{"a message and a chain", messageID, 3, 4, {7}, false},
		{"a chain without a room", {}, 0, 4, {7}, false},
		{"a chain without an epoch", {}, 3, 0, {7}, false},
		{"account 0", messageID, 0, 0, {0, 7}, false},
		{"a negative account", messageID, 0, 0, {-1}, false},
		{"an account twice", messageID, 0, 0, {7, 7}, false},
		{"accounts out of order", messageID, 0, 0, {12, 7}, false},
	}
	for refusal in cases {
		payload := ServerSealRefusedPayload {
			clientMessageId = refusal.message,
			roomId          = refusal.roomID,
			epoch           = refusal.epoch,
			chainId         = chainID,
			userIds         = make([dynamic]int, 0, len(refusal.userIDs)),
		}
		append(&payload.userIds, ..refusal.userIDs)
		defer ServerSealRefusedPayload_deinit(&payload)
		assert(
			sealRefusedPayloadIsValid(payload) == refusal.valid,
			fmt.tprintf("%s: expected valid = %v", refusal.what, refusal.valid),
		)
	}
}

// The protocol 18 log payloads carry entries as byte strings, unchanged, and own them once
// decoded.
@(test)
testRoomLogPayloadsCarryEntriesAsByteStrings :: proc(t: ^testing.T) {
	_ = t
	first := make([]u8, 210)
	defer delete(first)
	second := make([]u8, 230)
	defer delete(second)
	for index in 0 ..< len(first) {
		first[index] = u8(index * 5 + 1)
	}
	for index in 0 ..< len(second) {
		second[index] = u8(index * 3 + 2)
	}
	{
		original := ClientAppendRoomLogPayload {
			roomId = 7,
			entry  = first,
		}
		encoded, err := cbor.marshal(original)
		assert(err == nil, "expected ClientAppendRoomLogPayload encoding to succeed")
		defer delete(encoded)
		assert(protocolTestContains(encoded, first), "expected the entry verbatim")
		decoded: ClientAppendRoomLogPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected append decoding")
		defer ClientAppendRoomLogPayload_deinit(&decoded)
		assert(
			decoded.roomId == 7 && string(decoded.entry) == string(first),
			fmt.tprintf("expected every field to survive, got room %d", decoded.roomId),
		)
	}
	{
		entries := make([dynamic][]u8, 0, 2)
		defer delete(entries)
		append(&entries, first, second)
		original := ServerRoomLogPayload {
			roomId       = 7,
			afterVersion = 3,
			entries      = entries,
			headVersion  = 5,
			hasMore      = true,
		}
		encoded, err := cbor.marshal(original)
		assert(err == nil, "expected ServerRoomLogPayload encoding to succeed")
		defer delete(encoded)
		assert(
			protocolTestContains(encoded, first) && protocolTestContains(encoded, second),
			"expected both entries verbatim",
		)
		decoded: ServerRoomLogPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected room log decoding")
		defer ServerRoomLogPayload_deinit(&decoded)
		assert(
			decoded.roomId == 7 &&
			decoded.afterVersion == 3 &&
			decoded.headVersion == 5 &&
			decoded.hasMore &&
			len(decoded.entries) == 2 &&
			string(decoded.entries[0]) == string(first) &&
			string(decoded.entries[1]) == string(second),
			fmt.tprintf("expected every field to survive, got %d entries", len(decoded.entries)),
		)
	}
	{
		original := RoomSummary {
			id         = 4,
			name       = "secret",
			access     = .AdminInvite,
			encrypted  = true,
			logVersion = 9,
		}
		encoded, err := cbor.marshal(original)
		assert(err == nil, "expected RoomSummary encoding to succeed")
		defer delete(encoded)
		decoded: RoomSummary
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected RoomSummary decoding")
		defer delete(decoded.name)
		defer delete(decoded.description)
		assert(
			decoded.encrypted && decoded.logVersion == 9,
			"expected encrypted and logVersion to survive",
		)
	}
}

// The protocol 17 payloads survive CBOR: the envelope is one byte string whose bytes appear
// unchanged in the encoding (never re-encoded), and the fixed-size fields are byte strings.
@(test)
testDirectMessagePayloadsCarryEnvelopesAsByteStrings :: proc(t: ^testing.T) {
	_ = t
	envelope := make([]u8, 300)
	defer delete(envelope)
	for index in 0 ..< len(envelope) {
		envelope[index] = u8(index * 7 + 3)
	}
	clientMessageID: ClientMessageID
	for index in 0 ..< len(clientMessageID) {
		clientMessageID[index] = u8(0xA0 + index)
	}
	{
		original := ClientSealedDirectMessagePayload {
			recipientUserId = 9,
			clientMessageId = clientMessageID,
			envelope        = envelope,
		}
		encoded, err := cbor.marshal(original)
		assert(err == nil, "expected ClientSealedDirectMessagePayload encoding to succeed")
		defer delete(encoded)
		assert(
			protocolTestContains(encoded, envelope) &&
			protocolTestContains(encoded, clientMessageID[:]),
			"expected the envelope and the client message ID verbatim in the encoding",
		)
		assert(
			len(encoded) < len(envelope) + 110,
			fmt.tprintf("expected byte strings, got %d bytes", len(encoded)),
		)
		decoded: ClientSealedDirectMessagePayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected sealed message decoding")
		defer ClientSealedDirectMessagePayload_deinit(&decoded)
		assert(
			decoded.recipientUserId == 9 &&
			decoded.clientMessageId == clientMessageID &&
			string(decoded.envelope) == string(envelope),
			fmt.tprintf("expected every field to survive, got %v", decoded),
		)
	}
	{
		original := ServerSealedDirectMessagePayload {
			id                = 5,
			senderId          = 2,
			senderNickname    = "alice",
			recipientId       = 3,
			recipientNickname = "bob",
			timestamp         = "2026-11-14 10:00:00+00",
			clientMessageId   = clientMessageID,
			envelope          = envelope,
		}
		encoded, err := cbor.marshal(original)
		assert(err == nil, "expected ServerSealedDirectMessagePayload encoding to succeed")
		defer delete(encoded)
		decoded: ServerSealedDirectMessagePayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected server sealed decoding")
		defer ServerSealedDirectMessagePayload_deinit(&decoded)
		assert(
			decoded.id == 5 &&
			decoded.senderNickname == "alice" &&
			decoded.clientMessageId == clientMessageID &&
			string(decoded.envelope) == string(envelope),
			fmt.tprintf("expected every field to survive, got %v", decoded),
		)
	}
	{
		signature: SignatureBytes
		for index in 0 ..< len(signature) {
			signature[index] = u8(index + 1)
		}
		original := ClientDirectMessagePayload {
			recipientUserId = 4,
			content         = "plain",
			clientMessageId = clientMessageID,
			signature       = signature,
		}
		encoded, err := cbor.marshal(original)
		assert(err == nil, "expected ClientDirectMessagePayload encoding to succeed")
		defer delete(encoded)
		decoded: ClientDirectMessagePayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected plaintext decoding")
		defer delete(decoded.content)
		assert(
			decoded.content == "plain" &&
			decoded.clientMessageId == clientMessageID &&
			decoded.signature == signature,
			fmt.tprintf("expected the signature fields to survive, got %v", decoded),
		)
	}
	assert(!clientMessageIDIsSet({}), "expected the zero client message ID to mean none")
	assert(clientMessageIDIsSet(clientMessageID), "expected a random ID to be set")
}

@(private = "file")
protocolTestContains :: proc(haystack, needle: []u8) -> bool {
	if len(needle) == 0 {
		return true
	}
	for start in 0 ..= len(haystack) - len(needle) {
		if string(haystack[start:start + len(needle)]) == string(needle) {
			return true
		}
	}
	return false
}

// A bundle with every byte distinct, so a field moved into another one shows.
@(private = "file")
protocolTestBundle :: proc(userID: int) -> UserKeyBundle {
	bundle := UserKeyBundle {
		userId    = userID,
		createdAt = 1_731_600_000 + u64(userID),
	}
	for index in 0 ..< len(bundle.identityPublicKey) {
		bundle.identityPublicKey[index] = u8(index + userID)
		bundle.encryptionPublicKey[index] = u8(100 + index + userID)
	}
	for index in 0 ..< len(bundle.signature) {
		bundle.signature[index] = u8(200 + index + userID)
	}
	// Protocol 39: the version 2 fields.
	bundle.kemAlgorithm = .MLKEM768
	for index in 0 ..< len(bundle.kemPublicKey) {
		bundle.kemPublicKey[index] = u8(index * 3 + userID)
	}
	return bundle
}

// The protocol 16 payloads survive CBOR, with their keys as fixed-size byte strings.
@(test)
testEncryptionKeyPayloadsRoundTripOverCBOR :: proc(t: ^testing.T) {
	_ = t
	bundle := protocolTestBundle(7)
	{
		original := ClientPublishEncryptionKeyPayload {
			encryptionPublicKey = bundle.encryptionPublicKey,
			createdAt           = bundle.createdAt,
			signature           = bundle.signature,
			kemAlgorithm        = bundle.kemAlgorithm,
			kemPublicKey        = bundle.kemPublicKey,
			deviceLists         = {names = {0 = {0 = 1}, 1 = {0 = 2}}, count = 2},
		}
		encoded, err := cbor.marshal(original)
		assert(err == nil, "expected ClientPublishEncryptionKeyPayload encoding to succeed")
		defer delete(encoded)
		decoded: ClientPublishEncryptionKeyPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected publish decoding")
		assert(
			decoded.encryptionPublicKey == original.encryptionPublicKey &&
			decoded.createdAt == original.createdAt &&
			decoded.signature == original.signature &&
			decoded.kemAlgorithm == .MLKEM768 &&
			decoded.kemPublicKey == original.kemPublicKey &&
			decoded.deviceLists == original.deviceLists,
			"expected every publish field to survive",
		)
		// 32, 64, 1184 and 4 * 16 bytes as byte strings, not arrays of numbers.
		assert(
			len(encoded) < 32 + 64 + KEM_PUBLIC_KEY_SIZE + 64 + 128,
			fmt.tprintf("expected the keys as byte strings, got %d bytes", len(encoded)),
		)
	}
	{
		ids := make([dynamic]int, 0, 3)
		defer delete(ids)
		append(&ids, 3, 1, 2)
		encoded, err := cbor.marshal(ClientFetchUserKeysPayload{userIds = ids})
		assert(err == nil, "expected ClientFetchUserKeysPayload encoding to succeed")
		defer delete(encoded)
		decoded: ClientFetchUserKeysPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected fetch decoding")
		defer ClientFetchUserKeysPayload_deinit(&decoded)
		assert(
			len(decoded.userIds) == 3 &&
			decoded.userIds[0] == 3 &&
			decoded.userIds[1] == 1 &&
			decoded.userIds[2] == 2,
			fmt.tprintf("expected the IDs in order, got %v", decoded.userIds),
		)
	}
	{
		keys := make([dynamic]UserKeyBundle, 0, 2)
		defer delete(keys)
		append(&keys, bundle, protocolTestBundle(9))
		missing := make([dynamic]int, 0, 1)
		defer delete(missing)
		append(&missing, 11)
		outdated := make([dynamic]int, 0, 1)
		defer delete(outdated)
		append(&outdated, 12)
		encoded, err := cbor.marshal(
			ServerUserKeysPayload {
				keys = keys,
				missingUserIds = missing,
				outdatedUserIds = outdated,
			},
		)
		assert(err == nil, "expected ServerUserKeysPayload encoding to succeed")
		defer delete(encoded)
		decoded: ServerUserKeysPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected user keys decoding")
		defer ServerUserKeysPayload_deinit(&decoded)
		assert(
			len(decoded.keys) == 2 &&
			decoded.keys[0] == keys[0] &&
			decoded.keys[1] == keys[1] &&
			len(decoded.missingUserIds) == 1 &&
			decoded.missingUserIds[0] == 11 &&
			len(decoded.outdatedUserIds) == 1 &&
			decoded.outdatedUserIds[0] == 12,
			fmt.tprintf("expected both bundles, 11 missing and 12 outdated, got %v", decoded),
		)
	}
	// Protocol 43 (#259): the digest request and its answer.
	{
		ids := make([dynamic]int, 0, 2)
		defer delete(ids)
		append(&ids, 9, 4)
		encoded, err := cbor.marshal(ClientFetchUserKeyDigestsPayload{userIds = ids})
		assert(err == nil, "expected ClientFetchUserKeyDigestsPayload encoding to succeed")
		defer delete(encoded)
		decoded: ClientFetchUserKeyDigestsPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected digest fetch decoding")
		defer ClientFetchUserKeyDigestsPayload_deinit(&decoded)
		assert(
			len(decoded.userIds) == 2 && decoded.userIds[0] == 9 && decoded.userIds[1] == 4,
			fmt.tprintf("expected the IDs in order, got %v", decoded.userIds),
		)
	}
	{
		// A full answer: 64 digests and an ID in each list.
		digests := make([dynamic]UserKeyDigest, 0, USER_KEYS_FETCH_MAX)
		defer delete(digests)
		for index in 0 ..< USER_KEYS_FETCH_MAX {
			append(&digests, UserKeyBundle_digest(protocolTestBundle(1000 + index)))
		}
		missing := make([dynamic]int, 0, 1)
		defer delete(missing)
		append(&missing, 11)
		outdated := make([dynamic]int, 0, 1)
		defer delete(outdated)
		append(&outdated, 12)
		encoded, err := cbor.marshal(
			ServerUserKeyDigestsPayload {
				digests = digests,
				missingUserIds = missing,
				outdatedUserIds = outdated,
			},
		)
		assert(err == nil, "expected ServerUserKeyDigestsPayload encoding to succeed")
		defer delete(encoded)
		decoded: ServerUserKeyDigestsPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected digests decoding")
		defer ServerUserKeyDigestsPayload_deinit(&decoded)
		assert(
			len(decoded.digests) == USER_KEYS_FETCH_MAX &&
			decoded.digests[0] == digests[0] &&
			decoded.digests[USER_KEYS_FETCH_MAX - 1] == digests[USER_KEYS_FETCH_MAX - 1] &&
			len(decoded.missingUserIds) == 1 &&
			decoded.missingUserIds[0] == 11 &&
			len(decoded.outdatedUserIds) == 1 &&
			decoded.outdatedUserIds[0] == 12,
			"expected every digest and both lists to survive",
		)
		// 32 bytes as a byte string plus the names and IDs: the point of the message is
		// its size, against about 1.4 KB for a bundle.
		assert(
			len(encoded) / USER_KEYS_FETCH_MAX < 80,
			fmt.tprintf("expected under 80 bytes a digest, got %d for %d",
				len(encoded), USER_KEYS_FETCH_MAX),
		)
	}
	{
		encoded, err := cbor.marshal(ServerUserKeyChangedPayload{bundle = bundle})
		assert(err == nil, "expected ServerUserKeyChangedPayload encoding to succeed")
		defer delete(encoded)
		decoded: ServerUserKeyChangedPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected key changed decoding")
		assert(decoded.bundle == bundle, "expected the changed bundle to survive")
	}
	{
		original := UserSummary {
			id                = 5,
			nickname          = "keys",
			isOnline          = true,
			identityPublicKey = bundle.identityPublicKey,
			encryptionKey     = .Current,
		}
		encoded, err := cbor.marshal(original)
		assert(err == nil, "expected UserSummary encoding to succeed")
		defer delete(encoded)
		decoded: UserSummary
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected UserSummary decoding")
		defer delete(decoded.nickname)
		assert(
			decoded.id == 5 &&
			decoded.nickname == "keys" &&
			decoded.identityPublicKey == original.identityPublicKey &&
			decoded.encryptionKey == .Current,
			fmt.tprintf("expected the key fields to survive, got %v", decoded),
		)
	}
	// The bundle converts to the verifier's shape field for field.
	converted := UserKeyBundle_toEncryptionKeyBundle(bundle)
	assert(
		converted.identityPublicKey == bundle.identityPublicKey &&
		converted.encryptionPublicKey == bundle.encryptionPublicKey &&
		converted.createdAt == bundle.createdAt &&
		converted.signature == bundle.signature &&
		converted.kemAlgorithm == bundle.kemAlgorithm &&
		converted.kemPublicKey == bundle.kemPublicKey,
		"expected the conversion to keep every field",
	)
}

@(test)
testUserKeysFetchListRules :: proc(t: ^testing.T) {
	_ = t
	full: [USER_KEYS_FETCH_MAX + 1]int
	for index in 0 ..< len(full) {
		full[index] = index + 1
	}
	Case :: struct {
		ids:   []int,
		valid: bool,
	}
	cases := [?]Case {
		{nil, false},
		{[]int{1}, true},
		{[]int{1, 2, 3}, true},
		{full[:USER_KEYS_FETCH_MAX], true},
		{full[:], false},
		{[]int{1, 2, 1}, false},
		{[]int{0}, false},
		{[]int{4, -2}, false},
	}
	for testCase, index in cases {
		assert(
			userKeysFetchIsValid(testCase.ids) == testCase.valid,
			fmt.tprintf("expected case %d (%d IDs) valid=%v", index, len(testCase.ids),
				testCase.valid),
		)
	}
}

// The join survives CBOR, and an older join without rejoin decodes with it false.
@(test)
testClientJoinVoiceCarriesRejoin :: proc(t: ^testing.T) {
	_ = t
	original := ClientJoinVoicePayload {
		roomId = 7,
		muted  = true,
		rejoin = true,
	}
	encoded, encodeErr := cbor.marshal(original)
	assert(encodeErr == nil, fmt.tprintf("expected the join to encode, got %v", encodeErr))
	defer delete(encoded)
	decoded: ClientJoinVoicePayload
	assert(cbor.unmarshal(encoded, &decoded) == nil, "expected the join to decode")
	assert(
		decoded == original,
		fmt.tprintf("expected the join to survive the round trip, got %v", decoded),
	)

	OldJoin :: struct {
		roomId:   int,
		muted:    bool,
		deafened: bool,
	}
	oldEncoded, oldErr := cbor.marshal(OldJoin{roomId = 3})
	assert(oldErr == nil, "expected the old join to encode")
	defer delete(oldEncoded)
	old: ClientJoinVoicePayload
	assert(cbor.unmarshal(oldEncoded, &old) == nil, "expected the old join to decode")
	assert(old.roomId == 3 && !old.rejoin, fmt.tprintf("expected no rejoin, got %v", old))
}

// The retired role placeholders (protocol 23) must stay where they are: removing them would
// renumber every member after them.
@(test)
testRetiredRolePlaceholdersKeepTheirPlace :: proc(t: ^testing.T) {
	_ = t
	assert(
		int(MessageType.ClientGetRoles) == 24 &&
		int(MessageType.ServerUserRoles) == 25 &&
		int(MessageType.ClientGetPermissions) == 26 &&
		int(MessageType.ServerUserPermissions) == 27 &&
		int(MessageType.ClientAddRole) == 28 &&
		int(MessageType.ServerAddedRole) == 29 &&
		int(MessageType.ClientRemoveRole) == 30 &&
		int(MessageType.ServerRemovedRole) == 31,
		fmt.tprintf(
			"expected the retired role placeholders at 24..31, got %d..%d",
			int(MessageType.ClientGetRoles),
			int(MessageType.ServerRemovedRole),
		),
	)
}

// Protocol 23 (#95): server permissions are bit numbers on the wire (a u64 bit_set) and in
// server_roles.permissions. Never renumber them.
@(test)
testServerPermissionWireValuesArePinned :: proc(t: ^testing.T) {
	_ = t
	assert(
		int(ServerPermission.ManageRooms) == 0 &&
		int(ServerPermission.ManageRoomMembers) == 1 &&
		int(ServerPermission.CreateInvites) == 2 &&
		int(ServerPermission.ApproveRegistrations) == 3 &&
		int(ServerPermission.ManageRoles) == 4 &&
		int(ServerPermission.ManageRegistration) == 5 &&
		int(ServerPermission.KickMembers) == 6 &&
		int(ServerPermission.BanMembers) == 7 &&
		int(ServerPermission.RenameMembers) == 8 &&
		int(ServerPermission.ManageMessages) == 9,
		"expected ServerPermission to stay ManageRooms 0 .. RenameMembers 8, ManageMessages 9",
	)
	assert(
		serverPermissionsMask(SERVER_PERMISSIONS_ALL) == 1023,
		fmt.tprintf(
			"expected every permission to be mask 1023, got %d",
			serverPermissionsMask(SERVER_PERMISSIONS_ALL),
		),
	)
	assert(
		serverPermissionsMask(SERVER_PERMISSIONS_ASSIGNABLE) == 991,
		"expected the assignable permissions to be mask 991 (every one but ManageRegistration, 32)",
	)
	assert(
		serverPermissionsFromMask(-1) == SERVER_PERMISSIONS_ALL,
		"expected mask -1 (an admin in the database) to read as every permission",
	)
	assert(
		serverPermissionsFromMask(0b11) == ServerPermissions{.ManageRooms, .ManageRoomMembers},
		"expected mask 3 to read as ManageRooms and ManageRoomMembers",
	)
	assert(
		int(AdminAction.SaveRole) == 4 &&
		int(AdminAction.DeleteRole) == 5 &&
		int(AdminAction.SetUserRoles) == 6 &&
		int(AdminAction.MoveRole) == 14,
		"expected AdminAction to stay SaveRole 4, DeleteRole 5, SetUserRoles 6, MoveRole 14",
	)

	// On the wire the set is one unsigned integer, the mask.
	encoded, err := cbor.marshal(
		ServerAccountUpdatedPayload {
			isAdmin = false,
			nickname = "bob",
			permissions = {.ManageRooms, .CreateInvites},
		},
	)
	assert(err == nil, "expected ServerAccountUpdatedPayload encoding to succeed")
	defer delete(encoded)
	decoded: ServerAccountUpdatedPayload
	assert(cbor.unmarshal(encoded, &decoded) == nil, "expected it to decode")
	defer ServerAccountUpdatedPayload_deinit(&decoded)
	assert(
		decoded.permissions == ServerPermissions{.ManageRooms, .CreateInvites} &&
		decoded.nickname == "bob",
		fmt.tprintf("expected ManageRooms and CreateInvites for bob, got %v", decoded),
	)
}

@(test)
testRoleNamesAreValidated :: proc(t: ^testing.T) {
	_ = t
	for name in ([]string{"mod", "Room managers", "Ünïcødé", "abcdefghijklmnopqrstuvwxyz012345"}) {
		assert(roleNameIsValid(name), fmt.tprintf("expected %q to be a valid role name", name))
	}
	for name in ([]string {
			"",
			"ab",
			" mod",
			"mod ",
			"mo\nd",
			"abcdefghijklmnopqrstuvwxyz0123456",
			"éé",
		}) {
		assert(!roleNameIsValid(name), fmt.tprintf("expected %q to be refused", name))
	}
}

@(test)
testRolePayloadsRoundTripOverCBOR :: proc(t: ^testing.T) {
	_ = t
	roles := make([dynamic]RoleSummary, context.temp_allocator)
	append(
		&roles,
		RoleSummary{id = 1, name = "admin", permissions = SERVER_PERMISSIONS_ALL, builtin = true},
		RoleSummary{id = 4, name = "mods", permissions = {.ManageRoomMembers}, position = 2},
	)
	encoded, err := cbor.marshal(ServerRoleListPayload{roles = roles})
	assert(err == nil, "expected ServerRoleListPayload encoding to succeed")
	defer delete(encoded)
	decoded: ServerRoleListPayload
	assert(cbor.unmarshal(encoded, &decoded) == nil, "expected ServerRoleListPayload to decode")
	defer ServerRoleListPayload_deinit(&decoded)
	assert(
		len(decoded.roles) == 2 &&
		decoded.roles[0].builtin &&
		decoded.roles[0].permissions == SERVER_PERMISSIONS_ALL &&
		decoded.roles[1].name == "mods" &&
		decoded.roles[1].permissions == {.ManageRoomMembers} &&
		decoded.roles[1].position == 2,
		fmt.tprintf("expected admin and mods, got %v", decoded.roles),
	)

	roleIDs := make([dynamic]int, context.temp_allocator)
	append(&roleIDs, 4, 7)
	encodedSet, setErr := cbor.marshal(
		ClientAdminSetUserRolesPayload{userId = 9, roleIds = roleIDs},
	)
	assert(setErr == nil, "expected ClientAdminSetUserRolesPayload encoding to succeed")
	defer delete(encodedSet)
	decodedSet: ClientAdminSetUserRolesPayload
	assert(cbor.unmarshal(encodedSet, &decodedSet) == nil, "expected it to decode")
	defer ClientAdminSetUserRolesPayload_deinit(&decodedSet)
	assert(
		decodedSet.userId == 9 && len(decodedSet.roleIds) == 2 && decodedSet.roleIds[1] == 7,
		fmt.tprintf("expected user 9 with roles 4 and 7, got %v", decodedSet),
	)

	user := UserSummary{id = 9, nickname = "bob", roleIds = roleIDs}
	encodedUser, userErr := cbor.marshal(ServerUserUpdatedPayload{user = user})
	assert(userErr == nil, "expected ServerUserUpdatedPayload encoding to succeed")
	defer delete(encodedUser)
	decodedUser: ServerUserUpdatedPayload
	assert(cbor.unmarshal(encodedUser, &decodedUser) == nil, "expected it to decode")
	defer ServerUserUpdatedPayload_deinit(&decodedUser)
	assert(
		len(decodedUser.user.roleIds) == 2 && decodedUser.user.roleIds[0] == 4,
		fmt.tprintf("expected roles 4 and 7 on bob, got %v", decodedUser.user.roleIds),
	)
}

// The retired voice placeholders must stay where they are: removing them would renumber
// ClientDirectMessage and ServerDirectMessage, which follow them and are on the wire.
@(test)
testRetiredVoiceDataPlaceholdersKeepTheirPlace :: proc(t: ^testing.T) {
	_ = t
	assert(
		int(MessageType.ClientVoiceData) == 64 && int(MessageType.ServerVoiceData) == 65,
		fmt.tprintf(
			"expected the retired voice placeholders at 64 and 65, got %d and %d",
			int(MessageType.ClientVoiceData),
			int(MessageType.ServerVoiceData),
		),
	)
}

@(test)
testAuthSuccessCarriesTheAdminFlagOverCBOR :: proc(t: ^testing.T) {
	_ = t
	for isAdmin in ([]bool{true, false}) {
		encoded, encodeErr := cbor.marshal(
			ServerAuthSuccessPayload {
				userId = 4,
				message = "ok",
				isAdmin = isAdmin,
				nickname = "alice",
				nicknameLocked = !isAdmin,
			},
		)
		assert(encodeErr == nil, "expected ServerAuthSuccessPayload encoding to succeed")
		defer delete(encoded)
		decoded: ServerAuthSuccessPayload
		assert(
			cbor.unmarshal(encoded, &decoded) == nil,
			"expected ServerAuthSuccessPayload decoding to succeed",
		)
		defer ServerAuthSuccessPayload_deinit(&decoded)
		assert(
			decoded.userId == 4 &&
			decoded.message == "ok" &&
			decoded.isAdmin == isAdmin &&
			decoded.nickname == "alice" &&
			decoded.nicknameLocked == !isAdmin,
			fmt.tprintf("expected user 4, \"ok\", isAdmin %v, alice; got %v", isAdmin, decoded),
		)
	}
}

@(test)
testRoomManagementPayloadsRoundTripOverCBOR :: proc(t: ^testing.T) {
	_ = t
	{
		encoded, encodeErr := cbor.marshal(
			ClientCreateRoomPayload{name = "random", description = "Off topic", roomType = .Voice},
		)
		assert(encodeErr == nil, "expected ClientCreateRoomPayload encoding to succeed")
		defer delete(encoded)
		decoded: ClientCreateRoomPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected create decoding to succeed")
		defer delete(decoded.name)
		defer delete(decoded.description)
		assert(
			decoded.name == "random" &&
			decoded.description == "Off topic" &&
			decoded.roomType == .Voice,
			fmt.tprintf("expected random/Off topic as a voice room, got %v", decoded),
		)
	}
	{
		encoded, encodeErr := cbor.marshal(
			ClientEditRoomPayload{roomId = 3, name = "lounge", description = "", roomType = .Chat},
		)
		assert(encodeErr == nil, "expected ClientEditRoomPayload encoding to succeed")
		defer delete(encoded)
		decoded: ClientEditRoomPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected edit decoding to succeed")
		defer delete(decoded.name)
		defer delete(decoded.description)
		assert(
			decoded.roomId == 3 &&
			decoded.name == "lounge" &&
			decoded.description == "" &&
			decoded.roomType == .Chat,
			fmt.tprintf("expected room 3 renamed lounge, got %v", decoded),
		)
	}
	{
		encoded, encodeErr := cbor.marshal(ClientDeleteRoomPayload{roomId = 3})
		assert(encodeErr == nil, "expected ClientDeleteRoomPayload encoding to succeed")
		defer delete(encoded)
		decoded: ClientDeleteRoomPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected delete decoding to succeed")
		assert(decoded.roomId == 3, fmt.tprintf("expected room 3, got %v", decoded))
	}
	{
		original := ServerRoomMutationPayload {
			room = {id = 5, name = "random", description = "Off topic", roomType = .Chat},
			roomId = 5,
			userId = 2,
			changed = true,
		}
		encoded, encodeErr := cbor.marshal(original)
		assert(encodeErr == nil, "expected ServerRoomMutationPayload encoding to succeed")
		defer delete(encoded)
		decoded: ServerRoomMutationPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected mutation decoding to succeed")
		defer delete(decoded.room.name)
		defer delete(decoded.room.description)
		assert(
			decoded.room.id == 5 &&
			decoded.room.name == "random" &&
			decoded.room.description == "Off topic" &&
			decoded.room.roomType == .Chat &&
			decoded.roomId == 5 &&
			decoded.userId == 2 &&
			decoded.changed,
			fmt.tprintf("expected the created room to survive the round trip, got %v", decoded),
		)
	}
}

@(test)
testDirectMessagePayloadsRoundTripOverCBOR :: proc(t: ^testing.T) {
	_ = t
	sent := ClientDirectMessagePayload {
		recipientUserId = 9,
		content         = "psst",
	}
	sentBytes, sentErr := cbor.marshal(sent)
	assert(sentErr == nil, "expected ClientDirectMessagePayload encoding to succeed")
	defer delete(sentBytes)
	decodedSent: ClientDirectMessagePayload
	assert(
		cbor.unmarshal(sentBytes, &decodedSent) == nil,
		"expected ClientDirectMessagePayload decoding to succeed",
	)
	defer delete(decodedSent.content)
	assert(
		decodedSent.recipientUserId == 9 && decodedSent.content == "psst",
		fmt.tprintf("expected recipient 9 and %q, got %v", sent.content, decodedSent),
	)

	original := ServerDirectMessagePayload {
		id                = 11,
		senderId          = 3,
		senderNickname    = "alice",
		recipientId       = 9,
		recipientNickname = "bob",
		timestamp         = "2026-11-05 00:00:00+00",
		content           = "hello bob",
	}
	encoded, encodeErr := cbor.marshal(original)
	assert(encodeErr == nil, "expected ServerDirectMessagePayload encoding to succeed")
	defer delete(encoded)
	decoded: ServerDirectMessagePayload
	assert(
		cbor.unmarshal(encoded, &decoded) == nil,
		"expected ServerDirectMessagePayload decoding to succeed",
	)
	defer {
		delete(decoded.senderNickname)
		delete(decoded.recipientNickname)
		delete(decoded.timestamp)
		delete(decoded.content)
	}
	assert(
		decoded.id == 11 && decoded.senderId == 3 && decoded.recipientId == 9,
		fmt.tprintf("expected IDs 11/3/9 to survive, got %v", decoded),
	)
	assert(
		decoded.senderNickname == "alice" && decoded.recipientNickname == "bob",
		fmt.tprintf("expected nicknames alice/bob, got %v", decoded),
	)
	assert(decoded.content == "hello bob", fmt.tprintf("expected content, got %q", decoded.content))
}

@(test)
testDirectHistoryPayloadsRoundTripOverCBOR :: proc(t: ^testing.T) {
	_ = t
	request := ClientFetchDirectHistoryPayload {
		peerUserId      = 9,
		beforeMessageID = 40,
		limit           = 20,
	}
	requestBytes, requestErr := cbor.marshal(request)
	assert(requestErr == nil, "expected ClientFetchDirectHistoryPayload encoding to succeed")
	defer delete(requestBytes)
	decodedRequest: ClientFetchDirectHistoryPayload
	assert(
		cbor.unmarshal(requestBytes, &decodedRequest) == nil,
		"expected ClientFetchDirectHistoryPayload decoding to succeed",
	)
	assert(decodedRequest == request, fmt.tprintf("expected %v, got %v", request, decodedRequest))

	messages := make([dynamic]StoredDirectMessage, context.temp_allocator)
	append(
		&messages,
		StoredDirectMessage {
			id = 5,
			senderId = 9,
			senderNickname = "bob",
			recipientId = 3,
			recipientNickname = "alice",
			timestamp = "t5",
			content = "five",
		},
	)
	history := ServerDirectHistoryPayload {
		peerUserId = 9,
		messages   = messages,
		hasOlder   = true,
	}
	encoded, encodeErr := cbor.marshal(history)
	assert(encodeErr == nil, "expected ServerDirectHistoryPayload encoding to succeed")
	defer delete(encoded)
	decoded: ServerDirectHistoryPayload
	assert(
		cbor.unmarshal(encoded, &decoded) == nil,
		"expected ServerDirectHistoryPayload decoding to succeed",
	)
	defer {
		for message in decoded.messages {
			delete(message.senderNickname)
			delete(message.recipientNickname)
			delete(message.timestamp)
			delete(message.content)
			delete(message.envelope)
			delete(message.ownWrap)
			lastEdit := message.lastEdit
			MessageEdit_deinit(&lastEdit)
			deletion := message.deletion
			MessageDeletion_deinit(&deletion)
		}
		delete(decoded.messages)
	}
	assert(
		decoded.peerUserId == 9 && decoded.hasOlder && len(decoded.messages) == 1,
		fmt.tprintf("expected peer 9, hasOlder, and one message, got %v", decoded),
	)
	assert(
		decoded.messages[0].id == 5 &&
		decoded.messages[0].recipientNickname == "alice" &&
		decoded.messages[0].content == "five",
		fmt.tprintf("expected stored message 5 to survive, got %v", decoded.messages[0]),
	)
}

@(test)
testUserDirectoryAndPresencePayloadsRoundTripOverCBOR :: proc(t: ^testing.T) {
	_ = t
	users := make([dynamic]UserSummary, context.temp_allocator)
	append(&users, UserSummary{id = 3, nickname = "alice", isOnline = true, isAdmin = true})
	append(&users, UserSummary{id = 9, nickname = "bob", isOnline = false, isBanned = true})
	encoded, encodeErr := cbor.marshal(ServerUserListPayload{users = users})
	assert(encodeErr == nil, "expected ServerUserListPayload encoding to succeed")
	defer delete(encoded)
	decoded: ServerUserListPayload
	assert(
		cbor.unmarshal(encoded, &decoded) == nil,
		"expected ServerUserListPayload decoding to succeed",
	)
	defer {
		for &user in decoded.users {
			UserSummary_deinit(&user)
		}
		delete(decoded.users)
	}
	assert(len(decoded.users) == 2, fmt.tprintf("expected 2 users, got %d", len(decoded.users)))
	assert(
		decoded.users[0].nickname == "alice" &&
		decoded.users[0].isOnline &&
		decoded.users[0].isAdmin &&
		!decoded.users[0].isBanned &&
		decoded.users[1].id == 9 &&
		!decoded.users[1].isOnline &&
		!decoded.users[1].isAdmin &&
		decoded.users[1].isBanned,
		fmt.tprintf("expected admin alice online and banned bob offline, got %v", decoded.users),
	)

	presence := ServerUserPresencePayload {
		userId   = 9,
		nickname = "bob",
		isOnline = true,
	}
	presenceBytes, presenceErr := cbor.marshal(presence)
	assert(presenceErr == nil, "expected ServerUserPresencePayload encoding to succeed")
	defer delete(presenceBytes)
	decodedPresence: ServerUserPresencePayload
	assert(
		cbor.unmarshal(presenceBytes, &decodedPresence) == nil,
		"expected ServerUserPresencePayload decoding to succeed",
	)
	defer delete(decodedPresence.nickname)
	assert(
		decodedPresence.userId == 9 &&
		decodedPresence.nickname == "bob" &&
		decodedPresence.isOnline,
		fmt.tprintf("expected bob online, got %v", decodedPresence),
	)

	// Empty request payloads must still encode, since every packet carries a payload.
	emptyBytes, emptyErr := cbor.marshal(ClientListUsersPayload{})
	assert(emptyErr == nil, "expected ClientListUsersPayload encoding to succeed")
	delete(emptyBytes)
	emptyBytes, emptyErr = cbor.marshal(ClientListDirectConversationsPayload{})
	assert(emptyErr == nil, "expected ClientListDirectConversationsPayload encoding to succeed")
	delete(emptyBytes)
}

@(test)
testDirectConversationsPayloadRoundTripsOverCBOR :: proc(t: ^testing.T) {
	_ = t
	conversations := make([dynamic]DirectConversationSummary, context.temp_allocator)
	append(
		&conversations,
		DirectConversationSummary {
			peerUserId = 9,
			peerNickname = "bob",
			lastMessageID = 12,
			lastSenderId = 3,
			lastTimestamp = "t12",
			lastContent = "see you",
			lastReadMessageId = 10,
			unreadCount = 2,
		},
	)
	encoded, encodeErr := cbor.marshal(
		ServerDirectConversationsPayload{conversations = conversations},
	)
	assert(encodeErr == nil, "expected ServerDirectConversationsPayload encoding to succeed")
	defer delete(encoded)
	decoded: ServerDirectConversationsPayload
	assert(
		cbor.unmarshal(encoded, &decoded) == nil,
		"expected ServerDirectConversationsPayload decoding to succeed",
	)
	defer {
		for conversation in decoded.conversations {
			delete(conversation.peerNickname)
			delete(conversation.lastTimestamp)
			delete(conversation.lastContent)
			delete(conversation.lastEnvelope)
			delete(conversation.lastOwnWrap)
			lastEdit := conversation.lastEdit
			MessageEdit_deinit(&lastEdit)
			lastDeletion := conversation.lastDeletion
			MessageDeletion_deinit(&lastDeletion)
		}
		delete(decoded.conversations)
	}
	assert(
		len(decoded.conversations) == 1,
		fmt.tprintf("expected one conversation, got %d", len(decoded.conversations)),
	)
	summary := decoded.conversations[0]
	assert(
		summary.peerUserId == 9 &&
		summary.peerNickname == "bob" &&
		summary.lastMessageID == 12 &&
		summary.lastSenderId == 3 &&
		summary.lastContent == "see you" &&
		summary.lastReadMessageId == 10 &&
		summary.unreadCount == 2,
		fmt.tprintf("expected the conversation summary to survive, got %v", summary),
	)
}

@(test)
testRoomListCarriesReadStateOverCBOR :: proc(t: ^testing.T) {
	_ = t
	rooms := make([dynamic]RoomSummary, context.temp_allocator)
	append(
		&rooms,
		RoomSummary {
			id = GENERAL_ROOM_ID,
			name = "general",
			description = "General discussion",
			lastReadMessageId = 41,
			unreadCount = UNREAD_COUNT_CAP,
			roomType = .Voice,
		},
	)
	encoded, encodeErr := cbor.marshal(ServerListRoomsPayload{rooms = rooms})
	assert(encodeErr == nil, "expected ServerListRoomsPayload encoding to succeed")
	defer delete(encoded)
	decoded: ServerListRoomsPayload
	assert(
		cbor.unmarshal(encoded, &decoded) == nil,
		"expected ServerListRoomsPayload decoding to succeed",
	)
	defer {
		for room in decoded.rooms {
			delete(room.name)
			delete(room.description)
		}
		delete(decoded.rooms)
	}
	assert(len(decoded.rooms) == 1, fmt.tprintf("expected one room, got %d", len(decoded.rooms)))
	room := decoded.rooms[0]
	assert(
		room.id == GENERAL_ROOM_ID &&
		room.name == "general" &&
		room.lastReadMessageId == 41 &&
		room.unreadCount == UNREAD_COUNT_CAP &&
		room.roomType == .Voice,
		fmt.tprintf("expected the room's read state and type to survive, got %v", room),
	)
}

@(test)
testReadMarkerPayloadsRoundTripOverCBOR :: proc(t: ^testing.T) {
	_ = t
	for kind in ReadMarkerKind {
		markBytes, markErr := cbor.marshal(
			ClientMarkReadPayload{kind = kind, conversationId = 7, messageId = 99},
		)
		assert(markErr == nil, "expected ClientMarkReadPayload encoding to succeed")
		defer delete(markBytes)
		mark: ClientMarkReadPayload
		assert(
			cbor.unmarshal(markBytes, &mark) == nil,
			"expected ClientMarkReadPayload decoding to succeed",
		)
		assert(
			mark == ClientMarkReadPayload{kind = kind, conversationId = 7, messageId = 99},
			fmt.tprintf("expected the mark-read request to survive, got %v", mark),
		)

		original := ServerReadMarkerPayload {
			kind              = kind,
			conversationId    = 7,
			lastReadMessageId = 98,
			unreadCount       = 3,
		}
		markerBytes, markerErr := cbor.marshal(original)
		assert(markerErr == nil, "expected ServerReadMarkerPayload encoding to succeed")
		defer delete(markerBytes)
		marker: ServerReadMarkerPayload
		assert(
			cbor.unmarshal(markerBytes, &marker) == nil,
			"expected ServerReadMarkerPayload decoding to succeed",
		)
		assert(marker == original, fmt.tprintf("expected %v to survive, got %v", original, marker))
	}
	// The kind is a fixed wire value, like MessageType.
	assert(int(ReadMarkerKind.Room) == 0, "expected ReadMarkerKind.Room to stay 0 on the wire")
	assert(int(ReadMarkerKind.Direct) == 1, "expected ReadMarkerKind.Direct to stay 1 on the wire")
}

// Protocol 24 (#96): room permissions are bit numbers on the wire (a u64 bit_set) and in
// rooms.everyone_permissions and room_role_permissions.permissions. Never renumber them.
@(test)
testRoomPermissionWireValuesArePinned :: proc(t: ^testing.T) {
	_ = t
	assert(
		int(RoomPermission.SendMessages) == 0 &&
		int(RoomPermission.SpeakInVoice) == 1 &&
		int(RoomPermission.ManageMembers) == 2 &&
		int(RoomPermission.EditRoom) == 3 &&
		int(RoomPermission.AttachFiles) == 4 &&
		int(RoomPermission.ShareCamera) == 5 &&
		int(RoomPermission.ShareScreen) == 6 &&
		int(RoomPermission.ManageMessages) == 7,
		"expected RoomPermission to stay SendMessages 0, SpeakInVoice 1, ManageMembers 2, " +
		"EditRoom 3, AttachFiles 4, ShareCamera 5, ShareScreen 6, ManageMessages 7",
	)
	assert(
		roomPermissionsMask(ROOM_PERMISSIONS_ALL) == 255 &&
		roomPermissionsMask(ROOM_PERMISSIONS_DEFAULT) == 115,
		"expected every room permission to be mask 255 and the default (send, speak, attach, " +
		"share camera, share screen) mask 115",
	)
	assert(
		roomPermissionsMask(ROOM_PERMISSIONS_EVERYONE) == 127 &&
		.ManageMessages not_in ROOM_PERMISSIONS_DEFAULT,
		"expected every bit but ManageMessages to be grantable to all of a room's members",
	)
	assert(
		roomPermissionsFromMask(-1) == ROOM_PERMISSIONS_ALL &&
		roomPermissionsFromMask(0b10) == RoomPermissions{.SpeakInVoice},
		"expected mask -1 to read as every room permission and 2 as SpeakInVoice",
	)
}

@(test)
testRoomPermissionPayloadsRoundTripOverCBOR :: proc(t: ^testing.T) {
	_ = t
	roles := make([dynamic]RoomRoleGrant, context.temp_allocator)
	append(&roles, RoomRoleGrant{roleId = 4, permissions = {.SendMessages, .ManageMembers}})
	encoded, err := cbor.marshal(
		ClientAdminSetRoomPermissionsPayload {
			roomId = 7,
			everyone = {.SpeakInVoice},
			roles = roles,
		},
	)
	assert(err == nil, "expected ClientAdminSetRoomPermissionsPayload encoding to succeed")
	defer delete(encoded)
	decoded: ClientAdminSetRoomPermissionsPayload
	assert(cbor.unmarshal(encoded, &decoded) == nil, "expected it to decode")
	defer ClientAdminSetRoomPermissionsPayload_deinit(&decoded)
	assert(
		decoded.roomId == 7 &&
		decoded.everyone == RoomPermissions{.SpeakInVoice} &&
		len(decoded.roles) == 1 &&
		decoded.roles[0].roleId == 4 &&
		decoded.roles[0].permissions == RoomPermissions{.SendMessages, .ManageMembers},
		fmt.tprintf("expected the grants back, got %v", decoded),
	)
	assert(roomPermissionsRequestIsValid(decoded), "expected the request to be valid")
	duplicate := decoded
	duplicate.roles = make([dynamic]RoomRoleGrant, context.temp_allocator)
	append(&duplicate.roles, RoomRoleGrant{roleId = 4}, RoomRoleGrant{roleId = 4})
	assert(!roomPermissionsRequestIsValid(duplicate), "expected a repeated role to be refused")
	duplicate.roles = nil
	duplicate.roomId = 0
	assert(!roomPermissionsRequestIsValid(duplicate), "expected room 0 to be refused")

	accessRoles := make([dynamic]int, context.temp_allocator)
	append(&accessRoles, 4, 9)
	answer, answerErr := cbor.marshal(
		ServerAdminRoomPermissionsPayload {
			roomId = 7,
			everyone = ROOM_PERMISSIONS_DEFAULT,
			roles = roles,
			accessRoleIds = accessRoles,
			myPermissions = ROOM_PERMISSIONS_ALL,
		},
	)
	assert(answerErr == nil, "expected ServerAdminRoomPermissionsPayload encoding to succeed")
	defer delete(answer)
	decodedAnswer: ServerAdminRoomPermissionsPayload
	assert(cbor.unmarshal(answer, &decodedAnswer) == nil, "expected the answer to decode")
	defer ServerAdminRoomPermissionsPayload_deinit(&decodedAnswer)
	assert(
		decodedAnswer.everyone == ROOM_PERMISSIONS_DEFAULT &&
		len(decodedAnswer.accessRoleIds) == 2 &&
		decodedAnswer.accessRoleIds[1] == 9 &&
		decodedAnswer.myPermissions == ROOM_PERMISSIONS_ALL,
		fmt.tprintf("expected the answer back, got %v", decodedAnswer),
	)

	// RoomSummary.myPermissions and a Role room's access roles on create.
	listEncoded, listErr := cbor.marshal(
		RoomSummary{id = 3, name = "ops", access = .Role, myPermissions = {.SpeakInVoice}},
	)
	assert(listErr == nil, "expected RoomSummary encoding to succeed")
	defer delete(listEncoded)
	room: RoomSummary
	assert(cbor.unmarshal(listEncoded, &room) == nil, "expected RoomSummary to decode")
	defer delete(room.name)
	defer delete(room.description)
	assert(
		room.access == .Role && room.myPermissions == RoomPermissions{.SpeakInVoice},
		fmt.tprintf("expected a Role room with SpeakInVoice, got %v", room),
	)
	create, createErr := cbor.marshal(
		ClientCreateRoomPayload{name = "ops", access = .Role, accessRoleIds = accessRoles},
	)
	assert(createErr == nil, "expected ClientCreateRoomPayload encoding to succeed")
	defer delete(create)
	decodedCreate: ClientCreateRoomPayload
	assert(cbor.unmarshal(create, &decodedCreate) == nil, "expected the create to decode")
	defer ClientCreateRoomPayload_deinit(&decodedCreate)
	assert(
		len(decodedCreate.accessRoleIds) == 2 &&
		roomAccessRolesAreValid(decodedCreate.access, decodedCreate.accessRoleIds[:]),
		fmt.tprintf("expected two access roles, got %v", decodedCreate),
	)
	assert(
		!roomAccessRolesAreValid(.Role, nil) &&
		!roomAccessRolesAreValid(.MemberInvite, decodedCreate.accessRoleIds[:]) &&
		roomAccessRolesAreValid(.Public, nil),
		"expected a Role room to need access roles and other rooms to have none",
	)
}

// Protocol 27: attachments ride on every message payload and the auth success limits, and a
// decoded payload owns their strings (freed by the *_deinit helpers).
@(test)
testAttachmentRefsRoundTripOverCBOR :: proc(t: ^testing.T) {
	_ = t
	refs := make([dynamic]AttachmentRef, context.temp_allocator)
	append(
		&refs,
		AttachmentRef {
			blobId = {1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16},
			size = 1234,
			sha256 = {0 = 0xAA, 31 = 0xBB},
			name = "report.pdf",
			mediaType = "application/pdf",
			width = 65_535,
			height = 1,
		},
		AttachmentRef{blobId = {0 = 9, 15 = 9}, size = 77, removed = true},
	)
	message := ServerChatMessagePayload {
		id          = 5,
		senderId    = 2,
		roomId      = 1,
		timestamp   = "now",
		attachments = refs,
	}
	encoded, err := cbor.marshal(message)
	defer delete(encoded)
	assert(err == nil, "expected the chat message with attachments to encode")
	decoded: ServerChatMessagePayload
	decodeErr := cbor.unmarshal(encoded, &decoded, temp_allocator = context.allocator)
	defer ServerChatMessagePayload_deinit(&decoded)
	assert(decodeErr == nil, fmt.tprintf("expected it to decode, got %v", decodeErr))
	assert(len(decoded.attachments) == 2, "expected both attachments back")
	assert(
		decoded.attachments[0].blobId == refs[0].blobId &&
		decoded.attachments[0].sha256 == refs[0].sha256 &&
		decoded.attachments[0].size == 1234 &&
		decoded.attachments[0].name == "report.pdf" &&
		decoded.attachments[0].mediaType == "application/pdf" &&
		decoded.attachments[0].width == 65_535 &&
		decoded.attachments[0].height == 1 &&
		!decoded.attachments[0].removed,
		"expected the plaintext reference unchanged",
	)
	assert(
		decoded.attachments[1].removed && decoded.attachments[1].size == 77,
		"expected the removed flag and the size of the sealed reference",
	)

	auth := ServerAuthSuccessPayload {
		userId      = 3,
		message     = "ok",
		nickname    = "alice",
		attachments = {enabled = true, maxBytes = 25 << 20, quotaBytes = 1 << 30, usedBytes = 99},
	}
	authBytes, authErr := cbor.marshal(auth)
	defer delete(authBytes)
	assert(authErr == nil, "expected the auth success to encode")
	authDecoded: ServerAuthSuccessPayload
	assert(cbor.unmarshal(authBytes, &authDecoded) == nil, "expected the auth success to decode")
	defer ServerAuthSuccessPayload_deinit(&authDecoded)
	assert(authDecoded.attachments == auth.attachments, "expected the limits unchanged")

	// A message from a protocol 26 peer (no attachments key) decodes with none.
	Old :: struct {
		recipientUserId: int,
		content:         string,
	}
	old, oldErr := cbor.marshal(Old{recipientUserId = 4, content = "hi"})
	defer delete(old)
	assert(oldErr == nil, "expected the old payload to encode")
	direct: ClientDirectMessagePayload
	assert(
		cbor.unmarshal(old, &direct, temp_allocator = context.allocator) == nil,
		"expected the old direct message to decode",
	)
	defer ClientDirectMessagePayload_deinit(&direct)
	assert(direct.content == "hi" && len(direct.attachments) == 0, "expected no attachments")
}

// Protocol 30 (#76): MessageEditsKind is a wire value, and edits, tombstones and the edit list
// survive CBOR in stored messages and in their own payloads.
@(test)
testMessageEditPayloadsRoundTripOverCBOR :: proc(t: ^testing.T) {
	_ = t
	assert(
		int(MessageEditsKind.None) == 0 &&
		int(MessageEditsKind.Room) == 1 &&
		int(MessageEditsKind.Direct) == 2,
		"expected MessageEditsKind to stay None 0, Room 1, Direct 2",
	)
	assert(MESSAGE_EDITS_MAX == 100, "expected at most 100 edits per message (D12)")

	stored := StoredChatMessage {
		id = 12,
		senderId = 7,
		roomId = 3,
		timestamp = "2026-11-19 10:00:00+00",
		content = "first",
		editCount = 2,
		lastEdit = MessageEdit {
			id = 5,
			clientMessageId = {0 = 1, 1 = 2, 15 = 3},
			timestamp = "2026-11-19 10:05:00+00",
			content = "second",
			signature = {0 = 9, 63 = 9},
		},
	}
	storedBytes, storedErr := cbor.marshal(stored)
	assert(storedErr == nil, "expected StoredChatMessage encoding to succeed")
	defer delete(storedBytes)
	decoded: StoredChatMessage
	assert(cbor.unmarshal(storedBytes, &decoded) == nil, "expected StoredChatMessage to decode")
	defer StoredChatMessage_deinit(&decoded)
	assert(
		decoded.editCount == 2 &&
		decoded.lastEdit.id == 5 &&
		decoded.lastEdit.content == "second" &&
		decoded.lastEdit.clientMessageId == stored.lastEdit.clientMessageId &&
		decoded.lastEdit.signature == stored.lastEdit.signature &&
		!decoded.deleted,
		fmt.tprintf("expected the latest edit to survive, got %v", decoded.lastEdit),
	)

	tombstone := ServerRoomMessageDeletedPayload {
		roomId = 3,
		messageId = 12,
		senderId = 7,
		deletion = MessageDeletion{deletedAt = "2026-11-19 11:00:00+00", signature = {0 = 4}},
	}
	tombstoneBytes, tombstoneErr := cbor.marshal(tombstone)
	assert(tombstoneErr == nil, "expected ServerRoomMessageDeleted encoding to succeed")
	defer delete(tombstoneBytes)
	decodedTombstone: ServerRoomMessageDeletedPayload
	assert(
		cbor.unmarshal(tombstoneBytes, &decodedTombstone) == nil,
		"expected ServerRoomMessageDeleted to decode",
	)
	defer ServerRoomMessageDeletedPayload_deinit(&decodedTombstone)
	assert(
		decodedTombstone.messageId == 12 &&
		decodedTombstone.senderId == 7 &&
		decodedTombstone.deletion.deletedAt == tombstone.deletion.deletedAt &&
		decodedTombstone.deletion.signature == tombstone.deletion.signature,
		fmt.tprintf("expected the tombstone to survive, got %v", decodedTombstone),
	)

	list := ServerMessageEditsPayload {
		kind           = .Direct,
		conversationId = 9,
		messageId      = 40,
	}
	defer delete(list.edits)
	append(&list.edits, MessageEdit{id = 1, content = "a", sealed = []u8{1, 2}})
	append(&list.edits, MessageEdit{id = 2, content = "b"})
	listBytes, listErr := cbor.marshal(list)
	assert(listErr == nil, "expected ServerMessageEdits encoding to succeed")
	defer delete(listBytes)
	decodedList: ServerMessageEditsPayload
	assert(cbor.unmarshal(listBytes, &decodedList) == nil, "expected ServerMessageEdits to decode")
	defer ServerMessageEditsPayload_deinit(&decodedList)
	assert(
		decodedList.kind == .Direct &&
		len(decodedList.edits) == 2 &&
		decodedList.edits[0].id == 1 &&
		len(decodedList.edits[0].sealed) == 2 &&
		decodedList.edits[1].content == "b",
		fmt.tprintf("expected the edit list to survive, got %v", decodedList),
	)

	refusal := messageRefusal(MESSAGE_NOT_AUTHOR_MESSAGE, 42)
	defer delete(refusal)
	assert(
		refusal == "You can only edit or delete your own messages (message 42)",
		fmt.tprintf("expected the refusal to name the message, got %q", refusal),
	)
}

// Protocol 31 (#73): ServerAdminRoomChanged names the room and the change, nothing else.
@(test)
testAdminRoomChangedPayloadRoundTrips :: proc(t: ^testing.T) {
	_ = t
	for change in AdminRoomChange {
		encoded, err := cbor.marshal(ServerAdminRoomChangedPayload{roomId = 7, change = change})
		assert(err == nil, "expected ServerAdminRoomChangedPayload encoding to succeed")
		defer delete(encoded)
		decoded: ServerAdminRoomChangedPayload
		assert(
			cbor.unmarshal(encoded, &decoded) == nil,
			"expected ServerAdminRoomChangedPayload to decode",
		)
		assert(
			decoded.roomId == 7 && decoded.change == change,
			fmt.tprintf(
				"expected room 7 and %v, got %d and %v",
				change,
				decoded.roomId,
				decoded.change,
			),
		)
	}
}

// Protocol 34 (#78): ClientRejectRoomKeyEnvelope names only the envelope.
@(test)
testRejectRoomKeyEnvelopePayloadRoundTrips :: proc(t: ^testing.T) {
	_ = t
	encoded, err := cbor.marshal(ClientRejectRoomKeyEnvelopePayload{envelopeId = 4242})
	assert(err == nil, "expected ClientRejectRoomKeyEnvelopePayload encoding to succeed")
	defer delete(encoded)
	decoded: ClientRejectRoomKeyEnvelopePayload
	assert(
		cbor.unmarshal(encoded, &decoded) == nil,
		"expected ClientRejectRoomKeyEnvelopePayload to decode",
	)
	assert(
		decoded.envelopeId == 4242,
		fmt.tprintf("expected envelope 4242, got %d", decoded.envelopeId),
	)
}

// Protocol 36 (#89): the video control payloads and ServerAuthSuccess.video survive CBOR.
@(test)
testVideoPayloadsRoundTripOverCBOR :: proc(t: ^testing.T) {
	_ = t
	assert(videoSettingsAreValid(VIDEO_SETTINGS_DEFAULT), "expected V12's defaults to be valid")
	assert(
		VIDEO_SETTINGS_DEFAULT.cameraEnabled &&
		VIDEO_SETTINGS_DEFAULT.screenEnabled &&
		VIDEO_SETTINGS_DEFAULT.maxStreamsPerRoom == 10 &&
		VIDEO_SETTINGS_DEFAULT.maxStreamsPerServer == 32 &&
		VIDEO_SETTINGS_DEFAULT.maxTotalKbps == 100_000 &&
		VIDEO_SETTINGS_DEFAULT.camera ==
			VideoKindLimits{maxKbps = 1500, maxWidth = 1280, maxHeight = 720, maxFps = 30} &&
		VIDEO_SETTINGS_DEFAULT.screen ==
			VideoKindLimits{maxKbps = 3000, maxWidth = 1920, maxHeight = 1080, maxFps = 30} &&
		VIDEO_SETTINGS_DEFAULT.screenSoundEnabled &&
		VIDEO_SETTINGS_DEFAULT.screenSoundMaxKbps == 128,
		"expected V12's default limits and S14's",
	)
	invalid := VIDEO_SETTINGS_DEFAULT
	invalid.camera.maxFps = 61
	assert(!videoSettingsAreValid(invalid), "expected 61 fps refused")
	invalid = VIDEO_SETTINGS_DEFAULT
	invalid.screen.maxKbps = 99
	assert(!videoSettingsAreValid(invalid), "expected 99 kbps refused")
	invalid = VIDEO_SETTINGS_DEFAULT
	invalid.maxStreamsPerRoom = 1001
	assert(!videoSettingsAreValid(invalid), "expected 1001 streams refused")
	invalid = VIDEO_SETTINGS_DEFAULT
	invalid.maxTotalKbps = -1
	assert(!videoSettingsAreValid(invalid), "expected a negative budget refused")
	for kbps in ([4]int{63, 64, 256, 257}) {
		sound := VIDEO_SETTINGS_DEFAULT
		sound.screenSoundMaxKbps = kbps
		assert(
			videoSettingsAreValid(sound) == (kbps == 64 || kbps == 256),
			fmt.tprintf("expected sound at 64 to 256 kbps only, got %d wrong", kbps),
		)
	}
	edge := VIDEO_SETTINGS_DEFAULT
	edge.maxStreamsPerRoom = 0
	edge.maxTotalKbps = 0
	edge.camera = VideoKindLimits{maxKbps = 100, maxWidth = 160, maxHeight = 120, maxFps = 1}
	edge.screen = VideoKindLimits{maxKbps = 50_000, maxWidth = 3840, maxHeight = 2160, maxFps = 60}
	assert(videoSettingsAreValid(edge), "expected the inclusive bounds accepted")
	assert(
		videoStreamKindPermission(.Camera) == .ShareCamera &&
		videoStreamKindPermission(.Screen) == .ShareScreen,
		"expected each kind's room permission",
	)
	assert(
		videoSettingsLimitsFor(VIDEO_SETTINGS_DEFAULT, .Screen).maxKbps == 3000 &&
		videoSettingsKindEnabled(VIDEO_SETTINGS_DEFAULT, .Camera),
		"expected the per-kind helpers",
	)

	session: VideoStreamSessionID
	for &value, index in session {
		value = u8(index + 1)
	}
	{
		original := ClientVideoStartPayload {
			roomId          = 5,
			kind            = .Screen,
			streamSessionId = session,
			codec           = .VP9,
			width           = 1920,
			height          = 1080,
			fps             = 15,
			temporalLayers  = 3,
		}
		encoded, err := cbor.marshal(original)
		assert(err == nil, "expected ClientVideoStart to encode")
		defer delete(encoded)
		decoded: ClientVideoStartPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected ClientVideoStart to decode")
		assert(decoded == original, fmt.tprintf("expected the start back, got %v", decoded))
	}
	{
		streams := make([dynamic]VideoStreamInfo, context.temp_allocator)
		append(
			&streams,
			VideoStreamInfo {
				userId = 7,
				kind = .Camera,
				streamSessionId = session,
				codec = .VP9,
				width = 1280,
				height = 720,
				fps = 30,
				startedAt = 1_800_000_000_000,
				temporalLayers = 2,
			},
		)
		encoded, err := cbor.marshal(ServerVideoStreamsPayload{roomId = 5, streams = streams})
		assert(err == nil, "expected ServerVideoStreams to encode")
		defer delete(encoded)
		decoded: ServerVideoStreamsPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected ServerVideoStreams to decode")
		defer ServerVideoStreamsPayload_deinit(&decoded)
		assert(
			decoded.roomId == 5 && len(decoded.streams) == 1 && decoded.streams[0] == streams[0],
			fmt.tprintf("expected the stream list back, got %v", decoded),
		)
	}
	{
		encoded, err := cbor.marshal(
			ServerVideoStartRejectedPayload{roomId = 5, kind = .Screen, reason = "no"},
		)
		assert(err == nil, "expected ServerVideoStartRejected to encode")
		defer delete(encoded)
		decoded: ServerVideoStartRejectedPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected the rejection to decode")
		defer ServerVideoStartRejectedPayload_deinit(&decoded)
		assert(
			decoded.kind == .Screen && decoded.reason == "no",
			"expected the rejection back",
		)
	}
	{
		encoded, err := cbor.marshal(
			ServerVideoStreamEndedPayload{roomId = 5, kind = .Camera, reason = "off"},
		)
		assert(err == nil, "expected ServerVideoStreamEnded to encode")
		defer delete(encoded)
		decoded: ServerVideoStreamEndedPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected the end to decode")
		defer ServerVideoStreamEndedPayload_deinit(&decoded)
		assert(decoded.reason == "off", "expected the end reason back")
	}
	{
		original := ServerVideoBitratePayload {
			roomId     = 5,
			kind       = .Camera,
			targetKbps = 900,
			maxWidth   = 1280,
			maxHeight  = 720,
			maxFps     = 30,
			paused     = true,
		}
		encoded, err := cbor.marshal(original)
		assert(err == nil, "expected ServerVideoBitrate to encode")
		defer delete(encoded)
		decoded: ServerVideoBitratePayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected the bitrate to decode")
		assert(decoded == original, "expected the bitrate back")
	}
	{
		original := ClientVideoSubscribePayload {
			roomId  = 5,
			userId  = 7,
			kind    = .Screen,
			quality = .Full,
		}
		encoded, err := cbor.marshal(original)
		assert(err == nil, "expected ClientVideoSubscribe to encode")
		defer delete(encoded)
		decoded: ClientVideoSubscribePayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected the subscribe to decode")
		assert(decoded == original, "expected the subscribe back")
	}
	{
		entries := make([dynamic]VideoReceiverReportEntry, context.temp_allocator)
		append(
			&entries,
			VideoReceiverReportEntry {
				userId = 7,
				kind = .Camera,
				framesComplete = 29,
				framesLost = 1,
				bytes = 180_000,
				intervalMs = 1000,
			},
		)
		report := ClientVideoReceiverReportPayload {
			roomId  = 5,
			entries = entries,
		}
		encoded, err := cbor.marshal(report)
		assert(err == nil, "expected ClientVideoReceiverReport to encode")
		defer delete(encoded)
		decoded: ClientVideoReceiverReportPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected the report to decode")
		defer ClientVideoReceiverReportPayload_deinit(&decoded)
		assert(
			len(decoded.entries) == 1 && decoded.entries[0] == entries[0],
			"expected the report back",
		)
	}
	{
		encoded, err := cbor.marshal(
			ClientAdminSetVideoSettingsPayload{settings = edge},
		)
		assert(err == nil, "expected ClientAdminSetVideoSettings to encode")
		defer delete(encoded)
		decoded: ServerVideoSettingsPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected the settings to decode")
		assert(decoded.settings == edge, "expected the settings back")
	}
	{
		limits := VideoSessionLimits {
			maxPacketsPerSecond = 500,
			maxKbps             = 4000,
		}
		encoded, err := cbor.marshal(
			ServerAuthSuccessPayload {
				userId = 3,
				message = "hi",
				video = VIDEO_SETTINGS_DEFAULT,
				videoSession = limits,
			},
		)
		assert(err == nil, "expected ServerAuthSuccess to encode")
		defer delete(encoded)
		decoded: ServerAuthSuccessPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected ServerAuthSuccess to decode")
		defer ServerAuthSuccessPayload_deinit(&decoded)
		assert(decoded.video == VIDEO_SETTINGS_DEFAULT, "expected the video settings back")
		assert(decoded.videoSession == limits, "expected the video session limits back")
	}
}
