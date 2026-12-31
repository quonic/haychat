package client

import "../common"
import "core:crypto"
import "core:crypto/chacha20poly1305"
import "core:crypto/hkdf"
import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"

// The messages in a key backup (#85, docs/plan/2026-12-24-forward-secrecy.md 9): the message
// cache's files, behind the block with the keys (key_backup.odin). They can be large, so they are
// written and read piece by piece, and never are in memory as a whole.
//
// To the end of the file, chunks: 65536 bytes sealed with XChaCha20-Poly1305 and the 16-byte tag;
// only the last one may be shorter.
//
//   key   = HKDF-SHA256(ikm = the file's argon2id key, salt = none,
//                       info = "haychat-key-backup-cache-v1")
//   nonce = the chunk's number (u64, from 0) || 1 for the last chunk, else 0 || 15 zero bytes
//   AAD   = the file's 68-byte header
//
// So a chunk opens only in this file, only in its place, and a file that was cut has no last
// chunk. A chunk that does not open costs what is in it: every chunk is a row of pieces that need
// no other one, and zeros after the last piece.
//
//   Piece, 148 bytes and its data
//     0   104  what the cache file's header says in the clear (message_cache_format.odin)
//     104 32   the cache file's key
//     136 8    where in the cache file the data belongs (i64)
//     144 4    length of the data (u32), at least 1
//     148 n    a part of the cache file, as it is, from behind its header on
//
// The pieces of a cache file follow each other, and every conversation is there once. A cache
// file's records are sealed already; what is secret here is its key, which on the computer only
// storage.key opens. That key stays there (key_backup.odin).

KEY_BACKUP_CHUNK_SIZE :: 64 * 1024
KEY_BACKUP_SEALED_CHUNK_SIZE :: KEY_BACKUP_CHUNK_SIZE + KEY_BACKUP_TAG_SIZE
KEY_BACKUP_PIECE_HEADER_SIZE :: MESSAGE_CACHE_HEADER_FIELDS_SIZE + 32 + 8 + 4
@(private = "file")
KEY_BACKUP_MESSAGES_INFO :: "haychat-key-backup-cache-v1"

KeyBackupMessagesKey :: distinct [32]u8

// Where an opened backup's messages are, and what opens them.
KeyBackupMessages :: struct {
	present: bool,
	path:    string, // The backup file; owned
	key:     KeyBackupMessagesKey,
	header:  KeyBackupHeaderBytes,
	offset:  i64,
	end:     i64,
	// Of keyBackupCheckMessages.
	summary: KeyBackupMessagesSummary,
}

KeyBackupMessagesSummary :: struct {
	conversations: int,
	bytes:         i64,
	// Chunks that did not open or made no sense.
	damaged:       int,
	// The end of the file is missing.
	isCut:         bool,
}

keyBackupMessagesAreWhole :: proc(summary: KeyBackupMessagesSummary) -> bool {
	return summary.damaged == 0 && !summary.isCut
}

// Whether less of the messages can be read than when before was found. The file is read twice, for
// the user's confirmation and for the restore, and may have been cut or replaced in between.
keyBackupMessagesAreFewer :: proc(now, before: KeyBackupMessagesSummary) -> bool {
	return(
		now.conversations < before.conversations ||
		now.bytes < before.bytes ||
		now.damaged > before.damaged ||
		(now.isCut && !before.isCut) \
	)
}

// Goes on without the messages. What the key stores say of their files goes when they are
// installed (keyBackupSettleCacheFiles).
KeyBackupMessages_drop :: proc(messages: ^KeyBackupMessages) {
	delete(messages.path)
	crypto.zero_explicit(messages, size_of(messages^))
}

keyBackupMessagesKey :: proc(fileKey: [KEY_BACKUP_KEY_SIZE]u8) -> (key: KeyBackupMessagesKey) {
	fileKey := fileKey
	defer crypto.zero_explicit(&fileKey, size_of(fileKey))
	info := KEY_BACKUP_MESSAGES_INFO
	hkdf.extract_and_expand(.SHA256, nil, fileKey[:], transmute([]u8)info, key[:])
	return
}

// How far a job is (key_backup_state.odin), and whether it was stopped. The job and the UI thread
// both use it: atomic. Everything here takes nil for a job that nobody watches.
KeyBackupProgress :: struct {
	cancelled: bool,
	done:      i64,
	total:     i64, // 0 while it is not known
}

