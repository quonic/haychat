package client

// Which pictures load by themselves (#142, docs/plan/2026-12-24-image-previews.md section 5). What
// loads them is pictures.odin. All of this stays in config.json on this device:
//
// - picture_auto_load, the switch for everything.
// - picture_play_animations: whether GIFs play by themselves (picture_play.odin).
// - A server's picture_rooms: Public rooms of a server where anyone can sign up wait for the user
//   (P24), but not the rooms in this list.
// - A server's picture_people: direct conversations wait until the user has written to that person
//   (P9). The client notes that once, when it opens a message of the user's own whose signature
//   verifies with the user's own key (State_pictureNoteOwnMessage), and never works it out from
//   the messages that happen to be loaded. A yes is for the person with the identity key that was
//   pinned then: somebody else may have the ID after the server's database was reset, and it says
//   nothing about them. An entry the user turned off stays off, whatever the key.
//
// Both hold back pictures of others. The user's own load everywhere (P28, State_pictureRule).
//
// Room and account IDs mean something only on the server that gave them, so both lists count only
// for the pinned key in picture_server_key. That holds for an older client too, which keeps these
// entries when it clears the pin.

import "../common"
import "core:crypto/hash"
import "core:crypto/sha2"
import "core:strings"

SERVER_PICTURE_ROOMS_MAX :: 256
SERVER_PICTURE_PEOPLE_MAX :: 1024

ServerPicturePerson :: struct {
	user_id:         int,
	load:            bool,
	// Of a yes: the SHA-256 of the person's pinned identity key, in hex (owned). A no has none.
	identity_sha256: string `json:"identity_sha256,omitempty"`,
}

// ── config.json ──────────────────────────────────────────────────

Config_pictureAutoLoad :: proc(config: Config) -> bool {
	return config.picture_auto_load.? or_else true
}

// Only off is stored, so config.json says nothing about a default.
Config_setPictureAutoLoad :: proc(config: ^Config, load: bool) {
	config.picture_auto_load = nil
	if !load {
		config.picture_auto_load = false
	}
}

// Whether GIFs play by themselves. Until the user has said so, the desktop does.
Config_picturesPlay :: proc(config: Config, motionReduced: bool) -> bool {
	return config.picture_play_animations.? or_else !motionReduced
}

// Only what differs from the desktop's own setting is stored.
Config_setPicturesPlay :: proc(config: ^Config, play, motionReduced: bool) {
	config.picture_play_animations = nil
	if play == motionReduced {
		config.picture_play_animations = play
	}
}

// Drops invalid and repeated entries (the last one of a person wins) and what is over the limits.
Server_validatePictures :: proc(server: ^Server) {
	rooms := 0
	for roomID in server.picture_rooms {
		repeated := false
		for earlier in server.picture_rooms[:rooms] {
			repeated ||= earlier == roomID
		}
		if roomID > 0 && !repeated && rooms < SERVER_PICTURE_ROOMS_MAX {
			server.picture_rooms[rooms] = roomID
			rooms += 1
		}
	}
	resize(&server.picture_rooms, rooms)
	people := 0
	for &person, index in server.picture_people {
		repeated := false
		for later in server.picture_people[index + 1:] {
			repeated ||= later.user_id == person.user_id
		}
		if !person.load {
			delete(person.identity_sha256)
			person.identity_sha256 = ""
		}
		if person.user_id > 0 &&
		   !repeated &&
		   (!person.load || pictureIdentityIsValid(person.identity_sha256)) &&
		   people < SERVER_PICTURE_PEOPLE_MAX {
			server.picture_people[people] = person
			people += 1
		} else {
			delete(person.identity_sha256)
		}
	}
	resize(&server.picture_people, people)
}

@(private = "file")
pictureIdentityIsValid :: proc(identity: string) -> bool {
	digest: [sha2.DIGEST_SIZE_256]u8
	return common.decodeHexIntoBuffer(identity, digest[:])
}

// What a yes keeps of a person's identity key (temp).
pictureIdentity :: proc(key: common.IdentityPublicKeyBytes) -> string {
	key := key
	digest: [sha2.DIGEST_SIZE_256]u8
	hash.hash_bytes_to_buffer(.SHA256, key[:], digest[:])
	context.allocator = context.temp_allocator
	return common.encodeBytesToHex(digest[:])
}

Server_clearPicturePeople :: proc(server: ^Server) {
	for person in server.picture_people {
		delete(person.identity_sha256)
	}
	clear(&server.picture_people)
}

