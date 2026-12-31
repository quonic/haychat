package client

import "../common"
import "core:crypto"
import "core:crypto/argon2id"
import "core:crypto/chacha20poly1305"
import "core:encoding/endian"

// The account key locked with the account's passphrase (#86 MD6, docs/plan/
// 2026-12-24-multi-device.md 4.2), and the one place where HayChat makes a key from a passphrase.
// Only procedures on buffers. account_file.odin has the file that a locked key is in.
//
// Integers are little-endian, offsets in bytes:
//
//     0   1  version (1)
//     1   1  how the key is made from the passphrase: 1, argon2id version 0x13
//     2   2  zero
//     4   4  argon2id memory in KiB
//     8   4  argon2id passes
//    12   4  argon2id parallelism
//    16   8  lockedAt, Unix seconds, neither zero nor the greatest number
//    24  16  argon2id salt, random
//    40  24  XChaCha20-Poly1305 nonce, random
//    64  48  the account key's 32-byte seed, sealed, with the 16-byte tag
//   112  64  signature by the account key
//
// The passphrase is hashed as the UTF-8 bytes that were typed. The seal has the account's public
// key and bytes 0..63 as its associated data, and the signature covers the public key and bytes
// 0..111, each after a text of its own.
//
// The signature is there for the other computers of the account, which do not have the passphrase
// when they get a new copy: nobody without the account key can make one, so a server cannot hand
// them something that the passphrase does not open. lockedAt says which of two copies is the later
// one. A copy only takes the place of an older one, so nobody can bring back an old passphrase.
//
// A locked key is no secret in the way the key is, but whoever has it can try passphrases on their
// own computers for years. It goes nowhere but to the account's own computers and into its backups.

LOCKED_ACCOUNT_KEY_SIZE :: 176

// The last date that a copy can have. One more is no date, so that adding one never starts at
// zero again.
LOCKED_ACCOUNT_KEY_LAST_AT :: max(u64) - 1

@(private = "file")
LOCKED_ACCOUNT_KEY_VERSION :: 1
@(private = "file")
LOCKED_ACCOUNT_KEY_ARGON2ID :: 1
@(private = "file")
SALT_OFFSET :: 24
@(private = "file")
NONCE_OFFSET :: SALT_OFFSET + PASSPHRASE_SALT_SIZE
@(private = "file")
SEALED_OFFSET :: NONCE_OFFSET + chacha20poly1305.XIV_SIZE
@(private = "file")
TAG_OFFSET :: SEALED_OFFSET + size_of(common.IdentityPrivateKeyBytes)
@(private = "file")
SIGNATURE_OFFSET :: TAG_OFFSET + chacha20poly1305.TAG_SIZE
#assert(SIGNATURE_OFFSET + size_of(common.SignatureBytes) == LOCKED_ACCOUNT_KEY_SIZE)

@(private = "file")
LOCK_DOMAIN :: "haychat-account-lock-v1"
@(private = "file")
SIGNATURE_DOMAIN :: "haychat-account-lock-sig-v1"

// All zero is none.
LockedAccountKey :: distinct [LOCKED_ACCOUNT_KEY_SIZE]u8

// ── A key from a passphrase ──────────────────────────────────────

PASSPHRASE_SALT_SIZE :: 16
PASSPHRASE_KEY_SIZE :: chacha20poly1305.KEY_SIZE

// argon2id(passphrase, salt), version 0x13. Takes parameters.memoryKiB of memory, which argon2id
// wipes, and with KEY_BACKUP_ARGON2ID 0.12 s in a release build, 0.4 s in odin build's default one
// and 1.1 s with -debug: never call it on the UI thread. The caller wipes key.
passphraseDeriveKey :: proc(
	passphrase: string,
	parameters: KeyBackupParameters,
	salt: [PASSPHRASE_SALT_SIZE]u8,
	key: ^[PASSPHRASE_KEY_SIZE]u8,
) -> KeyBackupError {
	if !keyBackupParametersAreValid(parameters) {
		return .BadParameters
	}
	argon2 := argon2id.Parameters {
		memory_size = parameters.memoryKiB,
		passes      = parameters.passes,
		parallelism = parameters.parallelism,
	}
	salt := salt
	if argon2id.derive(&argon2, transmute([]u8)passphrase, salt[:], key[:]) != nil {
		return .OutOfMemory
	}
	return .None
}

