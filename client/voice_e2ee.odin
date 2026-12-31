package client

import "../common"
import "core:crypto"
import "core:fmt"
import "core:math/rand"
import "core:slice"
import "core:time"

// End-to-end encrypted voice in encrypted rooms (protocol 21, e2ee-voice-design.md 3, 4 and 7):
// the UI thread's half. It makes this participant's voice keys, seals them to the verified
// log's members with their PINNED encryption keys, opens the other participants' keys with
// their PINNED identity keys, applies the freshness rules, and pushes the results into the
// voice engine (voice_engine.odin), which seals and opens the frames.
//
// Rules:
//
// - Speaking: a key is 32 random bytes per voice session (a random voiceSessionID per join)
//   and generation (one more on every rotation), sealed as one VoiceKey envelope with a wrap
//   for every device of every other member that counts in the verified log's current epoch
//   (protocol 55, room_devices.odin), also of those who are not in the call, and sent as
//   ClientVoiceKey. A large one is sealed on a thread (key_sealing.odin) and goes up in parts,
//   the wraps for those in the call first (envelope_upload.odin). The engine gets the key only
//   after the envelope was handed to the network, and frames wait until then. A new generation is
//   made when the join is acknowledged, whenever an engine is (re)opened (a device change), when
//   the verified log reaches a new epoch, when a member's device was removed (D34; in both cases
//   the old key is cleared from the engine at once), every VOICE_KEY_ROTATE_SECONDS, and on a
//   member's ServerVoiceKeyRequest (at most once every VOICE_KEY_REQUEST_INTERVAL_SECONDS; one
//   that comes earlier waits). None is made while the log goes on without a removal that this
//   profile knows of. Keys that are still being fetched hold the rotation back; a device without
//   a usable key gets no wrap. When a device of another participant gets a new encryption key
//   during the call (protocol 49), or its first usable one (protocol 55: after a removal every
//   other device of the account has to sign its key again), a new generation goes out, at most
//   once every VOICE_KEY_REQUEST_INTERVAL_SECONDS. The same key signed again does nothing.
// - Listening: a ServerVoiceKey is accepted only when the sender was a member of its epoch in
//   the verified log and is pinned with the identity the log names; the epoch is the verified
//   one (a later one waits for the log, an earlier one is refused unless the log moved on less
//   than VOICE_EPOCH_GRACE_SECONDS ago); its creation time is within VOICE_KEY_MAX_AGE_SECONDS
//   before and VOICE_KEY_MAX_FUTURE_SECONDS after this clock; it is newer than the last key
//   accepted from that sender (a higher generation of the same session, or a session made no
//   earlier); a device of the sender signed it that the log had at that epoch and that is not
//   removed (one that is not known yet waits for the account's lists); it names the log entry
//   that this client has (D35; another one by a device in good standing fails the room); and it
//   opens with this profile's key. Every failure to open is final for that envelope. A key
//   without a wrap for this device's key may come again with one while the speaker still uploads
//   it; otherwise that participant is asked once more, because their next key may have it. A
//   listener keeps two keys per speaker (current and previous); old-epoch keys go
//   VOICE_EPOCH_GRACE_SECONDS after the epoch moved on, those of a removed device as soon as the
//   removal is known. A participant without a usable key for VOICE_KEY_MISSING_REQUEST_MS is asked
//   once (ClientRequestVoiceKey) and shown as "Waiting for <name>'s voice key".
// - Voice keys live only in memory, here and in the engine: never in the key store or
//   config.json. They are wiped when replaced, when voice ends, and when the engine stops.
// - The room's encryption decides, never the server: an engine started for an encrypted room
//   (RoomSummary.encrypted, which never changes) never sends or plays plaintext.

VOICE_KEY_MISSING_REQUEST_MS :: 2000
// Keys waiting for the log or a pin; a sender's newer key replaces its older one.
VOICE_E2EE_PENDING_MAX :: 64

VOICE_E2EE_ENCRYPTED_NOTE :: "Voice is end-to-end encrypted"
VOICE_E2EE_SETTING_UP_NOTE :: "Setting up encryption…"
VOICE_E2EE_WAITING_FORMAT :: "Waiting for %s's voice key"
VOICE_E2EE_CLOCK_NOTE :: "Clock out of sync"

// Why a voice key was refused (the harness's voice_key events name them).
VoiceKeyRefusal :: enum u8 {
	None,
	LogFailed, // the room's member log failed verification
	NotMember, // the sender was not a member of the key's epoch
	NoPin, // the sender is not pinned with the identity the log names
	OldEpoch, // an epoch before the verified one, after the grace
	TooOld, // made more than VOICE_KEY_MAX_AGE_SECONDS ago by this clock
	TooNew, // made more than VOICE_KEY_MAX_FUTURE_SECONDS ahead of this clock
	NotNewer, // not newer than the last key accepted from the sender
	// No wrap for this account (sealed before its key was known), or not yet: the same key may come
	// again with one while the speaker is still uploading it.
	NoWrap,
	Failed, // the envelope did not open (error says why); final
	Duplicate, // the key already accepted
	// Protocol 49: sealed to other keys of this account than this device's.
	UnknownKey,
	RemovedDevice, // signed by a device that its account removed
}

VOICE_KEY_REFUSAL_NAMES := [VoiceKeyRefusal]string {
	.None      = "",
	.LogFailed = "log_failed",
	.NotMember = "not_member",
	.NoPin     = "no_pin",
	.OldEpoch  = "old_epoch",
	.TooOld    = "too_old",
	.TooNew    = "too_new",
	.NotNewer  = "not_newer",
	.NoWrap    = "no_wrap",
	.Failed    = "failed",
	.Duplicate = "duplicate",
	.UnknownKey = "unknown_key",
	.RemovedDevice = "removed_device",
}

// Why this participant made a new key.
VoiceKeyRotation :: enum u8 {
	Join,
	Engine, // a reopened engine (State_voiceRestartEngine)
	Epoch, // the verified log reached a new epoch
	Timer, // VOICE_KEY_ROTATE_SECONDS passed
	Request, // a member asked
	Keys, // a member's key arrived that the rotation waited for
	ParticipantKey, // another participant's encryption key was replaced (protocol 49)
	Removal, // a member removed a device (protocol 55)
}

VOICE_KEY_ROTATION_NAMES := [VoiceKeyRotation]string {
	.Join    = "join",
	.Engine  = "engine",
	.Epoch   = "epoch",
	.Timer   = "timer",
	.Request = "request",
	.Keys    = "keys",
	.ParticipantKey = "participant_key",
	.Removal = "removal",
}

