package key_seed

// key-seed: prints SQL that adds COUNT accounts, each with an identity key and a signed version 2
// encryption key bundle of its own, so dev/e2ee-signin-measure.sh can give a client a thousand
// real contacts without a thousand sign-ins. The private keys are thrown away: nobody can sign
// in as these accounts or read what is sealed to them. Only for a throwaway database.
//
//   odin run dev/tools/key-seed -- COUNT NICKNAME_PREFIX | psql ...
//
// The accounts are named PREFIX0001, PREFIX0002, and so on. It exits 1 when a key could not be
// made and 2 on a usage error.

import "../../../common"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

COUNT_MAX :: 9999

main :: proc() {
	count, countOK := 0, false
	if len(os.args) == 3 {
		count, countOK = strconv.parse_int(os.args[1], 10)
	}
	if !countOK || count < 1 || count > COUNT_MAX || !prefixIsPlain(os.args[2]) {
		fmt.eprintln("usage: key-seed COUNT NICKNAME_PREFIX (1 to 9999; a-z, 0-9 and -)")
		os.exit(2)
	}
	builder := strings.builder_make()
	defer strings.builder_destroy(&builder)
	strings.write_string(&builder, "BEGIN;\n")
	for index in 1 ..= count {
		if !writeAccount(&builder, fmt.tprintf("%s%04d", os.args[2], index)) {
			fmt.eprintln("could not make an account's keys")
			os.exit(1)
		}
		free_all(context.temp_allocator)
	}
	strings.write_string(&builder, "COMMIT;\n")
	fmt.print(strings.to_string(builder))
}

// The prefix goes into SQL as it is, so nothing but these characters may be in it.
prefixIsPlain :: proc(prefix: string) -> bool {
	if len(prefix) < 1 || len(prefix) > 24 {
		return false
	}
	for character in prefix {
		switch character {
		case 'a' ..= 'z', '0' ..= '9', '-':
		case:
			return false
		}
	}
	return true
}

writeAccount :: proc(builder: ^strings.Builder, nickname: string) -> bool {
	identityPrivateKey, _, identityOK := common.generateIdentityKeyPair()
	keyPair, keyOK := common.generateEncryptionKeyPair()
	seed, seedOK := common.generateKEMSeed()
	if !identityOK || !keyOK || !seedOK {
		return false
	}
	bundle, signErr := common.signEncryptionKeyBundleFromSeed(
		identityPrivateKey,
		keyPair.publicKey,
		seed,
		1_700_000_000,
	)
	if signErr != .None {
		return false
	}
	context.allocator = context.temp_allocator
	fmt.sbprintf(
		builder,
		"WITH u AS (INSERT INTO users (nickname, public_key) VALUES ('%s', '\\x%s') " +
		"RETURNING id) INSERT INTO user_encryption_keys (user_id, encryption_public_key, " +
		"created_at_unix, signature, kem_algorithm, kem_public_key) " +
		"SELECT id, '\\x%s', %d, '\\x%s', %d, '\\x%s' FROM u;\n",
		nickname,
		common.encodeBytesToHex(bundle.identityPublicKey[:]),
		common.encodeBytesToHex(bundle.encryptionPublicKey[:]),
		bundle.createdAt,
		common.encodeBytesToHex(bundle.signature[:]),
		int(bundle.kemAlgorithm),
		common.encodeBytesToHex(bundle.kemPublicKey[:]),
	)
	return true
}
