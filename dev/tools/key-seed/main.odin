package key_seed

// key-seed: prints SQL that adds COUNT accounts, each with an identity key and a signed version 3
// encryption key bundle of its own for the server with SERVER_KEY (its public key in hex, a
// client's pinned_server_public_key), so dev/e2ee-signin-measure.sh can give a client a thousand
// real contacts without a thousand sign-ins. The private keys are thrown away: nobody can sign in
// as these accounts or read what is sealed to them. Only for a throwaway database.
//
//   odin run dev/tools/key-seed -- COUNT NICKNAME_PREFIX SERVER_KEY | psql ...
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
	serverKey, serverKeyOK := common.IdentityPublicKeyBytes{}, false
	if len(os.args) == 4 {
		count, countOK = strconv.parse_int(os.args[1], 10)
		serverKey, serverKeyOK = common.identityPublicKeyFromHex(os.args[3])
	}
	if !countOK ||
	   count < 1 ||
	   count > COUNT_MAX ||
	   !prefixIsPlain(os.args[2]) ||
	   !serverKeyOK {
		fmt.eprintln(
			"usage: key-seed COUNT NICKNAME_PREFIX SERVER_KEY (1 to 9999; a-z, 0-9 and -; hex)",
		)
		os.exit(2)
	}
	builder := strings.builder_make()
	defer strings.builder_destroy(&builder)
	strings.write_string(&builder, "BEGIN;\n")
	for index in 1 ..= count {
		if !writeAccount(&builder, serverKey, fmt.tprintf("%s%04d", os.args[2], index)) {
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

writeAccount :: proc(
	builder: ^strings.Builder,
	serverKey: common.IdentityPublicKeyBytes,
	nickname: string,
) -> bool {
	identityPrivateKey, identityPublicKey, identityOK := common.generateIdentityKeyPair()
	keyPair, keyOK := common.generateEncryptionKeyPair()
	seed, seedOK := common.generateKEMSeed()
	if !identityOK || !keyOK || !seedOK {
		return false
	}
	bundle, signErr := common.signDeviceKeyBundleFromSeed(
		identityPrivateKey,
		identityPublicKey,
		{},
		serverKey,
		keyPair.publicKey,
		seed,
		1_700_000_000,
	)
	if signErr != .None {
		return false
	}
	context.allocator = context.temp_allocator
	accountKey := common.encodeBytesToHex(identityPublicKey[:])
	// Two statements: the trigger makes the account's device when the first one is done.
	fmt.sbprintf(
		builder,
		"INSERT INTO users (nickname, public_key) VALUES ('%s', '\\x%s');\n" +
		"INSERT INTO user_encryption_keys (device_id, user_id, encryption_public_key, " +
		"created_at_unix, signature, kem_algorithm, kem_public_key, bundle_version) " +
		"SELECT id, user_id, '\\x%s', %d, '\\x%s', %d, '\\x%s', %d FROM user_devices " +
		"WHERE device_key = '\\x%s';\n",
		nickname,
		accountKey,
		common.encodeBytesToHex(bundle.encryptionPublicKey[:]),
		bundle.createdAt,
		common.encodeBytesToHex(bundle.signed.signature[:]),
		int(bundle.kemAlgorithm),
		common.encodeBytesToHex(bundle.kemPublicKey[:]),
		int(common.KEY_BUNDLE_VERSION_DEVICE),
		accountKey,
	)
	return true
}