// What the headless harness prints as voice_key events (recordNotes).
VoiceKeyNoteKind :: enum u8 {
	Sent, // this participant sent a new key (rotation says why)
	Accepted, // another participant's key was accepted
	Refused, // another participant's key was refused (refusal, error)
	Requested, // this participant asked userID for a key
	RequestReceived, // userID asked this participant for a key
}

VoiceKeyNote :: struct {
	kind:       VoiceKeyNoteKind,
	serverID:   int,
	roomID:     int,
	userID:     int, // the key's sender, or the requester
	epoch:      int,
	generation: u32,
	rotation:   VoiceKeyRotation,
	refusal:    VoiceKeyRefusal,
	error:      common.E2EEError,
}

VoiceE2EEKeyStats :: struct {
	sent:             u64,
	accepted:         u64,
	refused:          [VoiceKeyRefusal]u64,
	requestsSent:     u64,
	requestsReceived: u64,
}

// A device the current send key was sealed to, and the name of its encryption key.
VoiceE2EERecipient :: struct {
	userID:    int,
	deviceKey: common.DevicePublicKeyBytes,
	keyID:     common.EncryptionKeyID,
}

// One accepted key of a speaker, in memory only.
VoiceE2EESpeakerKey :: struct {
	set:            bool,
	epoch:          int,
	voiceSessionID: common.VoiceSessionID,
	generation:     u32,
	createdAt:      i64,
	deviceKey:      common.DevicePublicKeyBytes, // Who signed it
	key:            common.VoiceKey,
}

VoiceE2EESpeaker :: struct {
	userID:           int,
	current:          VoiceE2EESpeakerKey,
	previous:         VoiceE2EESpeakerKey,
	// The last key accepted from this speaker in this voice session, which later keys must be
	// newer than; kept when the keys themselves are wiped.
	hasAccepted:      bool,
	acceptedSession:  common.VoiceSessionID,
	acceptedGen:      u32,
	acceptedAt:       i64,
	// Since when no usable key (0: one is held), and whether it was asked for since.
	missingSinceMS:   i64,
	requested:        bool,
	// The last key has no wrap that this device can open. askAgain until the speaker was asked for
	// another, once (askedAgain) until a key of theirs opens.
	askAgain:         bool,
	askedAgain:       bool,
	// The last refusal, for the participant's note ("Clock out of sync").
	lastRefusal:      VoiceKeyRefusal,
}

VoiceE2EEState :: struct {
	// Set while an encrypted room's engine runs (State_voiceE2EEEngineStarted).
	active:              bool,
	serverID:            int,
	roomID:              int,
	selfUserID:          int,
	// This participant's voice session and its next generation.
	voiceSessionID:      common.VoiceSessionID,
	nextGeneration:      u32,
	// The key the engine sends with now (none while hasSendKey is false), and when it was made.
	hasSendKey:          bool,
	sendEpoch:           int,
	sendGeneration:      u32,
	sendCreatedAtMS:     i64,
	// How many removed devices of members were known when it was made (State_roomLogKnownRemovals).
	// One more, and somebody has the key who should not.
	sendRemovals:        int,
	// The newest generation is being sealed (key_sealing.odin).
	sealing:             bool,
	// A rotation waits for the verified log or for members' keys.
	rotatePending:       bool,
	pendingRotation:     VoiceKeyRotation,
	// The server refused a key as out of date. The first refusal since the log moved on is answered
	// as soon as the log is known to be the newest; each one after it waits for a pause.
	refusedRetry:        E2EERetry,
	// When this participant last rotated because a member asked (0: never), and whether somebody
	// asked since, too early for another one. Any newer generation answers them.
	lastRequestRotateMS: i64,
	requestWaits:        bool,
	// The keys that the current generation was sealed to, whether a participant's device has
	// another one since or its first, and when this participant last rotated for that (0: never).
	sealedTo:            [dynamic]VoiceE2EERecipient,
	participantKeyNew:   bool,
	lastKeyRotateMS:     i64,
	// The verified epoch this side has reached, when it did, and the epoch before it (for the
	// grace of 4.2). graceUntilMS is 0 when no grace runs.
	epoch:               int,
	graceEpoch:          int,
	graceUntilMS:        i64,
	speakers:            [dynamic]VoiceE2EESpeaker,
	// Keys that wait for the verified log or a pin (owned).
	pending:             [dynamic]common.ServerVoiceKeyPayload,
	stats:               VoiceE2EEKeyStats,
	// voice-key-rotate SECONDS (harness only): the rotation period; 0 is the default.
	rotateSeconds:       int,
	// Tests: a fixed clock in milliseconds since the Unix epoch (0: the real clock).
	nowOverrideMS:       i64,
	// The harness records notes and prints them as voice_key events.
	recordNotes:         bool,
	notes:               [dynamic]VoiceKeyNote,
}

@(private = "file")
VoiceE2EESpeakerKey_wipe :: proc(key: ^VoiceE2EESpeakerKey) {
	crypto.zero_explicit(key, size_of(key^))
}

@(private = "file")
VoiceE2EESpeaker_wipe :: proc(speaker: ^VoiceE2EESpeaker) {
	VoiceE2EESpeakerKey_wipe(&speaker.current)
	VoiceE2EESpeakerKey_wipe(&speaker.previous)
}

@(private = "file")
VoiceE2EEState_clearPending :: proc(e2ee: ^VoiceE2EEState) {
	for &payload in e2ee.pending {
		common.ServerVoiceKeyPayload_deinit(&payload)
	}
	clear(&e2ee.pending)
}

// Ends the voice session's keys: every key wiped, pending ones freed. Keeps the statistics, the
// harness settings and the notes.
VoiceE2EEState_reset :: proc(e2ee: ^VoiceE2EEState) {
	for &speaker in e2ee.speakers {
		VoiceE2EESpeaker_wipe(&speaker)
	}
	clear(&e2ee.speakers)
	VoiceE2EEState_clearPending(e2ee)
	crypto.zero_explicit(&e2ee.voiceSessionID, size_of(e2ee.voiceSessionID))
	e2ee.active = false
	e2ee.serverID = 0
	e2ee.roomID = 0
	e2ee.selfUserID = 0
	e2ee.nextGeneration = 0
	e2ee.hasSendKey = false
	e2ee.sendEpoch = 0
	e2ee.sendGeneration = 0
	e2ee.sendCreatedAtMS = 0
	e2ee.sendRemovals = 0
	e2ee.sealing = false
	e2ee.rotatePending = false
	e2ee.refusedRetry = {}
	e2ee.lastRequestRotateMS = 0
	e2ee.requestWaits = false
	clear(&e2ee.sealedTo)
	e2ee.participantKeyNew = false
	e2ee.lastKeyRotateMS = 0
	e2ee.epoch = 0
	e2ee.graceEpoch = 0
	e2ee.graceUntilMS = 0
}

