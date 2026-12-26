package common

import "core:crypto/chacha20poly1305"
import "core:crypto/mlkem"
import "core:encoding/cbor"
import "core:fmt"
import "core:strings"
import "core:testing"

// Message reports (protocol 48, #267): what a disclosed message key opens and what it does not,
// and every way a report can fail its handler's check.

// checkMessageReport by somebody who knows of no device list of the sender's.
@(private = "file")
reportCheckWithKey :: proc(
	entry: MessageReportEntry,
	serverKey, senderKey: IdentityPublicKeyBytes,
) -> MessageReportFinding {
	known := KnownDeviceLists_init(senderKey)
	defer KnownDeviceLists_deinit(&known)
	return checkMessageReport(entry, serverKey, &known)
}

@(private = "file")
REPORT_ROOM_ID :: 42
@(private = "file")
REPORT_SENDER_ID :: 7
@(private = "file")
REPORT_READER_ID :: 9

// Version 1 and 2 direct messages were stored before protocols 40 and 49 and stay reportable.
@(private = "file")
REPORT_ENVELOPE_VERSIONS := [3]u8 {
	SEALED_ENVELOPE_VERSION,
	SEALED_ENVELOPE_V2_VERSION,
	SEALED_ENVELOPE_V3_VERSION,
}

@(private = "file")
ReportUser :: struct {
	id:            int,
	privateKey:    IdentityPrivateKeyBytes,
	publicKey:     IdentityPublicKeyBytes,
	keys:          EncryptionKeyPair,
	decapsulation: mlkem.Decapsulation_Key,
	encapsulation: mlkem.Encapsulation_Key,
}

@(private = "file")
reportUser :: proc(name: string, id: int) -> ^ReportUser {
	seedOf :: proc(name, use: string) -> [32]u8 {
		label := fmt.tprintf("haychat-report-test-%s-%s", name, use)
		return hashBytes(transmute([]u8)label)
	}
	user := new(ReportUser, context.temp_allocator)
	user.id = id
	user.privateKey = IdentityPrivateKeyBytes(seedOf(name, "identity"))
	publicKey, ok := identityPublicKeyFromPrivateKey(user.privateKey)
	assert(ok, "expected a test identity key")
	user.publicKey = publicKey
	user.keys = encryptionKeyPairFromPrivateKey(
		EncryptionPrivateKeyBytes(seedOf(name, "encryption")),
	)
	seed: KEMSeedBytes
	first := seedOf(name, "kem-d")
	second := seedOf(name, "kem-z")
	copy(seed[:32], first[:])
	copy(seed[32:], second[:])
	_, kemOK := kemKeyPairFromSeed(seed, &user.decapsulation)
	assert(kemOK, "expected a test ML-KEM key")
	mlkem.encapsulation_key_set_decaps(&user.encapsulation, &user.decapsulation)
	return user
}

@(private = "file")
reportMessageID :: proc(value: u8) -> ClientMessageID {
	id: ClientMessageID
	id[0] = value
	id[15] = 1
	return id
}

@(private = "file")
reportServerKey :: proc() -> IdentityPublicKeyBytes {
	return reportUser("server", 1).publicKey
}

// alice's direct message to bob, content under id (an edit of original when that is set), in the
// envelope version asked for. Returns it in dst.
@(private = "file")
reportSealDirect :: proc(
	dst: []u8,
	content: string,
	id: ClientMessageID,
	version := SEALED_ENVELOPE_V3_VERSION,
	original: Maybe(ClientMessageID) = nil,
) -> []u8 {
	alice := reportUser("alice", REPORT_SENDER_ID)
	bob := reportUser("bob", REPORT_READER_ID)
	fields := reportDirectFields(id)
	if version == SEALED_ENVELOPE_V3_VERSION {
		n, err := sealDirectMessage(
			fields,
			content,
			{
				{fields.senderUserID, alice.keys.publicKey, &alice.encapsulation},
				{fields.recipientUserID, bob.keys.publicKey, &bob.encapsulation},
			},
			alice.privateKey,
			dst,
			replaces = original,
		)
		assert(err == .None, fmt.tprintf("expected the message to seal, got %v", err))
		return dst[:n]
	}
	plaintext: [DIRECT_MESSAGE_PLAINTEXT_MAX_SIZE]u8
	length, ok := encodeSealedMessagePlaintext(content, nil, plaintext[:], original)
	assert(ok, "expected the plaintext to encode")
	aad := makeDirectMessageAAD(fields)
	recipients := [2]EnvelopeRecipient {
		{alice.id, alice.keys.publicKey, &alice.encapsulation},
		{bob.id, bob.keys.publicKey, &bob.encapsulation},
	}
	seal := sealEnvelopeV2
	if version == SEALED_ENVELOPE_VERSION {
		seal = sealEnvelope
	}
	n, err := seal(
		.DirectMessage,
		aad[:],
		plaintext[:length],
		recipients[:],
		alice.privateKey,
		dst,
	)
	assert(err == .None, fmt.tprintf("expected the v%d message to seal, got %v", version, err))
	return dst[:n]
}

