package client

import "../common"
import "core:fmt"
import "core:slice"
import "core:strings"

// Key stores that could not be written (#460): on Windows another program has the file open, and
// anywhere the disk can be full. What the file was to say is kept here, and for this client it
// counts as if the file said it:
//
// - It is written again after a pause, without anything changing, until that works, and once more
//   when the client ends (State_writeUnsavedKeyStoresLast).
// - Who reads a key store asks here before the file (State_loadKeyStore, State_collectKeyBackup).
//   So a server whose name or address changes goes on from it, and so does one that was removed
//   and is added again.
// - A newer write of the same file takes its place, whichever server's entry it is from: it is
//   never written over something newer.
// - It goes with the profile (State_replaceProfile), so nothing is written after "Delete
//   everything…" or into a restored one.
//
// Only the UI thread has State.unsavedKeyStores. The message cache's worker, which writes the files
// when there is a cache, never tries again by itself: when State_waitForKeyStores comes back, the
// worker has nothing left to write, and what failed is here.

// The pause after a failure, doubled each time in a row. Every try writes the whole file.
KEY_STORE_RETRY_MIN_MS :: 5_000
KEY_STORE_RETRY_MAX_MS :: 60_000

KEY_STORE_NOT_SAVED_TEXT :: "Could not save encryption pins: "

// The log has the first failure of a file and that it is over, and not every try in between.
KeyStoreWrite_options :: proc(write: KeyStoreWrite) -> FileWriteOptions {
	return write.failures > 0 ? {.Quiet} : {}
}

KeyStoreWrite_logRecovered :: proc(write: KeyStoreWrite) {
	fmt.printfln("[Info] A key store is saved. Failed tries before: %d", write.failures)
}

// Hands what a key store's file is to say to the message cache's worker, or writes it here when
// there is none. Takes write.
State_writeKeyStore :: proc(state: ^State, write: KeyStoreWrite) {
	write := write
	State_takeFailedKeyStores(state)
	if index := keyStoreWriteIndex(state.unsavedKeyStores[:], write.path); index >= 0 {
		write.failures = max(write.failures, state.unsavedKeyStores[index].failures)
		State_forgetUnsavedKeyStore(state, write.path)
	}
	if worker := State_messageCacheWorker(state); worker != nil {
		MessageCacheWorker_saveKeyStore(
			worker,
			write.path,
			write.data,
			write.serverKey,
			write.signInNumber,
			write.failures,
		)
		delete(write.path)
		return
	}
	// A sign-in is confirmed only once it would survive a power cut too.
	options := KeyStoreWrite_options(write)
	if write.signInNumber > 0 {
		options += {.Flush}
	}
	if ok, reason := keyStoreWriteFile(write.path, write.data, options); !ok {
		if write.failures == 0 {
			State_keyStoreNotSaved(state, reason)
		}
		write.failures += 1
		State_keepUnsavedKeyStore(state, write)
		return
	}
	defer KeyStoreWrite_deinit(&write)
	if write.failures > 0 {
		KeyStoreWrite_logRecovered(write)
		State_keyStoreRecovered(state)
	}
	State_e2eeSignInStored(state, write.serverKey, write.signInNumber)
}

// Writes store on this thread, for who has to know whether it is on the disk. After
// State_waitForKeyStores, or the worker could still write something older over it.
State_writeKeyStoreNow :: proc(
	state: ^State,
	store: ^KeyStore,
	options: FileWriteOptions,
) -> (
	ok: bool,
	reason: string,
) {
	ok, reason = KeyStore_save(store, options)
	if index := keyStoreWriteIndex(state.unsavedKeyStores[:], store.path); ok && index >= 0 {
		KeyStoreWrite_logRecovered(state.unsavedKeyStores[index])
		State_forgetUnsavedKeyStore(state, store.path)
		State_keyStoreRecovered(state)
	}
	return
}

// Whether every key store that was handed over is on the disk, and none failed that the UI thread
// has not heard of yet.
State_keyStoresAreSaved :: proc(state: ^State) -> bool {
	worker := state.messageCache.worker
	return(
		len(state.unsavedKeyStores) == 0 &&
		(worker == nil || MessageCacheWorker_keyStoresAreWritten(worker)) \
	)
}

// The first time a file could not be written. The tries after that say nothing.
State_keyStoreNotSaved :: proc(state: ^State, reason: string) {
	message := fmt.tprintf("%s%s. HayChat keeps trying.", KEY_STORE_NOT_SAVED_TEXT, reason)
	State_setChatStatus(state, message)
}

