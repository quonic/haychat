package client

import "../common"
import "core:encoding/endian"
import "core:encoding/hex"
import "core:testing"

// The locked account key (#86 MD6, account_lock.odin). The KAT_* values come from an independent
// implementation, dev/tools/e2ee-vectors.py.

@(private = "file")
KAT_LOCKED_ACCOUNT_KEY ::
	"0101000000000100030000000100000000711669000000002807f0c8108dfba1753156da446c0e8a" +
	"ec16a3a1d5b8a7376cbe6ee5b3c54b24e7fb3e76e4507da395fa9fd0c36f88cb170b495e73d38f2f" +
	"aaa61608aa7c9e27b187ab2a1874093f8442049c557f844dcd8ab729678d8f850eb4982dd972834a" +
	"d297059986ca9b3dd0976fafa53a027754a97e9601a1c9b04cd4703ae7aa6fa6c87f94629d10294e" +
	"663ccba3f2b869bea3b7e08b8ece4600"
@(private = "file")
KAT_LOCKED_ACCOUNT_KEY_SMALL ::
	"0101000040000000020000000200000000711669000000002807f0c8108dfba1753156da446c0e8a" +
	"ec16a3a1d5b8a7376cbe6ee5b3c54b24e7fb3e76e4507da3059924e776148a7656d471f6bc4458f8" +
	"2254bef75217a697199166b516ebd50fc2344c73f8f867865ff890fa014a7187755d95c060e98ec7" +
	"d378b86c5e0093893e840dd33cd710c3cc25c117be80dc846adee4cfa1adebf20c4719a3c3a595bf" +
	"8b31dcf3617fde5d819437b071cde506"
@(private = "file")
KAT_LOCKED_ACCOUNT_PUBLIC :: "5f4a887f94d22035bb10de6cfb69ba854b3cc3e49762f3fa71164eaffcda3b4b"
@(private = "file")
KAT_LOCK_PASSPHRASE :: "copper lantern orbit velvet mangö"
@(private = "file")
KAT_LOCKED_AT :: 1_763_078_400

// Cheap enough for every test. The real cost is in one vector.
@(private = "file")
SMALL :: KeyBackupParameters {
	memoryKiB   = 64,
	passes      = 2,
	parallelism = 2,
}

@(private = "file")
decodeLocked :: proc(text: string) -> (locked: LockedAccountKey) {
	assert(common.decodeHexIntoBuffer(text, locked[:]), "expected valid hex in a vector")
	return
}

@(private = "file")
katKey :: proc() -> (privateKey: common.IdentityPrivateKeyBytes) {
	label := "haychat-account-lock-test-identity"
	return cast(common.IdentityPrivateKeyBytes)common.hashBytes(transmute([]u8)label)
}

@(private = "file")
katPublicKey :: proc() -> common.IdentityPublicKeyBytes {
	publicKey, ok := common.identityPublicKeyFromPrivateKey(katKey())
	assert(ok, "expected the vector's key")
	return publicKey
}

@(test)
testLockedAccountKeyVectors :: proc(t: ^testing.T) {
	VectorCase :: struct {
		text:       string,
		parameters: KeyBackupParameters,
	}
	publicKey := katPublicKey()
	publicHex := string(hex.encode(publicKey[:], context.temp_allocator))
	testing.expect_value(t, publicHex, KAT_LOCKED_ACCOUNT_PUBLIC)
	random: AccountLockRandom
	salt := common.hashBytes(transmute([]u8)string("haychat-account-lock-test-salt"))
	nonce := common.hashBytes(transmute([]u8)string("haychat-account-lock-test-nonce"))
	copy(random.salt[:], salt[:])
	copy(random.nonce[:], nonce[:])
	for vector in ([]VectorCase {
			{KAT_LOCKED_ACCOUNT_KEY, KEY_BACKUP_ARGON2ID},
			{KAT_LOCKED_ACCOUNT_KEY_SMALL, SMALL},
		}) {
		expected := decodeLocked(vector.text)
		privateKey := katKey()
		locked, err := lockAccountKeyWith(
			&privateKey,
			KAT_LOCK_PASSPHRASE,
			KAT_LOCKED_AT,
			vector.parameters,
			random,
		)
		testing.expect_value(t, err, KeyBackupError.None)
		testing.expect(t, locked == expected, "expected the vector's bytes")
		testing.expect_value(t, LockedAccountKey_lockedAt(locked), KAT_LOCKED_AT)
		opened: common.IdentityPrivateKeyBytes
		err = openLockedAccountKey(expected, publicKey, KAT_LOCK_PASSPHRASE, &opened)
		testing.expect_value(t, err, KeyBackupError.None)
		testing.expect(t, opened == privateKey, "expected the vector's account key")
	}
}

