package client

// Encrypted video in encrypted rooms (#89 design 6, V16, #207): the keys the video threads seal
// and open frames with. There is no video key of its own on the wire: a stream's key is derived
// from its sender's current E6 voice key (common.deriveVideoKey with the stream's
// streamSessionId and kind), so whoever holds the voice key can open the video, and E6's
// rotation, epoch and freshness rules carry over unchanged.
//
// The UI thread's voice e2ee code (voice_e2ee.odin) hands the voice engine its keys; at every
// one of those places it also hands them to this table (State_videoKeys*), under the table's
// mutex, so the video threads see exactly the keys the voice engine has:
//   - the send key: this participant's current voice key (none while the voice engine has
//     none: a new epoch, a key whose envelope could not go out, a failed log);
//   - every speaker's current and previous key, which the frame's keyId picks between.
// The senders' encode threads and the receive thread copy the table when its version moved and
// derive the stream keys themselves (VideoDerivedKeys), so the UI thread never derives and no
// thread blocks another for longer than a copy.
//
// Keys live only in memory: never in the key store or config.json. The table is wiped when a
// key is replaced, when voice ends (the video session is destroyed with the voice session), and
// derived keys are wiped when replaced and when their stream ends.

import "../common"
import "core:crypto"
import "core:sync"

// The voice keys the video threads use, written by the UI thread. version moves on every change.
VideoKeyTable :: struct {
	mutex:        sync.Mutex,
	version:      u64,
	sendKey:      VoiceEngineKey,
	speakers:     [VOICE_MAX_SPEAKERS]VoiceEngineSpeakerKeys,
	speakerCount: int,
}

VideoKeyTable_setSendKey :: proc(table: ^VideoKeyTable, key: VoiceEngineKey) {
	key := key
	key.set = true
	sync.mutex_lock(&table.mutex)
	crypto.zero_explicit(&table.sendKey, size_of(table.sendKey))
	table.sendKey = key
	sync.atomic_add(&table.version, 1)
	sync.mutex_unlock(&table.mutex)
	crypto.zero_explicit(&key, size_of(key))
}

VideoKeyTable_clearSendKey :: proc(table: ^VideoKeyTable) {
	sync.mutex_lock(&table.mutex)
	crypto.zero_explicit(&table.sendKey, size_of(table.sendKey))
	sync.atomic_add(&table.version, 1)
	sync.mutex_unlock(&table.mutex)
}

// Replaces userID's keys; both unset removes the speaker. Returns false when the table is full.
VideoKeyTable_setSpeakerKeys :: proc(
	table: ^VideoKeyTable,
	userID: u32,
	current, previous: VoiceEngineKey,
) -> bool {
	entry := VoiceEngineSpeakerKeys {
		userID   = userID,
		current  = current,
		previous = previous,
	}
	defer crypto.zero_explicit(&entry, size_of(entry))
	sync.mutex_lock(&table.mutex)
	defer sync.mutex_unlock(&table.mutex)
	index := -1
	for keys, at in table.speakers[:table.speakerCount] {
		if keys.userID == userID {
			index = at
			break
		}
	}
	remove := !current.set && !previous.set
	switch {
	case index >= 0 && remove:
		table.speakerCount -= 1
		last := &table.speakers[table.speakerCount]
		crypto.zero_explicit(&table.speakers[index], size_of(VoiceEngineSpeakerKeys))
		table.speakers[index] = last^
		crypto.zero_explicit(last, size_of(VoiceEngineSpeakerKeys))
	case index >= 0:
		crypto.zero_explicit(&table.speakers[index], size_of(VoiceEngineSpeakerKeys))
		table.speakers[index] = entry
	case remove:
		return true
	case table.speakerCount == VOICE_MAX_SPEAKERS:
		return false
	case:
		table.speakers[table.speakerCount] = entry
		table.speakerCount += 1
	}
	sync.atomic_add(&table.version, 1)
	return true
}

VideoKeyTable_clearSpeakerKeys :: proc(table: ^VideoKeyTable) {
	sync.mutex_lock(&table.mutex)
	crypto.zero_explicit(&table.speakers, size_of(table.speakers))
	table.speakerCount = 0
	sync.atomic_add(&table.version, 1)
	sync.mutex_unlock(&table.mutex)
}

