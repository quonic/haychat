package client

import "../common"
import "core:fmt"
import "core:slice"
import "core:strings"

// What the server hands userID of a sealed envelope (split delivery): the core of a version 3 or
// 2 envelope with userID's own wrap (none when it names no wrap for userID), for version 3 with
// the wrap's place in the tree (protocol 49), or a version 1 envelope whole. Of several wraps for
// userID it is the one that names keyID, else the first. The caller owns all three byte strings
// (delete them, or RoomKeyEnvelope_deinit).
testEnvelopeSplitFor :: proc(
	full: []u8,
	userID: int,
	keyID := common.EncryptionKeyID{},
) -> (
	core, wrap: []u8,
	wrapPosition: u16,
	wrapPath: []u8,
) {
	cloneBytes :: proc(data: []u8) -> []u8 {
		copied := make([]u8, len(data))
		copy(copied, data)
		return copied
	}
	if envelope, err := common.checkEnvelopeV3Structure(full); err == .None {
		core = cloneBytes(envelope.core)
		index, found := common.SealedEnvelope_recipientIndex(envelope, userID)
		if !found {
			return
		}
		for other in index + 1 ..< envelope.wrapCount {
			otherWrap := common.envelopeV3Wrap(envelope.wraps, other)
			if common.envelopeV3WrapUserID(otherWrap) == userID &&
			   common.envelopeV3WrapKeyID(otherWrap) == keyID {
				index = other
			}
		}
		leaves := make(
			[]u8,
			envelope.wrapCount * common.ENVELOPE_TREE_HASH_SIZE,
			context.temp_allocator,
		)
		common.envelopeV3LeafHashes(envelope.wraps, leaves)
		tree := new(common.EnvelopeTree, context.temp_allocator)
		common.EnvelopeTree_build(tree, leaves)
		path: [common.ENVELOPE_V3_PATH_MAX_BYTES]u8
		wrap = cloneBytes(common.envelopeV3Wrap(envelope.wraps, index))
		wrapPosition = u16(index)
		wrapPath = cloneBytes(common.EnvelopeTree_path(tree, index, &path))
		return
	}
	envelope, wraps, err := common.checkEnvelopeV2Structure(full)
	if err != .None {
		core = cloneBytes(full)
		return
	}
	core = cloneBytes(full[:len(full) - len(wraps)])
	if index, found := common.SealedEnvelope_recipientIndex(envelope, userID); found {
		wrap = cloneBytes(common.envelopeV2Wrap(wraps, index))
	}
	return
}

// Gives state's profile another encryption key under the same identity key, newer than its last
// one, as after a lost config.json whose identity key was kept.
testMoveEncryptionKey :: proc(state: ^State, loc := #caller_location) {
	config := &state.config
	lastCreatedAt := config.encryption_key_created_at
	common.wipeAndDeleteString(&config.encryption_private_key)
	common.wipeAndDeleteString(&config.encryption_public_key)
	common.wipeAndDeleteString(&config.encryption_kem_seed)
	assert(ensureEncryptionKey(config), "expected another encryption key", loc)
	if config.encryption_key_created_at <= lastCreatedAt {
		testSignEncryptionKeyAgain(state, lastCreatedAt, loc)
	}
}

// Signs the profile's encryption key again, newer than lastCreatedAt.
testSignEncryptionKeyAgain :: proc(state: ^State, lastCreatedAt: u64, loc := #caller_location) {
	config := &state.config
	delete(config.encryption_key_signature)
	config.encryption_key_signature = strings.clone("")
	config.encryption_key_created_at = lastCreatedAt
	assert(ensureEncryptionKey(config), "expected the key signed again", loc)
	assert(config.encryption_key_created_at > lastCreatedAt, "expected a newer bundle", loc)
}

// The name of the encryption key state's profile has now.
testOwnEncryptionKeyID :: proc(state: ^State) -> common.EncryptionKeyID {
	keyPair, bundle, ok := Config_encryptionKey(state.config)
	common.EncryptionKeyPair_wipe(&keyPair)
	assert(ok, "expected the test profile to have an encryption key")
	return common.encryptionKeyID(
		bundle.encryptionPublicKey,
		common.kemPublicKeyDigest(bundle.kemPublicKey),
	)
}

