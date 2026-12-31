package client

import "core:strings"

// The names of the people and the rooms whose encrypted messages are kept on this computer (#86
// package MD6, key store format 14). The rest of the client has them from the server. But a
// computer that was removed from the account cannot sign in any more, and its messages can still be
// read there (kept_messages.odin). They are as the server gave them last, and go with the messages
// (KeyStore_dropUnusedNames).

KeyStoreName :: struct {
	kind: MessageCacheConversationKind, // .Direct for a person
	id:   int, // The room, or the user ID
	name: string, // Owned
}

// Exactly one of room_id and user_id.
KeyStoreFileName :: struct {
	room_id: Maybe(int) `json:"room_id,omitempty"`,
	user_id: Maybe(int) `json:"user_id,omitempty"`,
	name:    string,
}

// Borrowed; "" when it was never heard.
KeyStore_name :: proc(store: KeyStore, kind: MessageCacheConversationKind, id: int) -> string {
	for entry in store.names {
		if entry.kind == kind && entry.id == id {
			return entry.name
		}
	}
	return ""
}

// Returns true when that changed something (the caller saves then).
KeyStore_setName :: proc(
	store: ^KeyStore,
	kind: MessageCacheConversationKind,
	id: int,
	name: string,
) -> bool {
	if id <= 0 || len(name) == 0 {
		return false
	}
	for &entry in store.names {
		if entry.kind == kind && entry.id == id {
			if entry.name == name {
				return false
			}
			delete(entry.name)
			entry.name = strings.clone(name)
			return true
		}
	}
	append(&store.names, KeyStoreName{kind, id, strings.clone(name)})
	return true
}

// Drops the names that no kept messages need any more: of a room without a file, and of a person
// without one. But people write in rooms, and nothing here says who is in which file. So as long as
// there is a room's file, the names of all people stay.
KeyStore_dropUnusedNames :: proc(store: ^KeyStore) {
	hasRoom := false
	for file in store.cacheFiles {
		hasRoom ||= file.kind == .Room
	}
	for index := len(store.names) - 1; index >= 0; index -= 1 {
		entry := store.names[index]
		_, isKept := KeyStore_cacheFile(store, entry.kind, entry.id)
		if !isKept && (entry.kind == .Room || !hasRoom) {
			delete(entry.name)
			ordered_remove(&store.names, index)
		}
	}
}

KeyStore_dropNames :: proc(store: ^KeyStore) {
	for entry in store.names {
		delete(entry.name)
	}
	delete(store.names)
	store.names = nil
}

keyStoreNameFromFile :: proc(store: ^KeyStore, file: KeyStoreFileName) -> bool {
	roomID, isRoom := file.room_id.?
	userID, isUser := file.user_id.?
	kind: MessageCacheConversationKind = .Room if isRoom else .Direct
	id := roomID if isRoom else userID
	return(
		isRoom != isUser &&
		len(KeyStore_name(store^, kind, id)) == 0 &&
		KeyStore_setName(store, kind, id, file.name) \
	)
}

keyStoreNameToFile :: proc(entry: KeyStoreName) -> KeyStoreFileName {
	file := KeyStoreFileName {
		name = strings.clone(entry.name),
	}
	if entry.kind == .Room {
		file.room_id = entry.id
	} else {
		file.user_id = entry.id
	}
	return file
}

// A message of a conversation that is kept here was read: whose it is and where, for the day on
// which no server says it any more.
State_rememberName :: proc(
	state: ^State,
	serverID: int,
	kind: MessageCacheConversationKind,
	id: int,
	name: string,
) {
	isSelf := kind == .Direct && id == State_selfUserID(state, serverID)
	if len(state.messageCacheDir) == 0 || isSelf {
		return
	}
	e2ee, ok := State_e2eeEnsureStore(state, serverID, quiet = true)
	if ok && KeyStore_setName(&e2ee.store, kind, id, name) && e2ee.store.writable {
		e2ee.saveDue = true
	}
}

// The same for one that the server knows now, by the name that it gives them.
State_rememberServerName :: proc(
	state: ^State,
	serverID: int,
	kind: MessageCacheConversationKind,
	id: int,
) {
	switch kind {
	case .Room:
		if room := State_knownRoom(state, serverID, id); room != nil {
			State_rememberName(state, serverID, kind, id, room.name)
		}
	case .Direct:
		if index := State_serverDirectCacheIndex(state^, serverID); index >= 0 {
			cache := &state.serverDirectCaches[index]
			name := ServerDirectCache_peerNickname(cache, id)
			State_rememberName(state, serverID, kind, id, name)
		}
	}
}

// The server's list of rooms or of conversations came. Whoever never opens a conversation again
// has its messages all the same, and some are older than the names here (format 14).
State_rememberKeptNames :: proc(state: ^State, serverID: int) {
	e2ee, ok := State_e2eeEnsureStore(state, serverID, quiet = true)
	if !ok {
		return
	}
	for file in e2ee.store.cacheFiles {
		State_rememberServerName(state, serverID, file.kind, file.id)
	}
}