VoiceE2EEState_deinit :: proc(e2ee: ^VoiceE2EEState) {
	VoiceE2EEState_reset(e2ee)
	delete(e2ee.speakers)
	delete(e2ee.sealedTo)
	delete(e2ee.pending)
	delete(e2ee.notes)
	e2ee^ = {}
}

@(private = "file")
State_voiceE2EENote :: proc(state: ^State, note: VoiceKeyNote) {
	e2ee := &state.voice.e2ee
	if e2ee.recordNotes {
		append(&e2ee.notes, note)
	}
}

// Milliseconds since the Unix epoch by this client's clock (or the tests' fixed one).
State_voiceE2EENowMS :: proc(state: ^State) -> i64 {
	if state.voice.e2ee.nowOverrideMS != 0 {
		return state.voice.e2ee.nowOverrideMS
	}
	return time.to_unix_nanoseconds(time.now()) / 1_000_000
}

@(private = "file")
State_voiceE2EERotateMS :: proc(state: ^State) -> i64 {
	seconds := state.voice.e2ee.rotateSeconds
	if seconds <= 0 {
		seconds = common.VOICE_KEY_ROTATE_SECONDS
	}
	return i64(seconds) * 1000
}

// Whether voice on serverID, roomID is the encrypted session this file manages.
@(private = "file")
State_voiceE2EEIsActiveIn :: proc(state: ^State, serverID, roomID: int) -> bool {
	e2ee := &state.voice.e2ee
	return e2ee.active && e2ee.serverID == serverID && e2ee.roomID == roomID
}

// ── Joining ──────────────────────────────────────────────────────

// Why this profile cannot join roomID's encrypted voice now, or "" when it can (design 7.2): the
// verified log must be loaded and have this account as a member and this device, and the profile
// must have a valid encryption key. Static strings.
State_voiceE2EEJoinBlocker :: proc(state: ^State, serverID, roomID: int) -> string {
	if _, _, keyOK := Config_encryptionKey(state.config); !keyOK {
		return ROOM_NO_ENCRYPTION_KEY_NOTE
	}
	log := State_findRoomLog(state, serverID, roomID)
	if log != nil && log.status == .Failed {
		return ROOM_LOG_CHANGED_WARNING
	}
	verified := State_roomLogVerified(state, serverID, roomID)
	if verified == nil || verified.version == 0 {
		return VOICE_E2EE_SETTING_UP_NOTE
	}
	if !common.RoomLogState_isMember(verified^, State_selfUserID(state, serverID)) {
		return ROOM_NOT_A_LOG_MEMBER_NOTE
	}
	return State_roomLogOwnDeviceNote(state, serverID, roomID)
}

// What an encrypted room's engine is created with: the server's pinned key, the room and this
// account. ok is false (with a reason) when the server key or the account is not known yet.
State_voiceE2EEEngineEncryption :: proc(
	state: ^State,
	serverID, roomID: int,
) -> (
	encryption: VoiceEngineEncryption,
	reason: string,
	ok: bool,
) {
	keys := State_roomChainKeys(state, serverID)
	defer RoomChainKeys_wipe(&keys)
	if !keys.ready || keys.ownUserID <= 0 {
		return {}, VOICE_E2EE_SETTING_UP_NOTE, false
	}
	return VoiceEngineEncryption {
			enabled = true,
			serverIdentityPublicKey = keys.serverIdentityPublicKey,
			roomID = roomID,
			selfUserID = keys.ownUserID,
		},
		"",
		true
}

// The engine of an encrypted room started. A new join (restart false) starts a new voice
// session; a reopened engine (State_voiceRestartEngine) keeps it. Either way the engine gets
// every speaker key held and this participant makes a new generation, so no key is ever used
// by two engines.
State_voiceE2EEEngineStarted :: proc(state: ^State, restart: bool) {
	e2ee := &state.voice.e2ee
	serverID := state.voice.serverID
	roomID := state.voice.roomID
	if !restart || !State_voiceE2EEIsActiveIn(state, serverID, roomID) {
		VoiceE2EEState_reset(e2ee)
		sessionID, ok := common.generateVoiceSessionID()
		if !ok {
			return // the engine sends nothing without a key
		}
		e2ee.voiceSessionID = sessionID
		e2ee.active = true
		e2ee.serverID = serverID
		e2ee.roomID = roomID
		e2ee.selfUserID = State_selfUserID(state, serverID)
		if verified := State_roomLogVerified(state, serverID, roomID); verified != nil {
			e2ee.epoch = verified.version
		}
	}
	e2ee.hasSendKey = false
	for &speaker in e2ee.speakers {
		State_voiceE2EEPushSpeaker(state, &speaker)
	}
	State_voiceE2EERotate(state, restart ? .Engine : .Join)
}

// Voice ended (left, refused, removed, the session lost): every key goes.
State_voiceE2EEEnd :: proc(state: ^State) {
	VoiceE2EEState_reset(&state.voice.e2ee)
}

// ── Speaking ─────────────────────────────────────────────────────