@(private = "file")
reportDirectFields :: proc(id: ClientMessageID) -> DirectMessageAADFields {
	return DirectMessageAADFields {
		serverIdentityPublicKey = reportServerKey(),
		senderUserID = REPORT_SENDER_ID,
		recipientUserID = REPORT_READER_ID,
		senderIdentityPublicKey = reportUser("alice", REPORT_SENDER_ID).publicKey,
		recipientIdentityPublicKey = reportUser("bob", REPORT_READER_ID).publicKey,
		clientMessageID = id,
	}
}

// What bob discloses of envelope: its message key.
@(private = "file")
reportDiscloseDirect :: proc(envelope: []u8, id: ClientMessageID) -> MessageKey {
	bob := reportUser("bob", REPORT_READER_ID)
	key: MessageKey
	opened, err := openDirectMessage(
		envelope,
		reportDirectFields(id),
		bob.id,
		bob.keys,
		ownKEMKey = &bob.decapsulation,
		disclosedKey = &key,
	)
	SealedDirectMessagePlaintext_deinit(&opened)
	assert(err == .None, fmt.tprintf("expected bob to open the message, got %v", err))
	assert(key != {}, "expected a message key")
	return key
}

// The direct message report bob files on envelope, as an admin gets it.
@(private = "file")
reportDirectEntry :: proc(
	envelope: []u8,
	original, version: ClientMessageID,
	key: MessageKey,
) -> MessageReportEntry {
	evidence, ok := directMessageEvidence(envelope)
	assert(ok, "expected evidence")
	return MessageReportEntry {
		id = 1,
		kind = .Direct,
		senderId = REPORT_SENDER_ID,
		recipientId = REPORT_READER_ID,
		messageId = 5,
		originalClientMessageId = original,
		clientMessageId = version,
		sealed = evidence,
		messageKey = key,
		recipientIdentityPublicKey = reportUser("bob", REPORT_READER_ID).publicKey,
	}
}

@(private = "file")
reportCheck :: proc(entry: MessageReportEntry) -> MessageReportFinding {
	return reportCheckWithKey(
		entry,
		reportServerKey(),
		reportUser("alice", REPORT_SENDER_ID).publicKey,
	)
}

@(private = "file")
reportExpect :: proc(
	entry: MessageReportEntry,
	verdict: MessageReportVerdict,
	what: string,
	content := "",
	loc := #caller_location,
) {
	finding := reportCheck(entry)
	defer MessageReportFinding_deinit(&finding)
	assert(
		finding.verdict == verdict,
		fmt.tprintf("%s: expected %v, got %v", what, verdict, finding.verdict),
		loc,
	)
	assert(
		finding.content == content,
		fmt.tprintf("%s: expected the text %q, got %q", what, content, finding.content),
		loc,
	)
}

@(private = "file")
ReportRoomMessage :: struct {
	buffer: [SEALED_ROOM_MESSAGE_MAX_BYTES]u8,
	size:   int,
	id:     ClientMessageID,
	index:  u32,
}

// alice's room message at index of her chain, whose chain key is all 0x11.
@(private = "file")
reportSealRoom :: proc(
	message: ^ReportRoomMessage,
	content: string,
	id: ClientMessageID,
	index: u32,
	original: Maybe(ClientMessageID) = nil,
	version := SEALED_ROOM_MESSAGE_VERSION,
) -> []u8 {
	plaintext: [DIRECT_MESSAGE_PLAINTEXT_MAX_SIZE]u8
	length, ok := encodeSealedMessagePlaintext(content, nil, plaintext[:], original)
	assert(ok, "expected the plaintext to encode")
	seal := sealRoomMessage
	if version == SEALED_ROOM_MESSAGE_V1_VERSION {
		seal = sealRoomMessageV1
	}
	n, err := seal(
		RoomMessageContext {
			serverIdentityPublicKey = reportServerKey(),
			roomID = REPORT_ROOM_ID,
			senderUserID = REPORT_SENDER_ID,
			clientMessageID = id,
		},
		RoomMessageHeader{epoch = 3, chainID = {0 = 9}, index = index},
		reportChainKey(index),
		plaintext[:length],
		reportUser("alice", REPORT_SENDER_ID).privateKey,
		message.buffer[:],
	)
	assert(err == .None, fmt.tprintf("expected the room message to seal, got %v", err))
	message.size = n
	message.id = id
	message.index = index
	return message.buffer[:n]
}

