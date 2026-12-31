package client

import "core:strings"

// The names of the people and the rooms whose encrypted messages are kept on this computer (#86
// package MD6, key store format 14). The rest of the client has them from the server. But a
// computer that was removed from the account cannot sign in any more, and its messages can still be
// read there (kept_messages.odin). They are as the server gave them last, and go with the messages.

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

KeyStore_dropName :: proc(store: ^KeyStore, kind: MessageCacheConversationKind, id: int) {
	for entry, index in store.names {
		if entry.kind == kind && entry.id == id {
			delete(entry.name)
			ordered_remove(&store.names, index)
			return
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