@(private = "file")
Server_pictureChoicesCount :: proc(server: Server) -> bool {
	return(
		len(server.pinned_server_public_key) > 0 &&
		server.picture_server_key == server.pinned_server_public_key \
	)
}

// Makes the lists those of the pinned key before one changes. False without a pin.
@(private = "file")
Server_pictureChoicesBegin :: proc(server: ^Server) -> bool {
	if len(server.pinned_server_public_key) == 0 {
		return false
	}
	if !Server_pictureChoicesCount(server^) {
		clear(&server.picture_rooms)
		Server_clearPicturePeople(server)
		delete(server.picture_server_key)
		server.picture_server_key = strings.clone(server.pinned_server_public_key)
	}
	return true
}

// Whether the user chose Always load pictures here for the room.
Server_pictureRoom :: proc(server: Server, roomID: int) -> bool {
	if !Server_pictureChoicesCount(server) {
		return false
	}
	for chosen in server.picture_rooms {
		if chosen == roomID {
			return true
		}
	}
	return false
}

// Returns whether anything changed.
Server_setPictureRoom :: proc(server: ^Server, roomID: int, load: bool) -> bool {
	if roomID <= 0 || Server_pictureRoom(server^, roomID) == load {
		return false
	}
	if !Server_pictureChoicesBegin(server) {
		return false
	}
	if load {
		if len(server.picture_rooms) >= SERVER_PICTURE_ROOMS_MAX {
			ordered_remove(&server.picture_rooms, 0) // the oldest
		}
		append(&server.picture_rooms, roomID)
		return true
	}
	for chosen, index in server.picture_rooms {
		if chosen == roomID {
			ordered_remove(&server.picture_rooms, index)
			break
		}
	}
	return true
}

// Whether pictures from userID load by themselves in the direct conversation; nil when the user
// has neither written to them nor chosen. identity is what pictureIdentity says of their pinned
// key, "" without a pin: a yes counts only for the key it was said to.
Server_picturePerson :: proc(server: Server, userID: int, identity: string) -> Maybe(bool) {
	index := Server_picturePersonIndex(server, userID)
	if index < 0 {
		return nil
	}
	person := server.picture_people[index]
	if person.load && person.identity_sha256 != identity {
		return nil
	}
	return person.load
}

// The entry with this ID, whatever its key, or -1.
@(private = "file")
Server_picturePersonIndex :: proc(server: Server, userID: int) -> int {
	if Server_pictureChoicesCount(server) {
		for person, index in server.picture_people {
			if person.user_id == userID {
				return index
			}
		}
	}
	return -1
}

// Returns whether anything changed. There is no yes to somebody without a pinned key.
Server_setPicturePerson :: proc(
	server: ^Server,
	userID: int,
	identity: string,
	load: bool,
) -> bool {
	if userID <= 0 ||
	   (load && !pictureIdentityIsValid(identity)) ||
	   Server_picturePerson(server^, userID, identity) == load ||
	   !Server_pictureChoicesBegin(server) {
		return false
	}
	known := load ? strings.clone(identity) : ""
	if index := Server_picturePersonIndex(server^, userID); index >= 0 {
		person := &server.picture_people[index]
		delete(person.identity_sha256)
		person.load = load
		person.identity_sha256 = known
		return true
	}
	if len(server.picture_people) >= SERVER_PICTURE_PEOPLE_MAX {
		// The oldest yes goes: forgotten, it only brings a button back until the next own message.
		// Never a no, which would come to allow what the user turned off.
		oldest := -1
		for person, index in server.picture_people {
			if person.load {
				oldest = index
				break
			}
		}
		if oldest < 0 {
			delete(known)
			return false
		}
		delete(server.picture_people[oldest].identity_sha256)
		ordered_remove(&server.picture_people, oldest)
	}
	append(
		&server.picture_people,
		ServerPicturePerson{user_id = userID, load = load, identity_sha256 = known},
	)
	return true
}

// Takes over the choices another entry holds for the same server and account.
Server_copyPictures :: proc(server: ^Server, from: Server) {
	clear(&server.picture_rooms)
	append(&server.picture_rooms, ..from.picture_rooms[:])
	Server_clearPicturePeople(server)
	for person in from.picture_people {
		copied := person
		copied.identity_sha256 = strings.clone(person.identity_sha256)
		append(&server.picture_people, copied)
	}
	delete(server.picture_server_key)
	server.picture_server_key = strings.clone(from.picture_server_key)
}

// ── State (UI thread) ────────────────────────────────────────────