// Nothing of a locked key can be changed, by nobody who does not have the account key, and what
// does not open gives nothing.
@(test)
testAChangedLockedAccountKeyIsRefused :: proc(t: ^testing.T) {
	publicKey := katPublicKey()
	locked := decodeLocked(KAT_LOCKED_ACCOUNT_KEY_SMALL)
	testing.expect(t, lockedAccountKeyIsValid(locked, publicKey))
	for index in 0 ..< len(locked) {
		changed := locked
		changed[index] ~= 1
		testing.expectf(
			t,
			!lockedAccountKeyIsValid(changed, publicKey),
			"expected a change of byte %d to be seen",
			index,
		)
	}
	testing.expect(t, !lockedAccountKeyIsValid({}, publicKey))
	other, otherKey, otherOK := common.generateIdentityKeyPair()
	assert(otherOK, "expected a key pair")
	testing.expect(t, !lockedAccountKeyIsValid(locked, otherKey), "expected another account's out")

	opened: common.IdentityPrivateKeyBytes
	err := openLockedAccountKey(locked, publicKey, "copper lantern orbit velvet mango", &opened)
	testing.expect_value(t, err, KeyBackupError.WrongPassphrase)
	err = openLockedAccountKey(locked, otherKey, KAT_LOCK_PASSPHRASE, &opened)
	testing.expect_value(t, err, KeyBackupError.BadContents)
	testing.expect(t, opened == {}, "expected no key from what did not open")

	// Two of the same key and passphrase have nothing in common that tells so.
	first, firstErr := lockAccountKey(&other, KAT_LOCK_PASSPHRASE, KAT_LOCKED_AT, SMALL)
	second, secondErr := lockAccountKey(&other, KAT_LOCK_PASSPHRASE, KAT_LOCKED_AT, SMALL)
	testing.expect_value(t, firstErr, KeyBackupError.None)
	testing.expect_value(t, secondErr, KeyBackupError.None)
	first_, second_ := first, second
	for offset := 24; offset + 16 <= len(first); offset += 16 {
		same := string(first_[offset:offset + 16]) == string(second_[offset:offset + 16])
		testing.expectf(t, !same, "expected other bytes at %d", offset)
	}
}

// A locked key with another cost, signed by hand with the account key.
@(private = "file")
lockedWithCost :: proc(cost: KeyBackupParameters) -> LockedAccountKey {
	locked := decodeLocked(KAT_LOCKED_ACCOUNT_KEY_SMALL)
	endian.unchecked_put_u32le(locked[4:], cost.memoryKiB)
	endian.unchecked_put_u32le(locked[8:], cost.passes)
	endian.unchecked_put_u32le(locked[12:], cost.parallelism)
	accountTestSignLock(katKey(), &locked)
	return locked
}

// The cost comes from the file or from another computer: nothing above the key backup's limits is
// spent, also when the account key has signed it.
@(test)
testALockedAccountKeyOfTooHighCostIsNotOpened :: proc(t: ^testing.T) {
	privateKey := katKey()
	publicKey := katPublicKey()
	small := lockedWithCost(SMALL)
	testing.expect(t, small == decodeLocked(KAT_LOCKED_ACCOUNT_KEY_SMALL), "expected the vector")
	testing.expect(t, lockedAccountKeyIsValid(lockedWithCost({64, 1, 4}), publicKey))
	state := State {
		config = {public_key = KAT_LOCKED_ACCOUNT_PUBLIC},
	}
	for parameters in ([]KeyBackupParameters {
			{memoryKiB = 0, passes = 1, parallelism = 1},
			{memoryKiB = 64, passes = 0, parallelism = 1},
			{memoryKiB = 64, passes = 1, parallelism = 0},
			{memoryKiB = 64, passes = 17, parallelism = 1},
			{memoryKiB = 256 * 1024 + 1, passes = 1, parallelism = 1},
			{memoryKiB = 256 * 1024, passes = 5, parallelism = 1},
			{memoryKiB = 64, passes = 1, parallelism = 5},
		}) {
		_, err := lockAccountKey(&privateKey, KAT_LOCK_PASSPHRASE, KAT_LOCKED_AT, parameters)
		testing.expect_value(t, err, KeyBackupError.BadParameters)
		// Refused by the numbers, before a key is made from the passphrase.
		locked := lockedWithCost(parameters)
		opened: common.IdentityPrivateKeyBytes
		err = openLockedAccountKey(locked, publicKey, KAT_LOCK_PASSPHRASE, &opened)
		testing.expect_value(t, err, KeyBackupError.BadContents)
		testing.expect_value(t, State_takeLockedKey(&state, locked), LockedKeyTaken.Refused)
	}
}

// No copy can be dated after the last second that there is, and the next one is the one after. So
// a copy with either end of the numbers as its date is none, also when the account key signed it.
@(test)
testALockedAccountKeyHasADateThatCanBeCounted :: proc(t: ^testing.T) {
	privateKey := katKey()
	publicKey := katPublicKey()
	state := State {
		config = {public_key = KAT_LOCKED_ACCOUNT_PUBLIC},
	}
	Case :: struct {
		lockedAt: u64,
		isValid:  bool,
	}
	for test in ([]Case{{0, false}, {1, true}, {max(u64) - 1, true}, {max(u64), false}}) {
		_, err := lockAccountKey(&privateKey, KAT_LOCK_PASSPHRASE, test.lockedAt, SMALL)
		testing.expect_value(t, err, test.isValid ? KeyBackupError.None : .BadContents)
		locked := decodeLocked(KAT_LOCKED_ACCOUNT_KEY_SMALL)
		endian.unchecked_put_u64le(locked[16:], test.lockedAt)
		accountTestSignLock(privateKey, &locked)
		isValid := lockedAccountKeyIsValid(locked, publicKey)
		testing.expectf(t, isValid == test.isValid, "%d: valid is %v", test.lockedAt, isValid)
		if !test.isValid {
			testing.expect_value(t, State_takeLockedKey(&state, locked), LockedKeyTaken.Refused)
		}
	}
}