// Makes a new generation and has it sealed; State_voiceE2EEKeySealed sends it and gives it to the
// engine. Waits (rotatePending) for the verified log, for the removal of a device to be in it, or
// for keys being fetched. Somebody who may not write in the room any more, or whose log failed,
// sends no more frames.
State_voiceE2EERotate :: proc(state: ^State, rotation: VoiceKeyRotation) {
	e2ee := &state.voice.e2ee
	engine := state.voice.engine
	if !e2ee.active || engine == nil {
		return
	}
	// What is being sealed now is not the newest generation any more.
	e2ee.sealing = false
	serverID := e2ee.serverID
	roomID := e2ee.roomID
	log := State_findRoomLog(state, serverID, roomID)
	if log != nil && log.status == .Failed {
		State_voiceE2EEDropSendKey(state)
		e2ee.rotatePending = false
		return
	}
	verified := State_roomLogVerified(state, serverID, roomID)
	if verified == nil {
		State_voiceE2EEWait(state, rotation)
		State_requestRoomLog(state, serverID, roomID)
		return
	}
	selfUserID := e2ee.selfUserID
	if verified.version == 0 ||
	   !common.RoomLogState_isMember(verified^, selfUserID) ||
	   len(State_roomLogOwnDeviceNote(state, serverID, roomID)) > 0 {
		// Not in the log at this epoch: nobody would take a key from this device.
		State_voiceE2EEDropSendKey(state)
		e2ee.rotatePending = false
		return
	}
	if State_roomWaits(state, serverID, roomID) {
		// The server let the log go on without the removal of a device that this profile knows of:
		// no key until it is in the log (D34). Or a lost computer let somebody in (D33).
		State_voiceE2EEDropSendKey(state)
		State_voiceE2EEWait(state, rotation)
		return
	}
	epoch := verified.version
	removals := State_roomLogKnownRemovals(state, serverID, roomID)
	if e2ee.sendEpoch != epoch || e2ee.sendRemovals != removals {
		// Somebody who has the key is out: it is not used while the next one is made.
		State_voiceE2EEDropSendKey(state)
	}
	recipients, waits, ok := State_roomKeyRecipients(state, serverID, roomID, false)
	if waits {
		State_voiceE2EEWait(state, rotation)
		return
	}
	logHash, hasHash := State_roomLogHashAt(state, serverID, roomID, epoch)
	signingKey, signingError := State_messageSigningKey(state, serverID)
	defer MessageSigningKey_wipe(&signingKey)
	voiceKey, keyOK := common.generateVoiceKey()
	defer common.VoiceKey_wipe(&voiceKey)
	if !ok || !hasHash || len(signingError) > 0 || !keyOK {
		return
	}
	e2ee.rotatePending = false
	if len(recipients) == 0 {
		// Nobody else can hear this room: no key to send.
		State_voiceE2EEDropSendKey(state)
		e2ee.sendEpoch = epoch
		e2ee.sendRemovals = removals
		return
	}
	nowMS := State_voiceE2EENowMS(state)
	task := KeySealVoice {
		fields = {
			serverIdentityPublicKey = engine.config.encryption.serverIdentityPublicKey,
			roomID                  = roomID,
			epoch                   = epoch,
			senderUserID            = selfUserID,
			voiceSessionID          = e2ee.voiceSessionID,
			generation              = e2ee.nextGeneration,
			createdAtUnix           = nowMS / 1000,
			logHash                 = logHash,
		},
		voiceKey = voiceKey,
		rotation = rotation,
		createdAtMS = nowMS,
		removals = removals,
	}
	defer crypto.zero_explicit(&task, size_of(task))
	e2ee.nextGeneration += 1
	e2ee.sealing = true
	e2ee.requestWaits = false
	State_sealKey(state, serverID, roomID, task, recipients[:], signingKey)
}

// A rotation has to wait for the log or for keys, and is tried again when they changed.
@(private = "file")
State_voiceE2EEWait :: proc(state: ^State, rotation: VoiceKeyRotation) {
	state.voice.e2ee.rotatePending = true
	state.voice.e2ee.pendingRotation = rotation
}

// This participant sends no frames until it has another key.
@(private = "file")
State_voiceE2EEDropSendKey :: proc(state: ^State) {
	if engine := state.voice.engine; engine != nil {
		VoiceEngine_clearSendKey(engine)
		State_videoKeysClearSend(state)
	}
	state.voice.e2ee.hasSendKey = false
}

// A generation is sealed: it goes out and into the engine. Only the newest one counts, and only
// when the room is still as it was when it was made (sealing may have taken a while).
State_voiceE2EEKeySealed :: proc(state: ^State, job: ^KeySealJob) {
	e2ee := &state.voice.e2ee
	engine := state.voice.engine
	serverID, roomID := job.serverID, job.roomID
	task := &job.task.(KeySealVoice)
	fields := task.fields
	if !e2ee.sealing ||
	   engine == nil ||
	   !State_voiceE2EEIsActiveIn(state, serverID, roomID) ||
	   e2ee.voiceSessionID != fields.voiceSessionID ||
	   e2ee.nextGeneration != fields.generation + 1 {
		return
	}
	e2ee.sealing = false
	verified := State_roomLogVerified(state, serverID, roomID)
	if verified == nil ||
	   verified.version != fields.epoch ||
	   State_roomLogKnownRemovals(state, serverID, roomID) != task.removals ||
	   State_roomWaits(state, serverID, roomID) {
		State_voiceE2EERotate(state, task.rotation)
		return
	}
	if job.err != .None {
		return
	}
	participants := State_voiceRoomParticipants(state, serverID, roomID)
	inCall := make([]int, len(participants), context.temp_allocator)
	for participant, index in participants {
		inCall[index] = participant.userId
	}
	sent, _ := State_voiceSendControl(
		state,
		serverID,
		VoiceControlRequest {
			kind = .Key,
			roomID = roomID,
			epoch = fields.epoch,
			voiceSessionID = fields.voiceSessionID,
			generation = fields.generation,
			createdAt = fields.createdAtUnix,
			logHash = fields.logHash,
			signer = common.MessageSigningKey_signer(job.signingKey),
			envelope = job.envelope[:job.length],
			inCall = inCall,
		},
	)
	if !sent {
		// Not connected: the engine stops with the session, and the next one starts over.
		State_voiceE2EEDropSendKey(state)
		return
	}
	sendKey := VoiceEngineKey {
		set            = true,
		epoch          = fields.epoch,
		voiceSessionID = fields.voiceSessionID,
		generation     = fields.generation,
		key            = task.voiceKey,
	}
	defer crypto.zero_explicit(&sendKey, size_of(sendKey))
	VoiceEngine_setSendKey(engine, sendKey)
	// The video streams (#207) derive their keys from this one, from their next frame.
	State_videoKeysSetSend(state, sendKey)
	e2ee.hasSendKey = true
	e2ee.sendEpoch = fields.epoch
	e2ee.sendRemovals = task.removals
	e2ee.sendGeneration = fields.generation
	e2ee.sendCreatedAtMS = task.createdAtMS
	clear(&e2ee.sealedTo)
	for recipient in job.recipients {
		append(
			&e2ee.sealedTo,
			VoiceE2EERecipient{recipient.userID, recipient.deviceKey, recipient.keyID},
		)
	}
	// A key may have changed while it was sealed.
	e2ee.participantKeyNew = State_voiceE2EEParticipantKeyIsNew(state)
	e2ee.stats.sent += 1
	State_voiceE2EENote(
		state,
		{
			kind = .Sent,
			serverID = serverID,
			roomID = roomID,
			userID = fields.senderUserID,
			epoch = fields.epoch,
			generation = fields.generation,
			rotation = task.rotation,
		},
	)
}