// ── The locked key ───────────────────────────────────────────────

// What is random in a locked key. Never used twice.
AccountLockRandom :: struct {
	salt:  [PASSPHRASE_SALT_SIZE]u8,
	nonce: [chacha20poly1305.XIV_SIZE]u8,
}

// Locks the account key with a passphrase that keyBackupCheckPassphrase took. Slow
// (passphraseDeriveKey).
lockAccountKey :: proc(
	privateKey: ^common.IdentityPrivateKeyBytes,
	passphrase: string,
	lockedAt: u64,
	parameters: KeyBackupParameters,
) -> (
	locked: LockedAccountKey,
	err: KeyBackupError,
) {
	random: AccountLockRandom
	if !common.generateRandomBytes(random.salt[:]) || !common.generateRandomBytes(random.nonce[:]) {
		return {}, .NoRandomness
	}
	return lockAccountKeyWith(privateKey, passphrase, lockedAt, parameters, random)
}

// The same with a salt and a nonce that are given, for the test vectors.
lockAccountKeyWith :: proc(
	privateKey: ^common.IdentityPrivateKeyBytes,
	passphrase: string,
	lockedAt: u64,
	parameters: KeyBackupParameters,
	random: AccountLockRandom,
) -> (
	locked: LockedAccountKey,
	err: KeyBackupError,
) {
	random := random
	accountKey, keyOK := common.identityPublicKeyFromPrivateKey(privateKey^)
	if !keyOK || !lockedAtIsValid(lockedAt) {
		return {}, .BadContents
	}
	locked[0] = LOCKED_ACCOUNT_KEY_VERSION
	locked[1] = LOCKED_ACCOUNT_KEY_ARGON2ID
	endian.unchecked_put_u32le(locked[4:], parameters.memoryKiB)
	endian.unchecked_put_u32le(locked[8:], parameters.passes)
	endian.unchecked_put_u32le(locked[12:], parameters.parallelism)
	endian.unchecked_put_u64le(locked[16:], lockedAt)
	copy(locked[SALT_OFFSET:], random.salt[:])
	copy(locked[NONCE_OFFSET:], random.nonce[:])

	key: [PASSPHRASE_KEY_SIZE]u8
	defer crypto.zero_explicit(&key, size_of(key))
	if err = passphraseDeriveKey(passphrase, parameters, random.salt, &key); err != .None {
		return {}, err
	}
	ctx: chacha20poly1305.Context
	chacha20poly1305.init_xchacha(&ctx, key[:])
	defer chacha20poly1305.reset(&ctx)
	associated := lockedKeyAssociatedData(&locked, accountKey)
	chacha20poly1305.seal(
		&ctx,
		locked[SEALED_OFFSET:TAG_OFFSET],
		locked[TAG_OFFSET:SIGNATURE_OFFSET],
		random.nonce[:],
		associated[:],
		privateKey[:],
	)
	signed := lockedKeySignedBytes(&locked, accountKey)
	signature, signOK := common.signBytes(privateKey^, signed[:])
	if !signOK {
		return {}, .BadContents
	}
	copy(locked[SIGNATURE_OFFSET:], signature[:])
	return locked, .None
}

@(private = "file")
lockedAtIsValid :: proc(lockedAt: u64) -> bool {
	return lockedAt > 0 && lockedAt <= LOCKED_ACCOUNT_KEY_LAST_AT
}

// Whether locked is a locked key of this account that this version can open: the layout, the date,
// the cost of the passphrase, and the account key's signature. Says nothing about the passphrase.
lockedAccountKeyIsValid :: proc(
	locked: LockedAccountKey,
	accountKey: common.IdentityPublicKeyBytes,
) -> bool {
	locked := locked
	if locked[0] != LOCKED_ACCOUNT_KEY_VERSION ||
	   locked[1] != LOCKED_ACCOUNT_KEY_ARGON2ID ||
	   locked[2] != 0 ||
	   locked[3] != 0 ||
	   !lockedAtIsValid(LockedAccountKey_lockedAt(locked)) ||
	   !keyBackupParametersAreValid(LockedAccountKey_parameters(locked)) {
		return false
	}
	signature: common.SignatureBytes
	copy(signature[:], locked[SIGNATURE_OFFSET:])
	signed := lockedKeySignedBytes(&locked, accountKey)
	return common.verifySignature(accountKey, signed[:], signature)
}