@(private = "file")
reportChainKey :: proc(index: u32) -> MessageKey {
	start: ChainKey
	for &value in start {
		value = 0x11
	}
	key, ok := deriveSenderChainMessageKey(start, 0, index)
	assert(ok, "expected a message key")
	return key
}

@(private = "file")
reportRoomEntry :: proc(
	sealed: []u8,
	original, version: ClientMessageID,
	key: MessageKey,
) -> MessageReportEntry {
	return MessageReportEntry {
		id = 1,
		kind = .Room,
		roomId = REPORT_ROOM_ID,
		senderId = REPORT_SENDER_ID,
		messageId = 5,
		originalClientMessageId = original,
		clientMessageId = version,
		sealed = sealed,
		messageKey = key,
	}
}

// The key a room message is reported with opens that message, and neither the ones before and
// after it on the chain, nor its edit, nor (the other way round) the edit's key the original.
// It is not a chain key either: stepping on from it as if it were leads nowhere.
@(test)
testReportedRoomKeyOpensOnlyItsMessage :: proc(t: ^testing.T) {
	_ = t
	// Version 1 for messages from before protocol 49, which stay reportable.
	for version in ([2]u8{SEALED_ROOM_MESSAGE_V1_VERSION, SEALED_ROOM_MESSAGE_VERSION}) {
		reportCheckRoomKeys(version)
	}
}

@(private = "file")
reportCheckRoomKeys :: proc(formatVersion: u8) {
	texts := [4]string{"before", "reported", "after", "edited"}
	messages := new([4]ReportRoomMessage, context.temp_allocator)
	for text, index in texts {
		original: Maybe(ClientMessageID)
		if index == 3 {
			original = reportMessageID(1)
		}
		sealed := reportSealRoom(
			&messages[index],
			text,
			reportMessageID(u8(index)),
			u32(index),
			original,
			formatVersion,
		)
		assert(sealed[0] == formatVersion, "expected the message version asked for")
	}
	for keyIndex in 0 ..< 4 {
		key := reportChainKey(u32(keyIndex))
		for &message, index in messages {
			version := message.id
			original := index == 3 ? messages[1].id : version
			entry := reportRoomEntry(message.buffer[:message.size], original, version, key)
			if index == keyIndex {
				reportExpect(entry, .Verified, texts[index], texts[index])
			} else {
				reportExpect(entry, .WrongKey, fmt.tprintf("key %d on %d", keyIndex, index))
			}
		}
	}
	misread, _ := deriveSenderChainMessageKey(ChainKey(reportChainKey(1)), 1, 2)
	reportExpect(
		reportRoomEntry(
			messages[2].buffer[:messages[2].size],
			messages[2].id,
			messages[2].id,
			misread,
		),
		.WrongKey,
		"a message key used as a chain key",
	)
}