// Whether a device of another participant could have a wrap that the current generation lacks: it
// has another encryption key by now, or the first one that may be used.
@(private = "file")
State_voiceE2EEParticipantKeyIsNew :: proc(state: ^State) -> bool {
	e2ee := &state.voice.e2ee
	verified := State_roomLogVerified(state, e2ee.serverID, e2ee.roomID)
	if verified == nil {
		return false
	}
	for participant in State_voiceRoomParticipants(state, e2ee.serverID, e2ee.roomID) {
		userID := participant.userId
		info := State_e2eePeerKeyInfo(state, e2ee.serverID, userID)
		if userID == e2ee.selfUserID ||
		   !info.canEncrypt ||
		   info.identityPublicKey != verified.members[userID] {
			continue
		}
		recipients := State_roomKeyRecipientsFor(state, e2ee.serverID, e2ee.roomID, userID, {})
		for recipient in recipients {
			sealed := VoiceE2EERecipient{recipient.userID, recipient.deviceKey, recipient.keyID}
			if !slice.contains(e2ee.sealedTo[:], sealed) {
				return true
			}
		}
	}
	return false
}

// Rotates for a participant's new key, or for a request that waits, once the interval since the
// last such rotation has passed.
@(private = "file")
State_voiceE2EERotateForParticipant :: proc(state: ^State) {
	e2ee := &state.voice.e2ee
	nowMS := State_voiceE2EENowMS(state)
	isDue :: proc(nowMS, lastMS: i64) -> bool {
		INTERVAL_MS :: i64(common.VOICE_KEY_REQUEST_INTERVAL_SECONDS) * 1000
		return lastMS == 0 || nowMS - lastMS >= INTERVAL_MS
	}
	if e2ee.participantKeyNew && isDue(nowMS, e2ee.lastKeyRotateMS) {
		e2ee.participantKeyNew = false
		e2ee.lastKeyRotateMS = nowMS
		State_voiceE2EERotate(state, .ParticipantKey)
	}
	if e2ee.requestWaits && isDue(nowMS, e2ee.lastRequestRotateMS) {
		e2ee.requestWaits = false
		e2ee.lastRequestRotateMS = nowMS
		State_voiceE2EERotate(state, .Request)
	}
}

// ServerVoiceKeyRequest: requesterUserID, a member of the current epoch, holds no usable key
// of this participant's. Rotating instead of re-sealing keeps one path and also reaches
// members whose keys arrived since; at most once every VOICE_KEY_REQUEST_INTERVAL_SECONDS. A
// request before that waits, because the member asks only once: another device that takes the call
// over, or that signed its key again after a removal, has often been preceded by one.
State_voiceE2EEReceiveRequest :: proc(state: ^State, serverID, roomID, requesterUserID: int) {
	if !State_voiceE2EEIsActiveIn(state, serverID, roomID) {
		return
	}
	e2ee := &state.voice.e2ee
	e2ee.stats.requestsReceived += 1
	State_voiceE2EENote(
		state,
		{kind = .RequestReceived, serverID = serverID, roomID = roomID, userID = requesterUserID},
	)
	verified := State_roomLogVerified(state, serverID, roomID)
	if verified == nil || !common.RoomLogState_isMember(verified^, requesterUserID) {
		return
	}
	e2ee.requestWaits = true
	State_voiceE2EERotateForParticipant(state)
}

// ── Listening ────────────────────────────────────────────────────

@(private = "file")
State_voiceE2EESpeaker :: proc(state: ^State, userID: int) -> ^VoiceE2EESpeaker {
	e2ee := &state.voice.e2ee
	for &speaker in e2ee.speakers {
		if speaker.userID == userID {
			return &speaker
		}
	}
	// The entries hold key bytes: growing the array copies them, so the old buffer is wiped
	// before it is freed instead of leaving a copy behind.
	common.appendWiping(&e2ee.speakers, VoiceE2EESpeaker{userID = userID})
	return &e2ee.speakers[len(e2ee.speakers) - 1]
}

@(private = "file")
voiceE2EEEngineKey :: proc(key: VoiceE2EESpeakerKey) -> VoiceEngineKey {
	if !key.set {
		return {}
	}
	return VoiceEngineKey {
		set = true,
		epoch = key.epoch,
		voiceSessionID = key.voiceSessionID,
		generation = key.generation,
		key = key.key,
	}
}

// Gives the engine speaker's keys as held here.
@(private = "file")
State_voiceE2EEPushSpeaker :: proc(state: ^State, speaker: ^VoiceE2EESpeaker) {
	engine := state.voice.engine
	if engine == nil || speaker.userID <= 0 {
		return
	}
	current := voiceE2EEEngineKey(speaker.current)
	previous := voiceE2EEEngineKey(speaker.previous)
	defer crypto.zero_explicit(&current, size_of(current))
	defer crypto.zero_explicit(&previous, size_of(previous))
	_ = VoiceEngine_setSpeakerKeys(engine, u32(speaker.userID), current, previous)
	// The speaker's video (#207) opens with keys derived from these.
	State_videoKeysSetSpeaker(state, u32(speaker.userID), current, previous)
}

@(private = "file")
State_voiceE2EERefuse :: proc(
	state: ^State,
	payload: ^common.ServerVoiceKeyPayload,
	refusal: VoiceKeyRefusal,
	err: common.E2EEError = .None,
) {
	e2ee := &state.voice.e2ee
	e2ee.stats.refused[refusal] += 1
	if refusal != .Duplicate {
		State_voiceE2EESpeaker(state, payload.senderId).lastRefusal = refusal
	}
	State_voiceE2EENote(
		state,
		{
			kind = .Refused,
			serverID = e2ee.serverID,
			roomID = payload.roomId,
			userID = payload.senderId,
			epoch = payload.epoch,
			generation = payload.generation,
			refusal = refusal,
			error = err,
		},
	)
}

// Moves payload into the pending list (it is cleared), replacing an older one of its sender.
@(private = "file")
State_voiceE2EEHold :: proc(state: ^State, payload: ^common.ServerVoiceKeyPayload) {
	e2ee := &state.voice.e2ee
	for &held in e2ee.pending {
		if held.senderId == payload.senderId {
			common.ServerVoiceKeyPayload_deinit(&held)
			held = payload^
			payload^ = {}
			return
		}
	}
	if len(e2ee.pending) >= VOICE_E2EE_PENDING_MAX {
		common.ServerVoiceKeyPayload_deinit(payload)
		return
	}
	append(&e2ee.pending, payload^)
	payload^ = {}
}

