package common

import "core:testing"

// What a device can still open after it made a new encryption key (OpeningKey, #86,
// docs/plan/2026-12-24-multi-device.md, section 10.5).

@(private = "file")
OPENING_TEXT :: "sealed to a key that has been replaced"

@(private = "file")
OPENING_BOB :: 7

@(private = "file")
openingKey :: proc(name: string) -> OpeningKey {
	return makeOpeningKey(testEncryptionKeyPair(name), &testKEMKey(name).decapsulation)
}

// Seals OPENING_TEXT to one key of bob's in an envelope of that version.
@(private = "file")
sealToBob :: proc(
	version: int,
	name: string,
	aad: []u8,
	sender: IdentityPrivateKeyBytes,
	dst: []u8,
) -> []u8 {
	text := transmute([]u8)string(OPENING_TEXT)
	recipients := [?]EnvelopeRecipient{testRecipient(name, OPENING_BOB)}
	n: int
	err: E2EEError
	switch version {
	case 1:
		n, err = sealEnvelope(.SenderKey, aad, text, recipients[:], sender, dst)
	case 2:
		n, err = sealEnvelopeV2(.SenderKey, aad, text, recipients[:], sender, dst)
	case:
		n, err = sealEnvelopeV3(.SenderKey, aad, text, recipients[:], sender, dst)
	}
	assert(err == .None, "expected an envelope")
	return dst[:n]
}

@(test)
testOlderKeysOpenEveryEnvelopeVersion :: proc(t: ^testing.T) {
	// bob's device has the key bob-3 now.
	open :: proc(
		data, aad: []u8,
		sender: IdentityPublicKeyBytes,
		olderKeys: []OpeningKey,
	) -> E2EEError {
		buffer: [SEALED_ENVELOPE_CIPHERTEXT_MAX_BYTES]u8
		plaintext, err := openEnvelope(
			data,
			.SenderKey,
			aad,
			sender,
			OPENING_BOB,
			testEncryptionKeyPair("bob-3"),
			buffer[:],
			ownKEMKey = &testKEMKey("bob-3").decapsulation,
			olderKeys = olderKeys,
		)
		assert(err != .None || string(plaintext) == OPENING_TEXT, "expected what was sealed")
		return err
	}

	privateKey, publicKey, ok := generateIdentityKeyPair()
	assert(ok, "expected a sender")
	aad := [?]u8{1, 2, 3}
	olderKeys := [?]OpeningKey{openingKey("bob-1"), openingKey("bob-2")}
	for version in 1 ..= 3 {
		for name in ([?]string{"bob-1", "bob-2", "bob-3"}) {
			buffer: [SEALED_ENVELOPE_CIPHERTEXT_MAX_BYTES]u8
			sealed := sealToBob(version, name, aad[:], privateKey, buffer[:])
			err := open(sealed, aad[:], publicKey, olderKeys[:])
			testing.expectf(t, err == .None, "version %d for %s: %v", version, name, err)

			// Without that key version 3 says that the wrap is for another one. The others cannot.
			expected := version == 3 ? E2EEError.UnknownWrapKey : .BadWrap
			if name == "bob-3" {
				expected = .None
			}
			err = open(sealed, aad[:], publicKey, nil)
			testing.expectf(t, err == expected, "version %d for %s: %v", version, name, err)
			if name == "bob-2" {
				err = open(sealed, aad[:], publicKey, olderKeys[:1])
				testing.expectf(t, err == expected, "version %d, wrong key: %v", version, err)
			}
		}
	}
}

// Every procedure that the client opens something with takes the older keys.
@(test)
testOlderKeysOpenMessagesRoomAndVoiceKeys :: proc(t: ^testing.T) {
	Opened :: enum {
		DirectMessage,
		SenderKey,
		Forward,
		VoiceKey,
	}
	ALICE :: 1
	aliceKey, alice, aliceOK := generateIdentityKeyPair()
	_, bob, bobOK := generateIdentityKeyPair()
	assert(aliceOK && bobOK, "expected two accounts")
	recipients := [?]EnvelopeRecipient{testRecipient("bob-old", OPENING_BOB)}
	keyPair := testEncryptionKeyPair("bob-new")
	kem := &testKEMKey("bob-new").decapsulation
	olderKeys := [?]OpeningKey{openingKey("bob-old")}

	for what in Opened {
		results: [2]E2EEError
		for held, index in ([2][]OpeningKey{olderKeys[:], nil}) {
			buffer: [SEALED_ENVELOPE_CIPHERTEXT_MAX_BYTES + 4096]u8
			n: int
			sealErr: E2EEError
			switch what {
			case .DirectMessage:
				fields := DirectMessageAADFields {
					serverIdentityPublicKey    = alice,
					senderUserID               = ALICE,
					recipientUserID            = OPENING_BOB,
					senderIdentityPublicKey    = alice,
					recipientIdentityPublicKey = bob,
					clientMessageID            = {0 = 1},
				}
				both := [?]EnvelopeRecipient{testRecipient("alice", ALICE), recipients[0]}
				n, sealErr = sealDirectMessage(fields, "hello", both[:], aliceKey, buffer[:])
				opened: SealedDirectMessagePlaintext
				opened, results[index] = openDirectMessage(
					buffer[:n],
					fields,
					OPENING_BOB,
					keyPair,
					ownKEMKey = kem,
					olderKeys = held,
				)
				SealedDirectMessagePlaintext_deinit(&opened)
			case .SenderKey:
				fields := RoomKeyAADFields {
					serverIdentityPublicKey = alice,
					roomID                  = 4,
					epoch                   = 2,
					senderUserID            = ALICE,
					chainID                 = {0 = 1},
				}
				n, sealErr = sealSenderKeyDistribution(
					fields,
					0,
					{},
					recipients[:],
					aliceKey,
					buffer[:],
				)
				_, results[index] = openSenderKeyDistribution(
					buffer[:n],
					fields,
					alice,
					OPENING_BOB,
					keyPair,
					ownKEMKey = kem,
					olderKeys = held,
				)
			case .Forward:
				fields := RoomKeyForwardAADFields {
					serverIdentityPublicKey = alice,
					roomID                  = 4,
					epoch                   = 2,
					senderUserID            = ALICE,
					chainID                 = {0 = 1},
					forwarderUserID         = 2,
					recipientUserID         = OPENING_BOB,
				}
				n, sealErr = sealRoomKeyForward(
					fields,
					0,
					{},
					recipients[:],
					aliceKey,
					buffer[:],
				)
				_, results[index] = openRoomKeyForward(
					buffer[:n],
					fields,
					alice,
					keyPair,
					ownKEMKey = kem,
					olderKeys = held,
				)
			case .VoiceKey:
				fields := VoiceKeyAADFields {
					serverIdentityPublicKey = alice,
					roomID                  = 4,
					epoch                   = 2,
					senderUserID            = ALICE,
					voiceSessionID          = {0 = 1},
					generation              = 1,
					createdAtUnix           = 1_800_000_000,
				}
				n, sealErr = sealVoiceKey(fields, {}, recipients[:], aliceKey, buffer[:])
				_, results[index] = openVoiceKey(
					buffer[:n],
					fields,
					alice,
					OPENING_BOB,
					keyPair,
					ownKEMKey = kem,
					olderKeys = held,
				)
			}
			testing.expectf(t, sealErr == .None, "%v not sealed: %v", what, sealErr)
		}
		testing.expectf(t, results[0] == .None, "%v with the older key: %v", what, results[0])
		testing.expectf(
			t,
			results[1] == .UnknownWrapKey,
			"%v without the older key: %v",
			what,
			results[1],
		)
	}
}