// The same for a direct message in every envelope version: its key opens neither another
// envelope between the same two, nor its edit, nor a wrap of its own envelope (which would give
// the key that seals wraps to a recipient, and with it nothing more, but it does not even do
// that).
@(test)
testReportedDirectKeyOpensOnlyItsMessage :: proc(t: ^testing.T) {
	_ = t
	for version in REPORT_ENVELOPE_VERSIONS {
		buffers := new([3][SEALED_DIRECT_MESSAGE_ENVELOPE_MAX_BYTES]u8, context.temp_allocator)
		ids := [3]ClientMessageID{reportMessageID(1), reportMessageID(2), reportMessageID(3)}
		texts := [3]string{"reported", "another", "edited"}
		envelopes: [3][]u8
		keys: [3]MessageKey
		for text, index in texts {
			original: Maybe(ClientMessageID)
			if index == 2 {
				original = ids[0]
			}
			envelopes[index] = reportSealDirect(
				buffers[index][:],
				text,
				ids[index],
				version,
				original,
			)
			assert(envelopes[index][0] == version, "expected the envelope version asked for")
			keys[index] = reportDiscloseDirect(envelopes[index], ids[index])
		}
		for keyIndex in 0 ..< 3 {
			for index in 0 ..< 3 {
				entry := reportDirectEntry(
					envelopes[index],
					index == 2 ? ids[0] : ids[index],
					ids[index],
					keys[keyIndex],
				)
				what := fmt.tprintf("v%d, key %d on %d", version, keyIndex, index)
				if index == keyIndex {
					reportExpect(entry, .Verified, what, texts[index])
				} else {
					reportExpect(entry, .WrongKey, what)
				}
			}
		}

		// The wraps: every one of them, tried with the disclosed key and the wraps' nonce.
		wrapped := make([dynamic][]u8, context.temp_allocator)
		if version == SEALED_ENVELOPE_VERSION {
			envelope, err := decodeSealedEnvelope(envelopes[0])
			assert(err == .None, "expected the v1 envelope to decode")
			for index in 0 ..< envelope.wrapCount {
				wrappedKey := envelope.wraps[index * KEY_WRAP_SIZE + 8:]
				append(&wrapped, wrappedKey[:KEY_WRAP_WRAPPED_KEY_SIZE])
			}
		} else {
			evidence, _ := directMessageEvidence(envelopes[0])
			wrapSize :=
				version == SEALED_ENVELOPE_V2_VERSION \
				? ENVELOPE_V2_WRAP_SIZE \
				: ENVELOPE_V3_WRAP_SIZE
			wraps := envelopes[0][len(evidence):]
			assert(
				len(wraps) == 2 * wrapSize,
				fmt.tprintf("expected the v%d evidence to hold no wrap", version),
			)
			for index in 0 ..< 2 {
				wrap := wraps[index * wrapSize:][:wrapSize]
				append(&wrapped, wrap[wrapSize - KEY_WRAP_WRAPPED_KEY_SIZE:])
			}
		}
		assert(len(wrapped) == 2, "expected both sides' wraps")
		for wrap, index in wrapped {
			ctx: chacha20poly1305.Context
			chacha20poly1305.init_xchacha(&ctx, keys[0][:])
			nonce: E2EENonce
			out: [E2EE_KEY_SIZE]u8
			assert(
				!chacha20poly1305.open(
					&ctx,
					out[:],
					nonce[:],
					nil,
					wrap[:E2EE_KEY_SIZE],
					wrap[E2EE_KEY_SIZE:],
				),
				fmt.tprintf("v%d: the message key opened wrap %d", version, index),
			)
			chacha20poly1305.reset(&ctx)
		}
	}
}