// ServerVoiceKey: takes the payload (it is cleared or left for the caller to free). See the
// rules at the top of this file.
State_voiceE2EEReceiveKey :: proc(
	state: ^State,
	serverID: int,
	payload: ^common.ServerVoiceKeyPayload,
) {
	if !State_voiceE2EEIsActiveIn(state, serverID, payload.roomId) {
		return
	}
	e2ee := &state.voice.e2ee
	roomID := payload.roomId
	senderID := payload.senderId
	if senderID <= 0 || senderID == e2ee.selfUserID {
		return
	}
	log := State_findRoomLog(state, serverID, roomID)
	if log != nil && log.status == .Failed {
		State_voiceE2EERefuse(state, payload, .LogFailed)
		return
	}
	verified := State_roomLogVerified(state, serverID, roomID)
	if verified == nil || payload.epoch > verified.version {
		// Held until the log catches up.
		State_voiceE2EEHold(state, payload)
		State_requestRoomLog(state, serverID, roomID)
		return
	}
	nowMS := State_voiceE2EENowMS(state)
	if payload.epoch < verified.version {
		inGrace :=
			e2ee.graceUntilMS != 0 && nowMS < e2ee.graceUntilMS && payload.epoch >= e2ee.graceEpoch
		if !inGrace {
			State_voiceE2EERefuse(state, payload, .OldEpoch)
			return
		}
	}
	if !State_roomLogWasMember(state, serverID, roomID, senderID, payload.epoch) {
		State_voiceE2EERefuse(state, payload, .NotMember)
		return
	}
	logIdentity, named := verified.identities[senderID]
	info := State_e2eePeerKeyInfo(state, serverID, senderID)
	if !info.hasPin && info.blockReason == .Pending {
		State_voiceE2EEHold(state, payload)
		fetch := [1]int{senderID}
		State_e2eeRequestUserKeys(state, serverID, fetch[:])
		return
	}
	if !named || !info.hasPin || info.identityPublicKey != logIdentity {
		State_voiceE2EERefuse(state, payload, .NoPin)
		return
	}
	nowSeconds := nowMS / 1000
	if payload.createdAt < nowSeconds - common.VOICE_KEY_MAX_AGE_SECONDS {
		State_voiceE2EERefuse(state, payload, .TooOld)
		return
	}
	if payload.createdAt > nowSeconds + common.VOICE_KEY_MAX_FUTURE_SECONDS {
		State_voiceE2EERefuse(state, payload, .TooNew)
		return
	}
	speaker := State_voiceE2EESpeaker(state, senderID)
	if speaker.hasAccepted {
		sameSession := speaker.acceptedSession == payload.voiceSessionId
		if sameSession && payload.generation == speaker.acceptedGen {
			State_voiceE2EERefuse(state, payload, .Duplicate)
			return
		}
		if (sameSession && payload.generation < speaker.acceptedGen) ||
		   (!sameSession && payload.createdAt < speaker.acceptedAt) {
			State_voiceE2EERefuse(state, payload, .NotNewer)
			return
		}
	}
	keys := State_roomChainKeys(state, serverID)
	defer RoomChainKeys_wipe(&keys)
	if !keys.ready || !keys.hasOwnKeyPair {
		State_voiceE2EERefuse(state, payload, .Failed, .NoWrapForRecipient)
		return
	}
	sender, senderOK := State_senderDevices(state, serverID, roomID, senderID).?
	if !senderOK {
		State_voiceE2EERefuse(state, payload, .NoPin)
		return
	}
	signedBy := messageSignedBy(sender, payload.signer)
	switch signedBy.verdict {
	case .Refused:
		State_voiceE2EEFail(state, payload, .BadSignature)
		return
	case .Unknown:
		if State_messageSignerWaits(state, serverID, senderID, payload.signer) {
			State_voiceE2EEHold(state, payload)
		} else {
			State_voiceE2EEFail(state, payload, .BadSignature)
		}
		return
	case .Check:
	}
	if !common.RoomLogDeviceState_mayWriteAt(
		verified,
		senderID,
		signedBy.deviceKey,
		payload.epoch,
	) {
		State_voiceE2EERefuse(state, payload, .NotMember)
		return
	}
	voiceKey, err := common.openVoiceKey(
		payload.envelope,
		common.VoiceKeyAADFields {
			serverIdentityPublicKey = keys.serverIdentityPublicKey,
			roomID = roomID,
			epoch = payload.epoch,
			senderUserID = senderID,
			voiceSessionID = payload.voiceSessionId,
			generation = payload.generation,
			createdAtUnix = payload.createdAt,
			logHash = payload.logHash,
		},
		signedBy.key,
		keys.ownUserID,
		keys.ownKeyPair,
		common.ServerVoiceKeyPayload_ownWrap(payload^),
		keys.ownKEMKey,
		keys.olderKeys,
	)
	defer common.VoiceKey_wipe(&voiceKey)
	#partial switch err {
	case .None, .NoWrapForRecipient, .UnknownWrapKey:
		// The signature was good, whether there is a wrap or not.
		if !State_voiceE2EEIsFromThisLog(state, serverID, payload, signedBy.device.state) {
			return
		}
	}
	if err == .NoWrapForRecipient || err == .UnknownWrapKey {
		// The same key may come again with the wrap, and the speaker's next one may be for this
		// device's key. When neither comes they are asked once more (State_voiceE2EETick).
		if err == .UnknownWrapKey {
			State_voiceE2EERefuse(state, payload, .UnknownKey, err)
		} else {
			State_voiceE2EERefuse(state, payload, .NoWrap)
		}
		speaker = State_voiceE2EESpeaker(state, senderID)
		if !speaker.askedAgain {
			speaker.askedAgain = true
			speaker.askAgain = true
			speaker.requested = false
			speaker.missingSinceMS = nowMS
		}
		return
	}
	if err != .None {
		State_voiceE2EEFail(state, payload, err)
		return
	}
	speaker = State_voiceE2EESpeaker(state, senderID)
	VoiceE2EESpeakerKey_wipe(&speaker.previous)
	speaker.previous = speaker.current
	speaker.current = VoiceE2EESpeakerKey {
		set            = true,
		epoch          = payload.epoch,
		voiceSessionID = payload.voiceSessionId,
		generation     = payload.generation,
		createdAt      = payload.createdAt,
		deviceKey      = signedBy.deviceKey,
		key            = voiceKey,
	}
	speaker.hasAccepted = true
	speaker.acceptedSession = payload.voiceSessionId
	speaker.acceptedGen = payload.generation
	speaker.acceptedAt = payload.createdAt
	speaker.missingSinceMS = 0
	speaker.requested = false
	speaker.askAgain = false
	speaker.askedAgain = false
	speaker.lastRefusal = .None
	State_voiceE2EEPushSpeaker(state, speaker)
	e2ee.stats.accepted += 1
	State_voiceE2EENote(
		state,
		{
			kind = .Accepted,
			serverID = serverID,
			roomID = roomID,
			userID = senderID,
			epoch = payload.epoch,
			generation = payload.generation,
		},
	)
}