keyBackupIsCancelled :: proc(progress: ^KeyBackupProgress) -> bool {
	return progress != nil && sync.atomic_load(&progress.cancelled)
}

// The next part of a job begins, with total to do.
keyBackupProgressBegin :: proc(progress: ^KeyBackupProgress, total: i64) {
	if progress != nil {
		sync.atomic_store(&progress.total, 0)
		sync.atomic_store(&progress.done, 0)
		sync.atomic_store(&progress.total, total)
	}
}

keyBackupProgressAdd :: proc(progress: ^KeyBackupProgress, count: i64) {
	if progress != nil {
		sync.atomic_add(&progress.done, count)
	}
}

@(private = "file")
keyBackupChunkNonce :: proc(number: u64, isLast: bool) -> (nonce: [KEY_BACKUP_NONCE_SIZE]u8) {
	endian.unchecked_put_u64le(nonce[:], number)
	nonce[8] = 1 if isLast else 0
	return
}

// A part of a cache file.
KeyBackupPiece :: struct {
	file:    MessageCacheHeader,
	fileKey: MessageCacheFileKey,
	offset:  i64,
	data:    []u8, // Borrowed
}

// ── Writing ──────────────────────────────────────────────────────

KeyBackupMessageWriter :: struct {
	target: ^AtomicFile,
	key:    KeyBackupMessagesKey,
	header: KeyBackupHeaderBytes,
	number: u64,
	used:   int,
	chunk:  [KEY_BACKUP_CHUNK_SIZE]u8,
	sealed: [KEY_BACKUP_SEALED_CHUNK_SIZE]u8,
}

// Large: the caller allocates it, and frees it with KeyBackupMessageWriter_free.
KeyBackupMessageWriter_make :: proc(
	target: ^AtomicFile,
	key: KeyBackupMessagesKey,
	header: KeyBackupHeaderBytes,
) -> ^KeyBackupMessageWriter {
	writer := new(KeyBackupMessageWriter)
	writer.target = target
	writer.key = key
	writer.header = header
	return writer
}

KeyBackupMessageWriter_free :: proc(writer: ^KeyBackupMessageWriter) {
	crypto.zero_explicit(writer, size_of(KeyBackupMessageWriter))
	free(writer)
}

// Adds a part of a cache file, in as many pieces as it takes.
KeyBackupMessageWriter_add :: proc(
	writer: ^KeyBackupMessageWriter,
	piece: KeyBackupPiece,
) -> os.Error {
	piece := piece
	defer crypto.zero_explicit(&piece.fileKey, size_of(piece.fileKey))
	for len(piece.data) > 0 {
		room := KEY_BACKUP_CHUNK_SIZE - writer.used - KEY_BACKUP_PIECE_HEADER_SIZE
		if room <= 0 {
			KeyBackupMessageWriter_seal(writer, false) or_return
			continue
		}
		count := min(len(piece.data), room)
		out := writer.chunk[writer.used:][:KEY_BACKUP_PIECE_HEADER_SIZE + count]
		messageCacheWriteHeaderFields(piece.file, out)
		copy(out[MESSAGE_CACHE_HEADER_FIELDS_SIZE:], piece.fileKey[:])
		endian.unchecked_put_u64le(out[136:], u64(piece.offset))
		endian.unchecked_put_u32le(out[144:], u32(count))
		copy(out[KEY_BACKUP_PIECE_HEADER_SIZE:], piece.data[:count])
		writer.used += len(out)
		piece.data = piece.data[count:]
		piece.offset += i64(count)
	}
	return nil
}

// Writes the last chunk. There always is one, or an empty stream would look like one that was cut.
KeyBackupMessageWriter_finish :: proc(writer: ^KeyBackupMessageWriter) -> os.Error {
	return KeyBackupMessageWriter_seal(writer, true)
}

@(private = "file")
KeyBackupMessageWriter_seal :: proc(writer: ^KeyBackupMessageWriter, isLast: bool) -> os.Error {
	size := writer.used if isLast else KEY_BACKUP_CHUNK_SIZE
	nonce := keyBackupChunkNonce(writer.number, isLast)
	ctx: chacha20poly1305.Context
	chacha20poly1305.init_xchacha(&ctx, writer.key[:])
	defer chacha20poly1305.reset(&ctx)
	chacha20poly1305.seal(
		&ctx,
		writer.sealed[:size],
		writer.sealed[size:][:KEY_BACKUP_TAG_SIZE],
		nonce[:],
		writer.header[:],
		writer.chunk[:size],
	)
	// What follows a chunk's last piece is zeros, and every chunk has its own number.
	crypto.zero_explicit(&writer.chunk, size_of(writer.chunk))
	writer.number += 1
	writer.used = 0
	return AtomicFile_write(writer.target, writer.sealed[:size + KEY_BACKUP_TAG_SIZE])
}