// Everything the signature covers is what the report is held to. Each change is one a hostile
// reporter or server could make to a report about a message alice really sent; none verifies,
// and none shows text.
@(test)
testForgedReportsDoNotVerify :: proc(t: ^testing.T) {
	_ = t
	id := reportMessageID(1)
	other := reportMessageID(2)
	message := new(ReportRoomMessage, context.temp_allocator)
	sealed := reportSealRoom(message, "what alice wrote", id, 4)
	honest := reportRoomEntry(sealed, id, id, reportChainKey(4))
	reportExpect(honest, .Verified, "the honest report", "what alice wrote")

	entry := honest
	entry.messageKey[0] ~= 1
	reportExpect(entry, .WrongKey, "a changed key")
	entry.messageKey = {}
	reportExpect(entry, .WrongKey, "no key")
	for offset in ([?]int{0, 1, 9, 25, 29, 53, 57, len(sealed) - 65, len(sealed) - 1}) {
		altered := strings.clone(string(sealed), context.temp_allocator)
		bytes := transmute([]u8)altered
		bytes[offset] ~= 1
		entry = honest
		entry.sealed = bytes
		reportExpect(entry, .NotSigned, fmt.tprintf("byte %d changed", offset))
	}
	entry = honest
	entry.sealed = sealed[:len(sealed) - 1]
	reportExpect(entry, .NotSigned, "a truncated message")
	entry = honest
	entry.roomId += 1
	reportExpect(entry, .NotSigned, "another room")
	entry = honest
	entry.senderId = REPORT_READER_ID
	reportExpect(entry, .NotSigned, "another sender's name")
	entry = honest
	entry.originalClientMessageId = other
	reportExpect(entry, .WrongVersion, "an original passed off as an edit")
	entry = honest
	entry.originalClientMessageId, entry.clientMessageId = other, other
	reportExpect(entry, .NotSigned, "another message's ID")
	entry = honest
	entry.kind = .Direct
	entry.recipientId = REPORT_READER_ID
	reportExpect(entry, .NotSigned, "a room message as a direct one")
	entry = honest
	entry.kind = .None
	reportExpect(entry, .NotSigned, "no kind")
	// Without the sealed bytes there is nothing the text could stand on.
	entry = honest
	entry.sealed = nil
	entry.content = "what the server says alice wrote"
	reportExpect(entry, .NotSigned, "a text without a signature")

	// Against another account's pin, and for another server.
	finding := reportCheckWithKey(
		honest,
		reportServerKey(),
		reportUser("bob", REPORT_READER_ID).publicKey,
	)
	assert(finding.verdict == .NotSigned, "expected another pin to refuse it")
	finding = reportCheckWithKey(
		honest,
		reportUser("bob", REPORT_READER_ID).publicKey,
		reportUser("alice", REPORT_SENDER_ID).publicKey,
	)
	assert(finding.verdict == .NotSigned, "expected another server's report refused")

	// An edit is held to the message it replaces, and to being one.
	edited := new(ReportRoomMessage, context.temp_allocator)
	editSealed := reportSealRoom(edited, "a new text", other, 5, id)
	edit := reportRoomEntry(editSealed, id, other, reportChainKey(5))
	reportExpect(edit, .Verified, "an edit", "a new text")
	entry = edit
	entry.originalClientMessageId = reportMessageID(9)
	reportExpect(entry, .WrongVersion, "an edit moved to another message")
	entry.originalClientMessageId = other
	reportExpect(entry, .WrongVersion, "an edit passed off as an original")
}

// The direct message half: who received it is signed too.
@(test)
testForgedDirectReportsDoNotVerify :: proc(t: ^testing.T) {
	_ = t
	id := reportMessageID(1)
	for version in REPORT_ENVELOPE_VERSIONS {
		buffer := new([SEALED_DIRECT_MESSAGE_ENVELOPE_MAX_BYTES]u8, context.temp_allocator)
		envelope := reportSealDirect(buffer[:], "to bob only", id, version)
		honest := reportDirectEntry(envelope, id, id, reportDiscloseDirect(envelope, id))
		reportExpect(honest, .Verified, "the honest report", "to bob only")
		entry := honest
		entry.recipientId = 11
		reportExpect(entry, .NotSigned, "another recipient")
		entry = honest
		entry.recipientIdentityPublicKey = reportUser("carol", 11).publicKey
		reportExpect(entry, .NotSigned, "another recipient's key")
		entry = honest
		entry.senderId, entry.recipientId = entry.recipientId, entry.senderId
		reportExpect(entry, .NotSigned, "the sides swapped")
		entry = honest
		entry.messageKey[31] ~= 0x80
		reportExpect(entry, .WrongKey, "a changed key")
		altered := transmute([]u8)strings.clone(string(honest.sealed), context.temp_allocator)
		altered[len(altered) - 70] ~= 1
		entry = honest
		entry.sealed = altered
		reportExpect(entry, .NotSigned, "a changed ciphertext")
		if version != SEALED_ENVELOPE_VERSION {
			// Only the core is evidence: a report carries nobody's wrap.
			entry = honest
			entry.sealed = envelope
			reportExpect(entry, .NotSigned, "the whole envelope")
		}
	}

	// A room's key envelope is signed by its sender as well, and no message.
	alice := reportUser("alice", REPORT_SENDER_ID)
	bob := reportUser("bob", REPORT_READER_ID)
	fields := reportDirectFields(id)
	aad := makeDirectMessageAAD(fields)
	recipients := [2]EnvelopeRecipient {
		{alice.id, alice.keys.publicKey, &alice.encapsulation},
		{bob.id, bob.keys.publicKey, &bob.encapsulation},
	}
	plaintext := [4]u8{1, 2, 3, 4}
	buffer := new([SEALED_ENVELOPE_CORE_MAX_BYTES]u8, context.temp_allocator)
	n, err := sealEnvelopeV3(
		.SenderKey,
		aad[:],
		plaintext[:],
		recipients[:],
		alice.privateKey,
		buffer[:],
	)
	assert(err == .None, "expected the key envelope to seal")
	_, isEvidence := directMessageEvidence(buffer[:n])
	assert(!isEvidence, "expected a key envelope to be no direct message evidence")
	envelope, structureErr := checkEnvelopeV3Structure(buffer[:n])
	assert(structureErr == .None, "expected the key envelope's structure")
	assert(
		verifyDirectMessageEvidence(envelope.core, fields) == .WrongKind,
		"expected the evidence check to refuse the kind",
	)
	_, isEvidence = directMessageEvidence(nil)
	assert(!isEvidence, "expected no bytes to be no evidence")
}