// The server's ServerSealRefused to state: refused names what, userIDs whose keys are outdated.
testApplySealRefused :: proc(
	state: ^State,
	serverID: int,
	refused: common.ServerSealRefusedPayload,
	userIDs: ..int,
) {
	event := ClientTransportRuntimeEvent {
		kind        = .SealRefused,
		serverID    = serverID,
		sealRefused = refused,
	}
	append(&event.sealRefused.userIds, ..userIDs)
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

// The connection to serverID ended.
testApplyDisconnected :: proc(state: ^State, serverID: int) {
	lost := ClientTransportRuntimeEvent {
		kind     = .Disconnected,
		serverID = serverID,
		message  = strings.clone("connection lost"),
	}
	State_applyRuntimeEvent(state, &lost)
	ClientTransportRuntimeEvent_deinit(&lost)
}

// plaintext sealed by signer as a whole envelope of version 1 or 2, as clients did before protocol
// 49 and servers still store them. In the temp allocator.
testSealStoredEnvelope :: proc(
	signer: ^State,
	version: u8,
	kind: common.EnvelopeKind,
	aad, plaintext: []u8,
	recipients: []common.EnvelopeRecipient,
	loc := #caller_location,
) -> []u8 {
	privateKey, _ := common.identityPrivateKeyFromHex(signer.config.private_key)
	size := common.sealedEnvelopeSize(len(recipients), len(plaintext))
	if version == common.SEALED_ENVELOPE_V2_VERSION {
		size = common.sealedEnvelopeV2Size(len(recipients), len(plaintext))
	}
	if version == common.SEALED_ENVELOPE_V3_VERSION {
		data := make([]u8, common.SEALED_ENVELOPE_MAX_BYTES, context.temp_allocator)
		n, err := common.sealEnvelopeV3(kind, aad, plaintext, recipients, privateKey, data)
		assert(err == .None && data[0] == version, fmt.tprint("not sealed:", err), loc)
		return data[:n]
	}
	data := make([]u8, size, context.temp_allocator)
	seal := common.sealEnvelope
	if version == common.SEALED_ENVELOPE_V2_VERSION {
		seal = common.sealEnvelopeV2
	}
	n, err := seal(kind, aad, plaintext, recipients, privateKey, data)
	assert(err == .None && n == size && data[0] == version, fmt.tprint("not sealed:", err), loc)
	return data
}

// The recipient of an envelope to state's current keys.
testEnvelopeRecipient :: proc(state: ^State, userID: int) -> common.EnvelopeRecipient {
	keyPair, _, ok := Config_encryptionKey(state.config)
	defer common.EncryptionKeyPair_wipe(&keyPair)
	kemKey, kemOK := Config_kemEncapsulationKey(state.config)
	assert(ok && kemOK, "expected the test profile to have an encryption key")
	return {userID, keyPair.publicKey, kemKey}
}

// A direct message of text as version 1 or 2, from sender to recipient.
testStoredDirectEnvelope :: proc(
	sender: ^State,
	senderID: int,
	recipient: ^State,
	recipientID: int,
	id: common.ClientMessageID,
	text: string,
	version: u8,
	loc := #caller_location,
) -> []u8 {
	senderPublic, _ := common.identityPublicKeyFromHex(sender.config.public_key)
	recipientPublic, _ := common.identityPublicKeyFromHex(recipient.config.public_key)
	aad := common.makeDirectMessageAAD(
		{
			serverIdentityPublicKey = sender.e2ee[0].store.serverPublicKey,
			senderUserID = senderID,
			recipientUserID = recipientID,
			senderIdentityPublicKey = senderPublic,
			recipientIdentityPublicKey = recipientPublic,
			clientMessageID = id,
		},
	)
	plaintext: [common.DIRECT_MESSAGE_PLAINTEXT_MAX_SIZE]u8
	n, ok := common.encodeSealedDirectMessagePlaintext(text, plaintext[:])
	assert(ok, "expected the text to encode", loc)
	recipients := [2]common.EnvelopeRecipient {
		testEnvelopeRecipient(sender, senderID),
		testEnvelopeRecipient(recipient, recipientID),
	}
	return testSealStoredEnvelope(
		sender,
		version,
		.DirectMessage,
		aad[:],
		plaintext[:n],
		recipients[:],
		loc,
	)
}

// Signs the last bytes of data (their signature) again, over domain, aad and what is before them:
// with the device's key for a message (protocol 54), with the account key for a room or voice key.
testResignSealed :: proc(
	signer: ^State,
	domain: string,
	aad, data: []u8,
	byDevice := false,
) {
	privateKey, _ := common.identityPrivateKeyFromHex(signer.config.private_key)
	bodyLength := len(data) - common.AUTH_SIGNATURE_SIZE
	if byDevice {
		account, _ := common.identityPublicKeyFromHex(signer.config.public_key)
		signed, signedOK := common.signWithDevice(
			privateKey,
			account,
			{},
			transmute([]u8)domain,
			aad,
			data[:bodyLength],
		)
		assert(signedOK, "expected the change to sign with the device's key")
		copy(data[bodyLength:], signed.signature[:])
		return
	}
	signed := slice.concatenate(
		[][]u8{transmute([]u8)domain, aad, data[:bodyLength]},
		context.temp_allocator,
	)
	signature, ok := common.signBytes(privateKey, signed)
	assert(ok, "expected the change to sign")
	copy(data[bodyLength:], signature[:])
}

// Makes a whole version 3 envelope commit to another key than its wraps carry, signed by its
// sender again.
testResignEnvelopeWithCommitment :: proc(
	signer: ^State,
	envelope, aad: []u8,
	byDevice := false,
) {
	decoded, err := common.checkEnvelopeV3Structure(envelope)
	assert(err == .None, "expected a version 3 envelope")
	commitment := common.messageKeyCommitment(common.MessageKey{0 = 1})
	offset := common.SEALED_ENVELOPE_V3_HEADER_SIZE - common.KEY_COMMITMENT_SIZE
	copy(envelope[offset:], commitment[:])
	testResignSealed(
		signer,
		common.ENVELOPE_V3_SIGNATURE_DOMAIN,
		aad,
		envelope[:len(decoded.core)],
		byDevice,
	)
}

// The name of the key userID's wrap of a whole version 3 envelope is for.
testEnvelopeKeyIDFor :: proc(full: []u8, userID: int) -> common.EncryptionKeyID {
	envelope, err := common.checkEnvelopeV3Structure(full)
	index, found := common.SealedEnvelope_recipientIndex(envelope, userID)
	if err != .None || !found {
		return {}
	}
	return common.envelopeV3WrapKeyID(common.envelopeV3Wrap(envelope.wraps, index))
}