// ── Reading ──────────────────────────────────────────────────────

@(private = "file")
KeyBackupMessageReader :: struct {
	summary:   KeyBackupMessagesSummary,
	seen:      map[MessageCacheKey]bool,
	// The cache file the last piece belonged to, and where its next piece begins.
	file:      MessageCacheHeader,
	fileKey:   MessageCacheFileKey,
	next:      i64,
	sealed:    [KEY_BACKUP_SEALED_CHUNK_SIZE]u8,
	plaintext: [KEY_BACKUP_CHUNK_SIZE]u8,
}

// Reads messages from the backup file and calls visit for every piece. A piece whose offset is
// behind the end of the one before says that something in between is damaged. Everything that can
// be opened is visited, whatever happened to the rest; summary says whether it was all.
keyBackupReadMessages :: proc(
	messages: ^KeyBackupMessages,
	progress: ^KeyBackupProgress,
	data: rawptr,
	visit: proc(data: rawptr, piece: KeyBackupPiece) -> KeyBackupError,
) -> (
	summary: KeyBackupMessagesSummary,
	err: KeyBackupError,
) {
	file, openErr := os.open(messages.path)
	if openErr != nil {
		return {}, .ReadFailed
	}
	defer os.close(file)
	reader := new(KeyBackupMessageReader)
	defer {
		delete(reader.seen)
		crypto.zero_explicit(reader, size_of(KeyBackupMessageReader))
		free(reader)
	}
	if messages.offset == messages.end {
		return {isCut = true}, .None
	}
	keyBackupProgressBegin(progress, messages.end - messages.offset)
	number: u64
	for offset := messages.offset; offset < messages.end; number += 1 {
		if keyBackupIsCancelled(progress) {
			return reader.summary, .Cancelled
		}
		count := int(min(messages.end - offset, KEY_BACKUP_SEALED_CHUNK_SIZE))
		sealed := reader.sealed[:count]
		read, _ := os.read_full_at(file, sealed, offset)
		offset += i64(count)
		keyBackupProgressAdd(progress, i64(count))
		isLast := offset == messages.end
		if read != count || count < KEY_BACKUP_TAG_SIZE {
			reader.summary.damaged += 1
			continue
		}
		plaintext := reader.plaintext[:count - KEY_BACKUP_TAG_SIZE]
		if !keyBackupOpenChunk(messages, number, isLast, sealed, plaintext) {
			if !isLast || !keyBackupOpenChunk(messages, number, false, sealed, plaintext) {
				reader.summary.damaged += 1
				continue
			}
			reader.summary.isCut = true
		}
		isSound := keyBackupReadPieces(reader, plaintext, data, visit) or_return
		if !isSound {
			reader.summary.damaged += 1
		}
	}
	return reader.summary, .None
}

@(private = "file")
keyBackupOpenChunk :: proc(
	messages: ^KeyBackupMessages,
	number: u64,
	isLast: bool,
	sealed: []u8,
	plaintext: []u8,
) -> bool {
	nonce := keyBackupChunkNonce(number, isLast)
	ctx: chacha20poly1305.Context
	chacha20poly1305.init_xchacha(&ctx, messages.key[:])
	defer chacha20poly1305.reset(&ctx)
	return chacha20poly1305.open(
		&ctx,
		plaintext,
		nonce[:],
		messages.header[:],
		sealed[:len(plaintext)],
		sealed[len(plaintext):],
	)
}