// Since protocol 49 the signed bytes commit to their message key. Bytes that alice signed with the
// commitment to another key open for nobody: no recipient showed them, and a handler reads that
// the key does not fit, not that she did not sign.
@(test)
testReportsOfAnotherCommitmentShowNoText :: proc(t: ^testing.T) {
	_ = t
	alice := reportUser("alice", REPORT_SENDER_ID)
	id := reportMessageID(1)
	otherCommitment := messageKeyCommitment(MessageKey{0 = 1})

	message := new(ReportRoomMessage, context.temp_allocator)
	sealed := reportSealRoom(message, "in the room", id, 4)
	entry := reportRoomEntry(sealed, id, id, reportChainKey(4))
	reportExpect(entry, .Verified, "the honest room report", "in the room")
	roomContext := RoomMessageContext {
		serverIdentityPublicKey = reportServerKey(),
		roomID                  = REPORT_ROOM_ID,
		senderUserID            = REPORT_SENDER_ID,
		clientMessageID         = id,
	}
	decoded, decodeErr := decodeSealedRoomMessage(sealed)
	assert(decodeErr == .None, "expected the room message to decode")
	roomAAD := makeRoomMessageAAD(roomContext, decoded.header)
	// Behind the version, the epoch, the chain ID and the index.
	copy(sealed[1 + 8 + CHAIN_ID_SIZE + 4:], otherCommitment[:])
	testResign(sealed, ROOM_MESSAGE_SIGNATURE_DOMAIN, roomAAD[:], alice.privateKey)
	decoded, _ = decodeSealedRoomMessage(sealed)
	assert(
		decoded.commitment == otherCommitment &&
		verifyRoomMessageSignature(decoded, roomContext, alice.publicKey) == .None,
		"expected alice's signature over the other commitment",
	)
	reportExpect(entry, .WrongKey, "a room message that commits to another key")

	buffer := new([SEALED_DIRECT_MESSAGE_ENVELOPE_MAX_BYTES]u8, context.temp_allocator)
	envelope := reportSealDirect(buffer[:], "to bob", id)
	entry = reportDirectEntry(envelope, id, id, reportDiscloseDirect(envelope, id))
	reportExpect(entry, .Verified, "the honest direct report", "to bob")
	fields := reportDirectFields(id)
	directAAD := makeDirectMessageAAD(fields)
	commitmentStart := SEALED_ENVELOPE_V3_HEADER_SIZE - KEY_COMMITMENT_SIZE
	copy(entry.sealed[commitmentStart:], otherCommitment[:])
	testResign(entry.sealed, ENVELOPE_V3_SIGNATURE_DOMAIN, directAAD[:], alice.privateKey)
	assert(
		verifyDirectMessageEvidence(entry.sealed, fields) == .None,
		"expected alice's signature over the other commitment",
	)
	reportExpect(entry, .WrongKey, "a direct message that commits to another key")
}