// Opens a locked key of accountKey's. privateKey is set only when that worked, and the caller wipes
// it. WrongPassphrase is just that: the signature has told a damaged one before. Slow
// (passphraseDeriveKey).
openLockedAccountKey :: proc(
	locked: LockedAccountKey,
	accountKey: common.IdentityPublicKeyBytes,
	passphrase: string,
	privateKey: ^common.IdentityPrivateKeyBytes,
) -> KeyBackupError {
	locked := locked
	if !lockedAccountKeyIsValid(locked, accountKey) {
		return .BadContents
	}
	if len(passphrase) > KEY_BACKUP_PASSPHRASE_MAX_BYTES {
		return .WrongPassphrase
	}
	salt: [PASSPHRASE_SALT_SIZE]u8
	copy(salt[:], locked[SALT_OFFSET:])
	key: [PASSPHRASE_KEY_SIZE]u8
	defer crypto.zero_explicit(&key, size_of(key))
	passphraseDeriveKey(passphrase, LockedAccountKey_parameters(locked), salt, &key) or_return
	ctx: chacha20poly1305.Context
	chacha20poly1305.init_xchacha(&ctx, key[:])
	defer chacha20poly1305.reset(&ctx)
	opened: common.IdentityPrivateKeyBytes
	defer crypto.zero_explicit(&opened, size_of(opened))
	associated := lockedKeyAssociatedData(&locked, accountKey)
	if !chacha20poly1305.open(
		&ctx,
		opened[:],
		locked[NONCE_OFFSET:SEALED_OFFSET],
		associated[:],
		locked[SEALED_OFFSET:TAG_OFFSET],
		locked[TAG_OFFSET:SIGNATURE_OFFSET],
	) {
		return .WrongPassphrase
	}
	// Somebody with the account key could have locked another one with it.
	publicKey, ok := common.identityPublicKeyFromPrivateKey(opened)
	if !ok || publicKey != accountKey {
		return .BadContents
	}
	privateKey^ = opened
	return .None
}

// When it was locked, Unix seconds: the later of two copies is the one with the passphrase that
// counts.
LockedAccountKey_lockedAt :: proc(locked: LockedAccountKey) -> u64 {
	locked := locked
	return endian.unchecked_get_u64le(locked[16:])
}

@(private = "file")
LockedAccountKey_parameters :: proc(locked: LockedAccountKey) -> KeyBackupParameters {
	locked := locked
	return {
		memoryKiB = endian.unchecked_get_u32le(locked[4:]),
		passes = endian.unchecked_get_u32le(locked[8:]),
		parallelism = endian.unchecked_get_u32le(locked[12:]),
	}
}

@(private = "file")
lockedKeyAssociatedData :: proc(
	locked: ^LockedAccountKey,
	accountKey: common.IdentityPublicKeyBytes,
) -> (
	data: [len(LOCK_DOMAIN) + size_of(common.IdentityPublicKeyBytes) + SEALED_OFFSET]u8,
) {
	accountKey := accountKey
	copy(data[:], LOCK_DOMAIN)
	copy(data[len(LOCK_DOMAIN):], accountKey[:])
	copy(data[len(LOCK_DOMAIN) + len(accountKey):], locked[:SEALED_OFFSET])
	return
}

@(private = "file")
lockedKeySignedBytes :: proc(
	locked: ^LockedAccountKey,
	accountKey: common.IdentityPublicKeyBytes,
) -> (
	data: [len(SIGNATURE_DOMAIN) + size_of(common.IdentityPublicKeyBytes) + SIGNATURE_OFFSET]u8,
) {
	accountKey := accountKey
	copy(data[:], SIGNATURE_DOMAIN)
	copy(data[len(SIGNATURE_DOMAIN):], accountKey[:])
	copy(data[len(SIGNATURE_DOMAIN) + len(accountKey):], locked[:SIGNATURE_OFFSET])
	return
}