// Visits a chunk's pieces, up to the first that makes no sense (false). The AEAD only says that
// somebody who knew the passphrase wrote it: names of files are made from this.
@(private = "file")
keyBackupReadPieces :: proc(
	reader: ^KeyBackupMessageReader,
	chunk: []u8,
	data: rawptr,
	visit: proc(data: rawptr, piece: KeyBackupPiece) -> KeyBackupError,
) -> (
	ok: bool,
	err: KeyBackupError,
) {
	rest := chunk
	for len(rest) > KEY_BACKUP_PIECE_HEADER_SIZE && rest[0] != 0 {
		file, problem := messageCacheReadHeaderFields(rest)
		piece := KeyBackupPiece {
			file   = file,
			offset = i64(endian.unchecked_get_u64le(rest[136:])),
		}
		defer crypto.zero_explicit(&piece.fileKey, size_of(piece.fileKey))
		copy(piece.fileKey[:], rest[MESSAGE_CACHE_HEADER_FIELDS_SIZE:])
		length := int(endian.unchecked_get_u32le(rest[144:]))
		rest = rest[KEY_BACKUP_PIECE_HEADER_SIZE:]
		if problem != .None ||
		   !keyBackupConversationIsValid(file) ||
		   length == 0 ||
		   length > len(rest) {
			return false, .None
		}
		piece.data, rest = rest[:length], rest[length:]
		if !KeyBackupMessageReader_accept(reader, piece) {
			return false, .None
		}
		visit(data, piece) or_return
	}
	return true, .None
}

// Whether a cache file's name can be made of it, and be read again (messageCacheParseFileName).
@(private = "file")
keyBackupConversationIsValid :: proc(file: MessageCacheHeader) -> bool {
	ID_MAX :: 999_999_999_999_999_999
	return(
		(file.conversation == .Room || file.conversation == .Direct) &&
		file.accountUserID > 0 &&
		file.conversationID > 0 &&
		file.conversationID <= ID_MAX \
	)
}

// Whether piece goes on where the one before ended, or begins the next conversation. A gap is no
// larger than what the damaged chunks may have held, so nobody gets a file of terabytes.
@(private = "file")
KeyBackupMessageReader_accept :: proc(
	reader: ^KeyBackupMessageReader,
	piece: KeyBackupPiece,
) -> bool {
	if piece.file != reader.file || piece.fileKey != reader.fileKey {
		key := messageCacheKeyOf(piece.file)
		if reader.seen[key] {
			return false
		}
		reader.seen[key] = true
		reader.file = piece.file
		reader.fileKey = piece.fileKey
		reader.next = MESSAGE_CACHE_HEADER_SIZE
		reader.summary.conversations += 1
		reader.summary.bytes += MESSAGE_CACHE_HEADER_SIZE
	}
	gap := piece.offset - reader.next
	if gap < 0 || gap > i64(reader.summary.damaged) * KEY_BACKUP_CHUNK_SIZE {
		return false
	}
	reader.next = piece.offset + i64(len(piece.data))
	reader.summary.bytes += i64(len(piece.data))
	return true
}

messageCacheKeyOf :: proc(file: MessageCacheHeader) -> MessageCacheKey {
	return {file.serverKey, file.conversation, file.conversationID}
}

// Reads all of the messages once, so that the user hears before anything is changed how much there
// is, and whether something is damaged.
keyBackupCheckMessages :: proc(
	messages: ^KeyBackupMessages,
	progress: ^KeyBackupProgress,
) -> KeyBackupError {
	nothing :: proc(data: rawptr, piece: KeyBackupPiece) -> KeyBackupError {
		return .None
	}
	summary, err := keyBackupReadMessages(messages, progress, nil, nothing)
	messages.summary = summary
	return err
}

// ── From the message cache ───────────────────────────────────────

// The messages to write into a backup, and what became of it.
KeyBackupMessageExport :: struct {
	worker:        ^MessageCacheWorker, // The profile's: it owns the files
	conversations: int,
	bytes:         i64,
	// Files that are not in the backup: a newer client's, or they did not open.
	skipped:       int,
	beforeRead:    proc(path: string), // Tests: before a part of a cache file is read
}

KeyBackupCacheFile :: struct {
	path:        string,
	fingerprint: string,
	kind:        MessageCacheConversationKind,
	id:          int,
	size:        i64,
}

// The cache's conversation files, temp-allocated. The copies of damaged ones are not among them.
keyBackupListCacheFiles :: proc(directory: string) -> []KeyBackupCacheFile {
	files := make([dynamic]KeyBackupCacheFile, context.temp_allocator)
	servers, _ := os.read_all_directory_by_path(directory, context.temp_allocator)
	for server in servers {
		if server.type != .Directory || !keyStoreFingerprintIsValid(server.name) {
			continue
		}
		path := messageCacheJoinPath(directory, server.name, context.temp_allocator)
		entries, _ := os.read_all_directory_by_path(path, context.temp_allocator)
		for entry in entries {
			kind, id, isCopy, ok := messageCacheParseFileName(entry.name)
			if ok && !isCopy {
				file := messageCacheJoinPath(path, entry.name, context.temp_allocator)
				append(&files, KeyBackupCacheFile{file, server.name, kind, id, entry.size})
			}
		}
	}
	return files[:]
}