// Plaintext messages: the signature covers the text and the files, and an edit's the original.
@(test)
testPlaintextReports :: proc(t: ^testing.T) {
	_ = t
	alice := reportUser("alice", REPORT_SENDER_ID)
	id := reportMessageID(1)
	editID := reportMessageID(2)
	files := make([dynamic]AttachmentRef, context.temp_allocator)
	append(
		&files,
		AttachmentRef {
			blobId = {0 = 1},
			size = 10,
			sha256 = {0 = 2},
			name = "notes.txt",
			mediaType = "text/plain",
		},
	)
	for kind in ([2]MessageEditsKind{.Room, .Direct}) {
		conversationID := kind == .Room ? REPORT_ROOM_ID : REPORT_READER_ID
		signOriginal :: proc(
			kind: MessageEditsKind,
			content: string,
			id: ClientMessageID,
			files: []AttachmentRef,
			key: IdentityPrivateKeyBytes,
		) -> SignatureBytes {
			signature: SignatureBytes
			ok: bool
			if kind == .Room {
				signature, ok = signPlaintextRoomMessage(
					{reportServerKey(), REPORT_ROOM_ID, REPORT_SENDER_ID, id},
					content,
					key,
					files,
				)
			} else {
				signature, ok = signPlaintextDirectMessage(
					{reportServerKey(), REPORT_SENDER_ID, REPORT_READER_ID, id},
					content,
					key,
					files,
				)
			}
			assert(ok, "expected a signature")
			return signature
		}
		honest := MessageReportEntry {
			id                      = 1,
			kind                    = kind,
			senderId                = REPORT_SENDER_ID,
			messageId               = 5,
			originalClientMessageId = id,
			clientMessageId         = id,
			content                 = "plain words",
			signature               = signOriginal(kind, "plain words", id, nil, alice.privateKey),
		}
		if kind == .Room {
			honest.roomId = conversationID
		} else {
			honest.recipientId = conversationID
		}
		reportExpect(honest, .Verified, "a plaintext message", "plain words")
		entry := honest
		entry.content = "other words"
		reportExpect(entry, .NotSigned, "changed words")
		entry = honest
		entry.senderId = 11
		reportExpect(entry, .NotSigned, "another sender")
		entry = honest
		entry.originalClientMessageId = editID
		reportExpect(entry, .NotSigned, "an original as an edit")
		entry = honest
		entry.attachments = files
		reportExpect(entry, .NotSigned, "a file the sender did not sign")

		entry = honest
		entry.attachments = files
		entry.signature = signOriginal(kind, "plain words", id, files[:], alice.privateKey)
		reportExpect(entry, .Verified, "a message with a file", "plain words")
		files[0].removed = true
		files[0].removalKind = .Admin
		reportExpect(entry, .Verified, "its file removed since", "plain words")
		files[0].removed = false
		files[0].removalKind = .Unknown
		files[0].name = "else.txt"
		reportExpect(entry, .NotSigned, "a renamed file")
		files[0].name = "notes.txt"

		sign := kind == .Room ? signRoomMessageEdit : signDirectMessageEdit
		signature, signed := sign(
			MessageChangeFields {
				serverIdentityPublicKey = reportServerKey(),
				conversationID = conversationID,
				senderUserID = REPORT_SENDER_ID,
				original = id,
				edit = editID,
			},
			"second thoughts",
			alice.privateKey,
		)
		assert(signed, "expected the edit's signature")
		entry = honest
		entry.clientMessageId = editID
		entry.content = "second thoughts"
		entry.signature = signature
		reportExpect(entry, .Verified, "an edit", "second thoughts")
		entry.originalClientMessageId = reportMessageID(9)
		reportExpect(entry, .NotSigned, "an edit moved to another message")
		entry.originalClientMessageId = editID
		reportExpect(entry, .NotSigned, "an edit as an original")
	}
}

@(test)
testMessageReportShapes :: proc(t: ^testing.T) {
	_ = t
	valid := ClientReportMessagePayload {
		kind                    = .Room,
		conversationId          = 1,
		messageId               = 2,
		originalClientMessageId = reportMessageID(1),
		clientMessageId         = reportMessageID(1),
		reason                  = "spam",
	}
	assert(clientReportMessageIsValid(valid), "expected a valid report")
	changes := [?]proc(payload: ^ClientReportMessagePayload) {
		proc(payload: ^ClientReportMessagePayload) {payload.kind = .None},
		proc(payload: ^ClientReportMessagePayload) {payload.kind = MessageEditsKind(9)},
		proc(payload: ^ClientReportMessagePayload) {payload.conversationId = 0},
		proc(payload: ^ClientReportMessagePayload) {payload.messageId = -1},
		proc(payload: ^ClientReportMessagePayload) {payload.originalClientMessageId = {}},
		proc(payload: ^ClientReportMessagePayload) {payload.clientMessageId = {}},
		proc(payload: ^ClientReportMessagePayload) {payload.reason = "two\nlines"},
		proc(payload: ^ClientReportMessagePayload) {
			payload.reason = strings.repeat("x", 501, context.temp_allocator)
		},
		proc(payload: ^ClientReportMessagePayload) {
			payload.content = strings.repeat("x", CHAT_MESSAGE_MAX_BYTES + 1, context.temp_allocator)
		},
		proc(payload: ^ClientReportMessagePayload) {
			payload.sealed = make([]u8, SEALED_ENVELOPE_CORE_MAX_BYTES + 1, context.temp_allocator)
		},
	}
	for change, index in changes {
		payload := valid
		change(&payload)
		assert(!clientReportMessageIsValid(payload), fmt.tprintf("expected change %d refused", index))
	}

	entry := MessageReportEntry {
		id         = 1,
		kind       = .Room,
		roomId     = 3,
		senderId   = 4,
		versionAt  = "2026-12-24 10:00:00+00",
		reportedAt = "2026-12-24 10:00:00+00",
	}
	assert(messageReportEntryIsValid(entry), "expected a valid entry")
	entry.recipientId = 5
	assert(!messageReportEntryIsValid(entry), "expected a room report without a recipient")
	entry.kind = .Direct
	assert(!messageReportEntryIsValid(entry), "expected a direct report without a room")
	entry.roomId = 0
	assert(messageReportEntryIsValid(entry), "expected a valid direct entry")
	entry.kind = .None
	assert(!messageReportEntryIsValid(entry), "expected no kind refused")
}