// The key does not open. Final: never retried, and the failure itself never makes a request.
@(private = "file")
State_voiceE2EEFail :: proc(
	state: ^State,
	payload: ^common.ServerVoiceKeyPayload,
	err: common.E2EEError,
) {
	State_voiceE2EERefuse(state, payload, .Failed, err)
	State_voiceE2EESpeaker(state, payload.senderId).requested = true
}

// Whether a key under a good signature is by a device in good standing that has the same member log
// as this client (D35). A removed device is not heard: it has no business in a call, and a voice
// has no row to put a warning on. False: the key is dealt with.
@(private = "file")
State_voiceE2EEIsFromThisLog :: proc(
	state: ^State,
	serverID: int,
	payload: ^common.ServerVoiceKeyPayload,
	device: MessageDeviceState,
) -> bool {
	logHash, ok := State_roomLogHashAt(state, serverID, payload.roomId, payload.epoch)
	isSame := ok && logHash == payload.logHash
	switch device {
	case .Removed, .AccountKeyRemoved:
		State_voiceE2EERefuse(state, payload, .RemovedDevice)
		return false
	case .Waiting:
		// A list that the signer names is missing. Nothing is sealed to the account until it is
		// here.
		_ = State_messageSignerWaits(state, serverID, payload.senderId, payload.signer)
		if !isSame {
			State_voiceE2EEHold(state, payload)
		}
		return isSame
	case .Current:
	}
	if !isSame {
		State_voiceE2EERefuse(state, payload, .LogFailed)
		State_roomLogDiffers(state, serverID, payload.roomId, payload.epoch)
	}
	return isSame
}

// Forgets the keys of speakers whose device was removed since they were taken.
@(private = "file")
State_voiceE2EEDropRemovedSpeakers :: proc(state: ^State) {
	e2ee := &state.voice.e2ee
	for &speaker in e2ee.speakers {
		changed := false
		for key in ([2]^VoiceE2EESpeakerKey{&speaker.current, &speaker.previous}) {
			if key.set &&
			   State_deviceIsRemoved(state, e2ee.serverID, speaker.userID, key.deviceKey) {
				VoiceE2EESpeakerKey_wipe(key)
				changed = true
			}
		}
		if changed {
			speaker.lastRefusal = .RemovedDevice
			State_voiceE2EEPushSpeaker(state, &speaker)
		}
	}
}

// Looks at the held keys again (the log or pins moved).
@(private = "file")
State_voiceE2EERetryPending :: proc(state: ^State) {
	e2ee := &state.voice.e2ee
	if len(e2ee.pending) == 0 {
		return
	}
	waiting := e2ee.pending
	e2ee.pending = nil
	for &payload in waiting {
		State_voiceE2EEReceiveKey(state, e2ee.serverID, &payload)
		common.ServerVoiceKeyPayload_deinit(&payload)
	}
	delete(waiting)
}

// The verified log of roomID changed (or failed): a new epoch starts the grace for the old
// keys, clears this participant's send key at once and rotates; held keys are looked at again.
State_voiceE2EELogChanged :: proc(state: ^State, serverID, roomID: int) {
	if !State_voiceE2EEIsActiveIn(state, serverID, roomID) {
		return
	}
	e2ee := &state.voice.e2ee
	engine := state.voice.engine
	log := State_findRoomLog(state, serverID, roomID)
	if log != nil && log.status == .Failed {
		// Nothing of this room can be trusted any more: no key is used either way.
		State_voiceE2EEDropSendKey(state)
		if engine != nil {
			VoiceEngine_clearSpeakerKeys(engine)
			State_videoKeysClearSpeakers(state)
		}
		for &speaker in e2ee.speakers {
			VoiceE2EESpeaker_wipe(&speaker)
		}
		VoiceE2EEState_clearPending(e2ee)
		return
	}
	verified := State_roomLogVerified(state, serverID, roomID)
	if verified == nil {
		return
	}
	if verified.version > e2ee.epoch {
		if e2ee.epoch > 0 {
			e2ee.graceEpoch = e2ee.epoch
			e2ee.graceUntilMS =
				State_voiceE2EENowMS(state) + i64(common.VOICE_EPOCH_GRACE_SECONDS) * 1000
		}
		e2ee.epoch = verified.version
		e2ee.refusedRetry = {}
	}
	State_voiceE2EERetryPending(state)
	if verified.version != e2ee.sendEpoch {
		// Frames of the new epoch wait for its key; the old one is never used again.
		State_voiceE2EEDropSendKey(state)
	}
	if e2ee.sealing {
		return // State_voiceE2EEKeySealed looks at the log
	}
	if !e2ee.hasSendKey || e2ee.rotatePending {
		rotation := e2ee.rotatePending ? e2ee.pendingRotation : VoiceKeyRotation.Epoch
		if verified.version != e2ee.sendEpoch {
			rotation = .Epoch
		}
		State_voiceE2EERotate(state, rotation)
	}
}

// Nobody in roomID gets anything from this client for now (State_roomWaits): its key is not used
// any more, and the next one waits.
State_voiceE2EEHeld :: proc(state: ^State, serverID, roomID: int) {
	if State_voiceE2EEIsActiveIn(state, serverID, roomID) {
		State_voiceE2EERotate(state, .Removal)
	}
}

// Pins changed (fetched, pushed, trusted): a rotation that waited for members' keys goes on, held
// keys are looked at again, a removed device loses this participant's voice key (D34) and is not
// heard any more, and a participant's new encryption key gets a new voice key.
State_voiceE2EEKeysChanged :: proc(state: ^State, serverID: int) {
	e2ee := &state.voice.e2ee
	if !e2ee.active || e2ee.serverID != serverID {
		return
	}
	State_voiceE2EEDropRemovedSpeakers(state)
	State_voiceE2EERetryPending(state)
	isRemoval :=
		e2ee.hasSendKey &&
		State_roomLogEpoch(state, serverID, e2ee.roomID) == e2ee.sendEpoch &&
		State_roomLogKnownRemovals(state, serverID, e2ee.roomID) != e2ee.sendRemovals
	if isRemoval || e2ee.rotatePending {
		// A removal often waits for the account's new keys, and stays the reason.
		isRemoval ||= e2ee.pendingRotation == .Removal
		State_voiceE2EERotate(state, isRemoval ? .Removal : .Keys)
		return
	}
	if e2ee.hasSendKey && State_voiceE2EEParticipantKeyIsNew(state) {
		e2ee.participantKeyNew = true
		State_voiceE2EERotateForParticipant(state)
	}
}