// Whether there is anything for a backup.
keyBackupHasCacheFiles :: proc(directory: string) -> bool {
	return len(keyBackupListCacheFiles(directory)) > 0
}

// Copies every conversation the cache has into the backup, as it is on the disk by now. Runs on
// the job's thread; the worker waits while one file is copied (MessageCacheWorker.filesMutex).
keyBackupWriteMessages :: proc(
	export: ^KeyBackupMessageExport,
	target: ^AtomicFile,
	key: KeyBackupMessagesKey,
	header: KeyBackupHeaderBytes,
	progress: ^KeyBackupProgress,
) -> KeyBackupError {
	storageKey, hasKey := MessageCacheWorker_storageKey(export.worker)
	defer crypto.zero_explicit(&storageKey, size_of(storageKey))
	writer := KeyBackupMessageWriter_make(target, key, header)
	defer KeyBackupMessageWriter_free(writer)
	buffer := make([]u8, KEY_BACKUP_CHUNK_SIZE)
	defer delete(buffer)
	files := keyBackupListCacheFiles(export.worker.directory)
	total: i64
	for file in files {
		total += file.size
	}
	keyBackupProgressBegin(progress, total)
	for file in files {
		sync.guard(&export.worker.filesMutex)
		copied: i64
		if hasKey {
			copied = keyBackupCopyFile(
				writer,
				file,
				storageKey,
				buffer,
				export.beforeRead,
				progress,
			) or_return
		}
		if copied == 0 {
			export.skipped += 1
		} else {
			export.conversations += 1
			export.bytes += copied
		}
	}
	return keyBackupWriteError(KeyBackupMessageWriter_finish(writer))
}

keyBackupWriteError :: proc(err: os.Error) -> KeyBackupError {
	if err == nil {
		return .None
	}
	fmt.println("[Error] Failed to write the key backup:", err)
	if fileErrorIsBlocked(err) {
		return .FileBlocked
	}
	return .DiskFull if fileErrorIsDiskFull(err) else .WriteFailed
}

// Copies one cache file; 0 when it is none this client can open.
@(private = "file")
keyBackupCopyFile :: proc(
	writer: ^KeyBackupMessageWriter,
	file: KeyBackupCacheFile,
	storageKey: StorageKey,
	buffer: []u8,
	beforeRead: proc(path: string),
	progress: ^KeyBackupProgress,
) -> (
	copied: i64,
	err: KeyBackupError,
) {
	handle, openErr := os.open(file.path)
	if openErr == .Not_Exist {
		return 0, .None // Deleted since it was listed
	}
	if openErr != nil {
		fmt.println("[Warning] A message cache file could not be opened:", openErr)
		return 0, .None
	}
	defer os.close(handle)
	header: [MESSAGE_CACHE_HEADER_SIZE]u8
	headerLength, _ := os.read_full_at(handle, header[:], 0)
	fields, fileKey, problem := messageCacheDecodeHeader(header[:headerLength], storageKey)
	defer crypto.zero_explicit(&fileKey, size_of(fileKey))
	if problem != .None ||
	   fields.conversation != file.kind ||
	   fields.conversationID != file.id ||
	   !serverFingerprintMatches(fields.serverKey, file.fingerprint) {
		// Not which: its path says with whom, and on which server.
		fmt.println("[Warning] A message cache file is not in the backup:", problem)
		return 0, .None
	}
	piece := KeyBackupPiece {
		file    = fields,
		fileKey = fileKey,
		offset  = MESSAGE_CACHE_HEADER_SIZE,
	}
	defer crypto.zero_explicit(&piece.fileKey, size_of(piece.fileKey))
	size, sizeErr := os.file_size(handle)
	for piece.offset < size {
		if keyBackupIsCancelled(progress) {
			return 0, .Cancelled
		}
		piece.data = buffer[:min(i64(len(buffer)), size - piece.offset)]
		if beforeRead != nil {
			beforeRead(file.path)
		}
		count, readErr := os.read_full_at(handle, piece.data, piece.offset)
		if count != len(piece.data) {
			// Not left out in silence: this backup may be made because the disk is going.
			fmt.println("[Error] A message cache file could not be read:", readErr)
			return 0, .ReadFailed
		}
		keyBackupWriteError(KeyBackupMessageWriter_add(writer, piece)) or_return
		piece.offset += i64(count)
		keyBackupProgressAdd(progress, i64(count))
	}
	if sizeErr != nil {
		return 0, .ReadFailed
	}
	return piece.offset, .None
}