// Whether anyone could post pictures in the room (P24): it is Public and the server lets everybody
// sign up. Only then does the room's own choice mean anything. The present state decides, not what
// it was when a picture came.
State_pictureRoomIsOpenToAll :: proc(state: ^State, serverID, roomID: int) -> bool {
	room := State_roomSummary(state, serverID, roomID)
	connection := State_serverConnectionIndex(state^, serverID)
	if room == nil || connection < 0 {
		return true
	}
	return(
		room.access == .Public &&
		state.serverConnections[connection].registrationMode == .Open \
	)
}

// pictureIdentity of the person's pinned key (temp), "" without a pin.
@(private = "file")
State_pictureIdentityOf :: proc(state: ^State, serverID, userID: int) -> string {
	index := State_e2eeServerIndex(state^, serverID)
	if index < 0 {
		return ""
	}
	pin, ok := KeyStore_pin(&state.e2ee[index].store, userID)
	return ok ? pictureIdentity(pin.identityPublicKey) : ""
}

// Whether pictures in a conversation (kind and ID as in AttachmentFileRef) load by themselves as
// far as the conversation is concerned.
State_picturesLoadHere :: proc(
	state: ^State,
	serverID: int,
	kind: common.ReadMarkerKind,
	conversationID: int,
) -> bool {
	server, ok := State_serverConfig(state, serverID)
	if !ok {
		return false
	}
	switch kind {
	case .Room:
		return(
			!State_pictureRoomIsOpenToAll(state, serverID, conversationID) ||
			Server_pictureRoom(server^, conversationID) \
		)
	case .Direct:
		identity := State_pictureIdentityOf(state, serverID, conversationID)
		return Server_picturePerson(server^, conversationID, identity).? or_else false
	}
	return false
}

// Always load pictures here, on or off. Returns whether the choice holds now. It cannot be on for
// a person without a pinned key, whose messages are not shown either.
State_setPicturesLoadHere :: proc(
	state: ^State,
	serverID: int,
	kind: common.ReadMarkerKind,
	conversationID: int,
	load: bool,
) -> bool {
	server, ok := State_serverConfig(state, serverID)
	if !ok {
		return false
	}
	changed, holds: bool
	switch kind {
	case .Room:
		changed = Server_setPictureRoom(server, conversationID, load)
		holds = Server_pictureRoom(server^, conversationID) == load
	case .Direct:
		identity := State_pictureIdentityOf(state, serverID, conversationID)
		changed = Server_setPicturePerson(server, conversationID, identity, load)
		holds = Server_picturePerson(server^, conversationID, identity) == load
	}
	if changed {
		State_saveConfig(state)
	}
	return holds
}

State_setPictureAutoLoad :: proc(state: ^State, load: bool) {
	if Config_pictureAutoLoad(state.config) != load {
		Config_setPictureAutoLoad(&state.config, load)
		State_saveConfig(state)
	}
}

State_setPicturesPlay :: proc(state: ^State, play: bool) {
	if State_picturesPlay(state) != play {
		Config_setPicturesPlay(&state.config, play, state.pictures.motionReduced)
		State_saveConfig(state)
	}
}

// A direct message was opened: one of the user's own that carries their signature shows that they
// have written to the other person. A tombstone shows nothing, whoever made it. One that verified
// and could not be decrypted counts. An unencrypted one is signed for an account ID and not for a
// key, so it does not carry a yes over to another key: only a message sealed to that key does, or
// the user. Never for what the message cache (#85) answered: that opened with the keys kept with
// the message, whatever is pinned now. State_pollPictures saves the config, once for all the
// messages of a history page.
State_pictureNoteOwnMessage :: proc(
	state: ^State,
	serverID: int,
	ownUserID: int,
	message: common.StoredDirectMessage,
	protection: DirectMessageProtection,
) {
	if ownUserID <= 0 || message.senderId != ownUserID || message.deleted {
		return
	}
	#partial switch protection {
	case .Signed, .Encrypted, .Failed:
	case:
		return
	}
	server, ok := State_serverConfig(state, serverID)
	if !ok {
		return
	}
	identity := State_pictureIdentityOf(state, serverID, message.recipientId)
	if Server_picturePerson(server^, message.recipientId, identity) != nil ||
	   (protection == .Signed && Server_picturePersonIndex(server^, message.recipientId) >= 0) {
		return
	}
	if Server_setPicturePerson(server, message.recipientId, identity, true) {
		state.pictures.settingsChanged = true
	}
}