// The server sent something of roomID's member log, and what it brought has been applied. A
// rotation that waits for the log goes on, also when there was nothing new in it: after a refused
// key that is the only sign that this side has the newest log (State_voiceE2EEProtocolError).
State_voiceE2EELogAnswered :: proc(state: ^State, serverID, roomID: int) {
	e2ee := &state.voice.e2ee
	if !State_voiceE2EEIsActiveIn(state, serverID, roomID) ||
	   !e2ee.rotatePending ||
	   e2ee.sealing ||
	   E2EERetry_paused(e2ee.refusedRetry, State_e2eeNowMS(state)) {
		return
	}
	log := State_findRoomLog(state, serverID, roomID)
	if log == nil || log.status != .Verified || log.state.version < log.serverHead {
		return // The rest is on its way
	}
	State_voiceE2EERotate(state, e2ee.pendingRotation)
}

// A ServerProtocolError on serverID: "Voice key is out of date" means the log moved on at the
// server. The refusal does not say which key it is about. It may be one from before this side heard
// of the new epoch, whose successor went out already, so the log may have nothing new when it is
// fetched: its answer makes the next key (State_voiceE2EELogAnswered), not its change. A server
// that goes on refusing gets a key after each pause (State_voiceE2EETick).
State_voiceE2EEProtocolError :: proc(state: ^State, serverID: int, message: string) {
	e2ee := &state.voice.e2ee
	if !e2ee.active || e2ee.serverID != serverID {
		return
	}
	if message == common.VOICE_KEY_OUT_OF_DATE_MESSAGE {
		State_voiceE2EEDropSendKey(state)
		if !e2ee.sealing {
			// What is being sealed now has not been refused.
			State_voiceE2EEWait(state, .Epoch)
		}
		E2EERetry_failed(&e2ee.refusedRetry, State_e2eeNowMS(state), rand.float64())
		if e2ee.refusedRetry.failures == 1 {
			e2ee.refusedRetry.dueMS = 0
		}
		State_requestRoomLog(state, serverID, e2ee.roomID)
	}
}

// Periodic work while an encrypted room's voice runs (the frame loop and the harness call it):
// the timed rotation, the end of an epoch's grace, and asking participants without a key.
State_voiceE2EETick :: proc(state: ^State) {
	e2ee := &state.voice.e2ee
	if !e2ee.active || state.voice.engine == nil {
		return
	}
	nowMS := State_voiceE2EENowMS(state)
	if e2ee.hasSendKey &&
	   !e2ee.sealing &&
	   nowMS - e2ee.sendCreatedAtMS >= State_voiceE2EERotateMS(state) {
		State_voiceE2EERotate(state, .Timer)
	}
	if e2ee.rotatePending &&
	   !e2ee.sealing &&
	   e2ee.refusedRetry.dueMS != 0 &&
	   !E2EERetry_paused(e2ee.refusedRetry, State_e2eeNowMS(state)) {
		e2ee.refusedRetry.dueMS = 0
		State_voiceE2EERotate(state, e2ee.pendingRotation)
	}
	State_voiceE2EERotateForParticipant(state)
	if e2ee.graceUntilMS != 0 && nowMS >= e2ee.graceUntilMS {
		e2ee.graceUntilMS = 0
		for &speaker in e2ee.speakers {
			changed := false
			if speaker.previous.set && speaker.previous.epoch < e2ee.epoch {
				VoiceE2EESpeakerKey_wipe(&speaker.previous)
				changed = true
			}
			if speaker.current.set && speaker.current.epoch < e2ee.epoch {
				VoiceE2EESpeakerKey_wipe(&speaker.current)
				changed = true
			}
			if changed {
				State_voiceE2EEPushSpeaker(state, &speaker)
			}
		}
	}
	// Participants without a usable key are asked once, after VOICE_KEY_MISSING_REQUEST_MS.
	for participant in State_voiceRoomParticipants(state, e2ee.serverID, e2ee.roomID) {
		userID := participant.userId
		if userID == e2ee.selfUserID || userID <= 0 {
			continue
		}
		speaker := State_voiceE2EESpeaker(state, userID)
		usable := speaker.current.set && speaker.current.epoch >= e2ee.epoch
		if usable && !speaker.askAgain {
			speaker.missingSinceMS = 0
			continue
		}
		if speaker.missingSinceMS == 0 {
			speaker.missingSinceMS = nowMS
			continue
		}
		if speaker.requested || nowMS - speaker.missingSinceMS < VOICE_KEY_MISSING_REQUEST_MS {
			continue
		}
		speaker.requested = true
		speaker.askAgain = false
		sent, _ := State_voiceSendControl(
			state,
			e2ee.serverID,
			VoiceControlRequest{kind = .RequestKey, roomID = e2ee.roomID, senderID = userID},
		)
		if sent {
			e2ee.stats.requestsSent += 1
			State_voiceE2EENote(
				state,
				{
					kind = .Requested,
					serverID = e2ee.serverID,
					roomID = e2ee.roomID,
					userID = userID,
				},
			)
		}
	}
}

// ── View ─────────────────────────────────────────────────────────

// The note on a participant of the joined encrypted room: "" when its key is held, else why
// it cannot be heard (allocator, or static).
State_voiceE2EEParticipantNote :: proc(
	state: ^State,
	serverID, roomID, userID: int,
	allocator := context.temp_allocator,
) -> string {
	e2ee := &state.voice.e2ee
	if !State_voiceE2EEIsActiveIn(state, serverID, roomID) || userID == e2ee.selfUserID {
		return ""
	}
	for speaker in e2ee.speakers {
		if speaker.userID != userID {
			continue
		}
		if speaker.current.set && speaker.current.epoch >= e2ee.epoch {
			return ""
		}
		if speaker.lastRefusal == .TooOld || speaker.lastRefusal == .TooNew {
			return VOICE_E2EE_CLOCK_NOTE
		}
		break
	}
	name := common.nameInText(State_e2eeUserName(state, serverID, userID))
	return fmt.aprintf(VOICE_E2EE_WAITING_FORMAT, name, allocator = allocator)
}