// ── Into a cache directory ───────────────────────────────────────

@(private = "file")
KeyBackupStaging :: struct {
	directory:  string,
	storageKey: StorageKey,
	file:       MessageCacheHeader,
	handle:     ^os.File,
	servers:    map[string]bool, // The directories that were made; the names are owned
}

// Writes the messages as cache files into directory, which this makes, under storageKey: the same
// files, with the same keys, and nothing of them checked yet but that they are the backup's. On an
// error the caller deletes directory.
keyBackupStageMessages :: proc(
	messages: ^KeyBackupMessages,
	directory: string,
	storageKey: StorageKey,
	progress: ^KeyBackupProgress,
) -> (
	summary: KeyBackupMessagesSummary,
	err: KeyBackupError,
) {
	staging := KeyBackupStaging {
		directory  = directory,
		storageKey = storageKey,
	}
	defer {
		crypto.zero_explicit(&staging.storageKey, size_of(staging.storageKey))
		if staging.handle != nil {
			os.close(staging.handle)
		}
		for path in staging.servers {
			delete(path)
		}
		delete(staging.servers)
	}
	keyBackupStagingError(makeNewDirectory(directory)) or_return
	summary = keyBackupReadMessages(messages, progress, &staging, keyBackupStagePiece) or_return
	keyBackupStagingError(keyBackupStagingClose(&staging)) or_return
	for path in staging.servers {
		keyBackupStagingError(syncDirectory(path)) or_return
	}
	keyBackupStagingError(syncDirectory(directory)) or_return
	return
}

keyBackupStagingError :: proc(err: os.Error) -> KeyBackupError {
	if err == nil {
		return .None
	}
	fmt.println("[Error] Failed to write the backup's messages:", err)
	return .DiskFull if fileErrorIsDiskFull(err) else .ProfileWriteFailed
}

@(private = "file")
keyBackupStagePiece :: proc(data: rawptr, piece: KeyBackupPiece) -> KeyBackupError {
	staging := (^KeyBackupStaging)(data)
	if staging.handle == nil || staging.file != piece.file {
		keyBackupStagingError(keyBackupStagingClose(staging)) or_return
		keyBackupStagingError(keyBackupStagingOpen(staging, piece)) or_return
	}
	_, err := os.write_at(staging.handle, piece.data, piece.offset)
	return keyBackupStagingError(err)
}

@(private = "file")
keyBackupStagingClose :: proc(staging: ^KeyBackupStaging) -> os.Error {
	if staging.handle == nil {
		return nil
	}
	err := os.sync(staging.handle)
	os.close(staging.handle)
	staging.handle = nil
	return err
}

@(private = "file")
keyBackupStagingOpen :: proc(staging: ^KeyBackupStaging, piece: KeyBackupPiece) -> os.Error {
	fingerprint := common.fingerprintToHex(
		common.fingerprintIdentityPublicKey(piece.file.serverKey),
	)
	defer delete(fingerprint)
	server := messageCacheJoinPath(staging.directory, fingerprint)
	if server in staging.servers {
		delete(server)
	} else {
		staging.servers[server] = true
		os.make_directory(server, os.perm(0o700)) or_return
	}
	name := messageCacheFileName(piece.file.conversation, piece.file.conversationID)
	defer delete(name)
	path := strings.join(
		{staging.directory, fingerprint, name},
		"\\" when ODIN_OS == .Windows else "/",
	)
	defer delete(path)
	nonce: MessageCacheNonce
	if !common.generateRandomBytes(nonce[:]) {
		return .Unsupported
	}
	header := messageCacheEncodeHeader(piece.file, staging.storageKey, piece.fileKey, nonce)
	staging.handle = createNewFile(path) or_return
	staging.file = piece.file
	_, err := os.write_at(staging.handle, header[:], 0)
	return err
}