// The values are the wire format.
@(test)
testMessageReportStatusValues :: proc(t: ^testing.T) {
	_ = t
	expected := [MessageReportStatus]int {
		.Unknown         = 0,
		.Filed           = 1,
		.Invalid         = 2,
		.NotFound        = 3,
		.OwnMessage      = 4,
		.AlreadyReported = 5,
		.TooMany         = 6,
		.TooManyOpen     = 7,
		.NoEvidence      = 8,
	}
	for value, status in expected {
		assert(int(status) == value, fmt.tprintf("%v moved to %d", status, int(status)))
	}
}

// A full page of the largest reports survives the wire and frees what it owned.
@(test)
testMessageReportsRoundTrip :: proc(t: ^testing.T) {
	_ = t
	payload := ServerMessageReportsPayload {
		closed    = true,
		beforeId  = 77,
		hasMore   = true,
		openCount = 3,
	}
	defer ServerMessageReportsPayload_deinit(&payload)
	for index in 0 ..< MESSAGE_REPORTS_PAGE_MAX {
		entry := MessageReportEntry {
			id                      = 100 - index,
			kind                    = .Direct,
			senderId                = 4,
			recipientId             = 5,
			messageId               = 6,
			originalClientMessageId = reportMessageID(1),
			clientMessageId         = reportMessageID(2),
			versionAt               = strings.clone("2026-12-24 10:00:00+00"),
			messageDeleted          = true,
			sealed                  = make([]u8, SEALED_ENVELOPE_CORE_MAX_BYTES),
			reporterId              = 5,
			reason                  = strings.clone("spam"),
			reportedAt              = strings.clone("2026-12-24 10:01:00+00"),
			closedById              = 1,
			closedAt                = strings.clone("2026-12-24 10:02:00+00"),
			note                    = strings.clone("banned"),
		}
		entry.messageKey[3] = 0xAB
		entry.sealed[len(entry.sealed) - 1] = u8(index)
		append(
			&entry.attachments,
			AttachmentRef {
				blobId = {0 = 1},
				size = 9,
				removed = true,
				removalKind = .MessageDeleted,
			},
		)
		append(&payload.entries, entry)
	}
	encoded, encodeErr := cbor.marshal(payload)
	defer delete(encoded)
	assert(encodeErr == nil, fmt.tprintf("expected the page to encode: %v", encodeErr))
	decoded: ServerMessageReportsPayload
	defer ServerMessageReportsPayload_deinit(&decoded)
	decodeErr := cbor.unmarshal(encoded, &decoded)
	assert(decodeErr == nil, fmt.tprintf("expected the page to decode: %v", decodeErr))
	assert(
		decoded.closed &&
		decoded.beforeId == 77 &&
		decoded.hasMore &&
		decoded.openCount == 3 &&
		len(decoded.entries) == MESSAGE_REPORTS_PAGE_MAX,
		"expected the page's fields",
	)
	last := decoded.entries[MESSAGE_REPORTS_PAGE_MAX - 1]
	assert(
		messageReportEntryIsValid(last) &&
		last.messageKey[3] == 0xAB &&
		last.sealed[len(last.sealed) - 1] == MESSAGE_REPORTS_PAGE_MAX - 1 &&
		last.note == "banned" &&
		len(last.attachments) == 1 &&
		last.attachments[0].removalKind == .MessageDeleted,
		"expected the last report whole",
	)
}