// One that had failed is on the disk. The line that said so goes once that holds for all. Nothing
// takes its place: the line is for what went wrong, and is drawn like that.
State_keyStoreRecovered :: proc(state: ^State) {
	State_takeFailedKeyStores(state)
	if len(state.unsavedKeyStores) == 0 &&
	   strings.has_prefix(state.chat_status_message, KEY_STORE_NOT_SAVED_TEXT) {
		State_clearChatStatus(state)
	}
}

// Takes what the message cache's worker could not write.
State_takeFailedKeyStores :: proc(state: ^State) {
	if state.messageCache.worker == nil {
		return
	}
	failed := make([dynamic]KeyStoreWrite, context.temp_allocator)
	MessageCacheWorker_takeFailedKeyStores(state.messageCache.worker, &failed)
	for write in failed {
		State_keepUnsavedKeyStore(state, write)
	}
}

// Takes write, whose failures say how long to wait.
@(private = "file")
State_keepUnsavedKeyStore :: proc(state: ^State, write: KeyStoreWrite) {
	write := write
	pause := i64(KEY_STORE_RETRY_MIN_MS) << uint(clamp(write.failures - 1, 0, 8))
	write.tryAtMS = State_e2eeNowMS(state) + min(pause, KEY_STORE_RETRY_MAX_MS)
	State_forgetUnsavedKeyStore(state, write.path)
	append(&state.unsavedKeyStores, write)
}

@(private = "file")
State_forgetUnsavedKeyStore :: proc(state: ^State, path: string) {
	if index := keyStoreWriteIndex(state.unsavedKeyStores[:], path); index >= 0 {
		KeyStoreWrite_deinit(&state.unsavedKeyStores[index])
		ordered_remove(&state.unsavedKeyStores, index)
	}
}

// Drops all of them unwritten.
State_forgetUnsavedKeyStores :: proc(state: ^State) {
	for &write in state.unsavedKeyStores {
		KeyStoreWrite_deinit(&write)
	}
	delete(state.unsavedKeyStores)
	state.unsavedKeyStores = nil
}

// Periodic work (State_e2eeTick): those whose pause is over are written again.
State_unsavedKeyStoresTick :: proc(state: ^State) {
	State_takeFailedKeyStores(state)
	nowMS := State_e2eeNowMS(state)
	for index := 0; index < len(state.unsavedKeyStores); {
		if nowMS < state.unsavedKeyStores[index].tryAtMS {
			index += 1
			continue
		}
		write := state.unsavedKeyStores[index]
		ordered_remove(&state.unsavedKeyStores, index)
		// One that fails at once goes to the end, with a new pause.
		State_writeKeyStore(state, write)
	}
}

// Writes them on this thread, for a restore that the user has just started, which is to read them
// from their files. False at the first one that lacks something and cannot be written. After
// State_waitForKeyStores.
State_writeUnsavedKeyStores :: proc(state: ^State) -> bool {
	for len(state.unsavedKeyStores) > 0 {
		write := state.unsavedKeyStores[0]
		onDisk, _, _ := startFileRead(write.path, waits = false)
		isThere := slice.equal(onDisk, write.data)
		wipeBytes(onDisk)
		delete(onDisk)
		if !isThere {
			ok, reason := keyStoreWriteFile(write.path, write.data, {.Flush, .Patient})
			if !ok {
				fmt.println("[Warning] A key store is not saved:", reason, write.path)
				return false
			}
			State_e2eeSignInStored(state, write.serverKey, write.signInNumber)
		}
		State_forgetUnsavedKeyStore(state, write.path)
	}
	State_keyStoreRecovered(state)
	return true
}

// The client ends: the last try for each, and then they are gone. It waits for a held file as long
// as a restore does, but only for the first one.
State_writeUnsavedKeyStoresLast :: proc(state: ^State) {
	options := FileWriteOptions{.Flush, .Patient}
	for write in state.unsavedKeyStores {
		if ok, _ := keyStoreWriteFile(write.path, write.data, options); !ok {
			options = {.Flush}
			fmt.println("[Warning] What was new in this key store is lost:", write.path)
		}
	}
	State_forgetUnsavedKeyStores(state)
}

// keyStoreLoad for the client, from what could not be written to the file when there is something:
// then the file is older, and it does not matter whether it can be read.
State_loadKeyStore :: proc(
	state: ^State,
	path: string,
	serverKey: common.IdentityPublicKeyBytes,
) -> (
	store: KeyStore,
	ok: bool,
) {
	State_waitForKeyStores(state)
	index := keyStoreWriteIndex(state.unsavedKeyStores[:], path)
	if index < 0 || state.unsavedKeyStores[index].serverKey != serverKey {
		return keyStoreLoad(path, serverKey)
	}
	store = keyStoreParse(state.unsavedKeyStores[index].data, serverKey)
	store.path = path
	return store, true
}