VideoKeyTable_wipe :: proc(table: ^VideoKeyTable) {
	sync.mutex_lock(&table.mutex)
	crypto.zero_explicit(&table.sendKey, size_of(table.sendKey))
	crypto.zero_explicit(&table.speakers, size_of(table.speakers))
	table.speakerCount = 0
	sync.atomic_add(&table.version, 1)
	sync.mutex_unlock(&table.mutex)
}

VideoKeyTable_version :: proc(table: ^VideoKeyTable) -> u64 {
	return sync.atomic_load(&table.version)
}

// Copies the send key out (unset when there is none). The caller wipes its copy.
VideoKeyTable_copySendKey :: proc(table: ^VideoKeyTable) -> (key: VoiceEngineKey, version: u64) {
	sync.mutex_lock(&table.mutex)
	key = table.sendKey
	version = sync.atomic_load(&table.version)
	sync.mutex_unlock(&table.mutex)
	return
}

// Copies userID's keys out (both unset when there are none). The caller wipes its copy.
VideoKeyTable_copySpeakerKeys :: proc(
	table: ^VideoKeyTable,
	userID: u32,
) -> (
	keys: VoiceEngineSpeakerKeys,
	version: u64,
) {
	sync.mutex_lock(&table.mutex)
	for entry in table.speakers[:table.speakerCount] {
		if entry.userID == userID {
			keys = entry
			break
		}
	}
	version = sync.atomic_load(&table.version)
	sync.mutex_unlock(&table.mutex)
	return
}

// ── Derived stream keys ───────────────────────────────────────────

// One stream key derived from one voice key, remembered by the voice key's session and
// generation so a frame's keyId finds it without deriving again.
VideoDerivedKey :: struct {
	set:            bool,
	epoch:          int,
	voiceSessionID: common.VoiceSessionID,
	generation:     u32,
	key:            common.VideoKey,
}

// The derived keys of one stream: current and previous, like the voice keys they come from.
VideoDerivedKeys :: struct {
	slots: [2]VideoDerivedKey,
	next:  int,
}

VideoDerivedKeys_wipe :: proc(keys: ^VideoDerivedKeys) {
	crypto.zero_explicit(keys, size_of(keys^))
}

// The stream key for voiceKey, derived once and kept until two newer voice keys pushed it out.
// The returned pointer is valid until the next call.
VideoDerivedKeys_get :: proc(
	keys: ^VideoDerivedKeys,
	voiceKey: ^VoiceEngineKey,
	streamSessionID: common.VideoStreamSessionID,
	kind: common.VideoStreamKind,
) -> ^VideoDerivedKey {
	for &slot in keys.slots {
		if slot.set &&
		   slot.generation == voiceKey.generation &&
		   slot.voiceSessionID == voiceKey.voiceSessionID &&
		   slot.epoch == voiceKey.epoch {
			return &slot
		}
	}
	slot := &keys.slots[keys.next]
	keys.next = (keys.next + 1) % len(keys.slots)
	crypto.zero_explicit(slot, size_of(slot^))
	slot^ = VideoDerivedKey {
		set            = true,
		epoch          = voiceKey.epoch,
		voiceSessionID = voiceKey.voiceSessionID,
		generation     = voiceKey.generation,
		key            = common.deriveVideoKey(&voiceKey.key, streamSessionID, kind),
	}
	return slot
}

// Picks the speaker key whose generation a sealed frame's keyId names: current first, then
// previous. nil when neither matches.
videoSpeakerKeyForKeyID :: proc(keys: ^VoiceEngineSpeakerKeys, keyID: u8) -> ^VoiceEngineKey {
	if keys.current.set && common.videoKeyIDForGeneration(keys.current.generation) == keyID {
		return &keys.current
	}
	if keys.previous.set && common.videoKeyIDForGeneration(keys.previous.generation) == keyID {
		return &keys.previous
	}
	return nil
}

// ── Sealing and opening a frame ───────────────────────────────────

// Seals data, one frame of session's own stream streamSessionID, into out under sendKey. ok is
// false when sealing fails; sendKey must be set.
videoSealFrame :: proc(
	session: ^VideoSession,
	sendKey: ^VoiceEngineKey,
	derived: ^VideoDerivedKeys,
	streamSessionID: common.VideoStreamSessionID,
	header: VideoFrameHeader,
	data: []u8,
	out: []u8,
) -> (
	sealed: []u8,
	ok: bool,
) {
	key := VideoDerivedKeys_get(derived, sendKey, streamSessionID, header.kind)
	fields := common.VideoFrameAADFields {
		serverIdentityPublicKey = session.encryption.serverIdentityPublicKey,
		roomID                  = session.roomID,
		senderUserID            = session.encryption.selfUserID,
		epoch                   = sendKey.epoch,
		voiceSessionID          = sendKey.voiceSessionID,
		generation              = sendKey.generation,
		streamSessionID         = streamSessionID,
		kind                    = header.kind,
		codec                   = header.codec,
		frameNumber             = header.frameNumber,
		timestamp               = header.timestamp,
		flags                   = header.flags,
		layer                   = header.layer,
	}
	n, result := common.sealVideoFrame(&key.key, fields, data, out)
	return out[:n], result == .Ok
}

VideoOpenFrameResult :: enum u8 {
	Opened,
	NotSealed,
	// It is no sealed frame, or was changed on its way.
	Failed,
	// No key for what its sender sealed it with, yet.
	NoKey,
}

// Opens data, one frame of userID's stream in an encrypted room, into out (at least as long).
// keyVersion is the key table's when it was asked for the key (0: it was not).
videoOpenFrame :: proc(
	session: ^VideoSession,
	derived: ^VideoDerivedKeys,
	userID: int,
	streamSessionID: common.VideoStreamSessionID,
	header: VideoFrameHeader,
	data: []u8,
	out: []u8,
) -> (
	opened: []u8,
	result: VideoOpenFrameResult,
	keyVersion: u64,
) {
	if header.flags & common.VIDEO_FRAGMENT_FLAG_SEALED == 0 {
		return nil, .NotSealed, 0
	}
	_, keyID, headerOK := common.peekVideoFrameHeader(data)
	if !headerOK {
		return nil, .Failed, 0
	}
	speakerKeys: VoiceEngineSpeakerKeys
	speakerKeys, keyVersion = VideoKeyTable_copySpeakerKeys(&session.keys, u32(userID))
	defer crypto.zero_explicit(&speakerKeys, size_of(speakerKeys))
	voiceKey := videoSpeakerKeyForKeyID(&speakerKeys, keyID)
	if voiceKey == nil {
		return nil, .NoKey, keyVersion
	}
	key := VideoDerivedKeys_get(derived, voiceKey, streamSessionID, header.kind)
	fields := common.VideoFrameAADFields {
		serverIdentityPublicKey = session.encryption.serverIdentityPublicKey,
		roomID                  = session.roomID,
		senderUserID            = userID,
		epoch                   = voiceKey.epoch,
		voiceSessionID          = voiceKey.voiceSessionID,
		generation              = voiceKey.generation,
		streamSessionID         = streamSessionID,
		kind                    = header.kind,
		codec                   = header.codec,
		frameNumber             = header.frameNumber,
		timestamp               = header.timestamp,
		flags                   = header.flags,
		layer                   = header.layer,
	}
	openResult: common.VideoFrameSealResult
	opened, openResult = common.openVideoFrame(&key.key, fields, data, out)
	if openResult != .Ok {
		return nil, .Failed, keyVersion
	}
	return opened, .Opened, keyVersion
}

// ── State hooks (UI thread) ───────────────────────────────────────

// voice_e2ee.odin calls these wherever it hands the voice engine a key, so the video session's
// table always holds what the voice engine holds. No video session: nothing to do.

State_videoKeysSetSend :: proc(state: ^State, key: VoiceEngineKey) {
	if session := state.video.session; session != nil {
		VideoKeyTable_setSendKey(&session.keys, key)
	}
}

State_videoKeysClearSend :: proc(state: ^State) {
	if session := state.video.session; session != nil {
		VideoKeyTable_clearSendKey(&session.keys)
	}
}

State_videoKeysSetSpeaker :: proc(state: ^State, userID: u32, current, previous: VoiceEngineKey) {
	if session := state.video.session; session != nil {
		_ = VideoKeyTable_setSpeakerKeys(&session.keys, userID, current, previous)
	}
}

State_videoKeysClearSpeakers :: proc(state: ^State) {
	if session := state.video.session; session != nil {
		VideoKeyTable_clearSpeakerKeys(&session.keys)
	}
}
