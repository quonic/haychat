package client

import "../common"
import "core:crypto/argon2id"
import "core:encoding/endian"
import "core:encoding/hex"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:testing"

// The key backup file format (#84, key_backup.odin). The KAT_* values come from an independent
// implementation, dev/tools/e2ee-vectors.py.

@(private = "file")
KAT_PASSPHRASE :: "correct horse bättery staple"

@(private = "file")
KAT_KEY_BACKUP_KEY :: "69840a3136b5385d6f13d544a4ff0e0cc7762a5c07736ce8da8b8227ef4d8886"
@(private = "file")
KAT_KEY_BACKUP_NO_STORES ::
	"48434b455942414b0100000040000000020000000200000008d16bd1c59e23010b0051fa519bf679" +
	"e2f3feda7e1c9cc9d4e6970ea72fcb2bea2a05454c582eaea8054cee2cbda6f254d71cb543ff404e" +
	"2b3d5b24ff501089753d079aea9a578263b32d113b624131b55623fdc6c2611a38428e996570ecbe" +
	"435ffde973de5258c9858ce29db719e2848bbb0793744bb3c48159e24675c15fa40cc34e8006850e" +
	"608088e40af835af1ad1794e60f04d727ff10567cebfcd16c051b1342364ec67efca75e1d95231af" +
	"1ca2cfe2fe992862014a52737beacea5a811b24eac50899c79076c0ae15f8c7f5e44f1477de6c2e9" +
	"828c5d78f611ed3fca7e64aaa022f68f27c687601ddd13ea278a5d9596e2c467470d7ee786623063" +
	"69a02a0729bd8fb95fd40e9ebccba222d461d16cb67fedae8a267c40aa7cd7b21f50ee5c67379734" +
	"1bd14ee41d47fb7af881c3223985136c9e0def562d8639a20ea0e3991334d05f7d29dd81e795"
@(private = "file")
KAT_KEY_BACKUP_WITH_STORE ::
	"48434b455942414b010000002000000001000000010000003d5b4956fae475bd834c2c4d913f1a67" +
	"3df203f6276f559223c5042c84e24e227dc2ff95275545c9e396ed72303277e6834b0f659266a4ef" +
	"ebafaa1796a8ca95eeddddb415807b6ba2de0dbfe1b822748d7401eb7b9626a2215282b544dcdd06" +
	"28c858f7415b30bf02b12db79e586befd781f7ac6f935f50262f0a372f0f4278049394327f156232" +
	"935346047cdf202c09ff2217e92af1aa742cba08959dfac27cbe6b8d4e86502d4fbc55b34368e29d" +
	"2246aa0d73dc3f8ba090ef4c2a5147eea85775f25a93cba918b57472a4bec5c841bde4706e2fe3f4" +
	"2095339303d7d3b5292a8c6b8dc8596a30c687d92bd2f303a9083e735562c5cc0eec4bc050a12d8a" +
	"5e081de79d808f5a4131e46539ef882ae9139f570b74f4946e781de1b1f1a514d3f4414be24268e4" +
	"d4d34b0d78b03c7ceeb781a75d374457a10c72f57a1f853827f93ddb17589a3a1dc21c0461c8bfd6" +
	"e77dde56b469a7dabc43f3c92fd51aa2dc80274e6bd986ee73147f1ac1fee074302c870a624bc408" +
	"0d600896368f6b9b8932e0237205cec8afa9abdf5925ea24ed2476691c722d61c6b236b6a4dc6764" +
	"640be3d4212deba978edf8b113ca94f36cc86c59bd2ac156edf82fa8dfaf483cc45df0acd2c04238" +
	"98ce5b81cbe21f34f2db7ddd3f429d724e10f0db617d8fb6d7a19f0c38c2714b849eec8f6aa2d3bd" +
	"0b7636e3ff9bf6dbe46a1e0914c15ea62c73fe1d23b78e07013c399c275c1677ca3c421e069cbaca" +
	"0f1efddca9d2647040c7a54db2ded7d3d7829d3f19bd7b5bfc007b16b13676b413529262dd5f6ea0" +
	"c9b9660f626f98cf86ba2340aa643c378e476e4d2c56ac49d97996e63f941f815363c6e22efc7036" +
	"893c0b38c65771a3dd24b8bb5a9c5d82c669d9c01e82823ef52736e0638a5d955660afe8bb4ce30d" +
	"d50547db7792829bf39f3e64db6e2f4d7cbec3c438f2c6ea7ed331e2c846ebd7f7cb134df33b7301" +
	"e94181d4078a78df158536e5ba75e0628c83d5d29fcc38081e4414814bb1d6888afcbb008293f4da" +
	"14ccdb69b8ebab7da95af77063e21ca6b03497ac0b755dc870d603eeb8a27a7678f77a7f02cbf04c" +
	"5a124fa6284eef16526e80f2e54b8b4338f817458e3b41cd5a203aac4bec756b4f3381147fa60e31" +
	"a0f7abf5c67084e8567ad281d123a21f6310ee2aaefad654b727d93a2d4f463a5ee556fc81649fdd" +
	"7f8f7a5d422c0660eb8de0c63b9629ba735c402f21d8c35985f77611f40981e2e8a6ce9925b0f081" +
	"8c8b52ba1147a9950933322ec3af5b5375ca751d0db8cea5f3e057726bf4f862c0968698d79f8318"

// Version 2, without messages, version 3, which has the account's computers, and version 4, which
// has the account key only locked. The two above are version 1. HayChat opens them all, and writes
// version 4.
@(private = "file")
KAT_KEY_BACKUP_2 ::
	"48434b455942414b02000000200000000100000001000000c900e9a2de942a2dac86c18d351bc074" +
	"fad8ab63cf77c6197616db52b4fc45dac127fcfde0048844270100002d4ec98332301459f2c74df4" +
	"5077e24080a4a730b69a8a95dc1669e73f6555281b7dbaf49ff59537e7a263c6e4fd9cae61212d77" +
	"d2dd46736d5597a1fdc2515fa72664758582e2aed311d364742310b31fe08c7586fac3ad0ab26580" +
	"ffccaac393fc96dc7f007a9814245934a2233845ec7c3ac3998b8d98f659e86c8d14d54afe24fcbf" +
	"340f523e77621f70bdeec0ed25c6c06b201d7681a4c0f9265688a93fa5e13156d807e1f22655eaae" +
	"21479cc7b67379342604b32e144fcdc2cc74cb0e86b39b5aadd2d65eeda049ad20d94aeb3dfa1a9b" +
	"ab996c496a0627b0eb720af2b61c2e4c580f7f9d6203d2c55a3d16eb0b11c00921915e96781c5b2d" +
	"b335aeddb38c989a46eb95193582742b195b5f287746a2de13c1fd8afeb02e541eb1f34ffd64857c" +
	"883267"

@(private = "file")
KAT_KEY_BACKUP_3 ::
	"48434b455942414b03000000200000000100000001000000a61008cd2c17636c0e3f1a4d6d3132ff" +
	"14f1a200828033eb75bc30fb58308334261118dcc568b633d10200000d71fff3a515818a6e3abc38" +
	"07a311243a3f8a84d92f31fb20cbbb8fae1a690d5b422287d189fcdf9a0f02505a2f5d4d0ecc9d2f" +
	"83bff0846f67474cf3f7b75106f560bfe58a46663a9bc078011ab1d31ab5b4b0b9c2fdbd50666191" +
	"0156e59a37988d729cd5e344fc37ff15d6fb803f951dfac973a498c1d6be10f2ba2cb82f79ea3d18" +
	"78b49ab5d260d4502794aa1502f7e0a9c4ad194cb04896db6da0400a645a47033aeb20bf32b559d7" +
	"855b5e28e45019c3938aaf5006a9e1fa62b853ea1129b4fd076416fbf5058695e0002885eee010f1" +
	"1544f757f183f8dc2f732e3d82e611b48fbe1cd701dc89b3ea772cbe1e854fb2faac494522d16a3b" +
	"4fc1f15e48f3b8f8c119ebc867d6486c8530f1f713721b866bd16f221a71667a54ac5dff6888e918" +
	"3c0b8cfa0ec383aab904017183be9c81b760c3e028b667f46af7c16b24a079639b0042a1863e4b69" +
	"e9a062a043fde8067497d3833ccf3fbc626f4d4083c563b905eb1eebc5fcd325da9176318f287554" +
	"84d72535239975607bca05191e16e4a4b06c20ba70c9e76e05a077d185d55b1a47088f064746767b" +
	"f2673c38be937ce05112c36f5b153a72e734d7e83a2e299ab1b93bcaadced5dd7ebd29dafe562318" +
	"b293f526a45658e36b29ee300406f31837aa12f4bc5857be84e2ebc00e3d547c70daef5806368d44" +
	"6ec714bfa595fdba9b38da02293e04705620f2655767d0bd17b499d85bf3d9e71e0e7267ba872415" +
	"ce6f972556d4416f994fc26ba4eb3872df5d9ade902ae4810ebf1fe1d367a78454672e01888d0ce0" +
	"86a03542f90dbaba9a9013eda14f10e73ae988a10190695f2288e7aa345ef54b4d8da3918367153f" +
	"074327148673ccde3d32d336468fa812ee9f918ea086b52c501b937af37cef73b7c999bd7bf355fd" +
	"9af5fd2b6d8141be38cf7492aa2706e48f29f0b3906ba12f87408a7feb9bddfcf56ef85cc2a5c9a2" +
	"360cf018b42cac5ce273e84841e7370460bf4b1e2f025ba9d89e07aa39"

@(private = "file")
KAT_KEY_BACKUP_4 ::
	"48434b455942414b040000002000000001000000010000004e203cacf0712e1ab6730e3070d4060a" +
	"2fcab09c0c8786e9d4c2cf7fc16e1ebe7ed708b5241f282c91030000bb92f583c922a748aecce542" +
	"fb3cabb20ae565954c3aba7974059c8a6345558d80aba2404e8b818d1ec9ebb7ee481569a0262ed3" +
	"fca950dc9d2f6617494c8aa792864989599052c480fd2212963702194fdd786041844f8c744a20d4" +
	"d0c29f90875710f4c0ea5203ea139f24a5cbedbd6864bad64cd6be49adfd61af28587acf16e2768c" +
	"702fb24e09e62b7fdf4e216a954644799eb882704e067b227240efc57037fdc9d078d0c31002a298" +
	"a7841d526baed73af7d6b0756280516bb144ae246da8305bbb327d5c2f8d585445f61b85767347a6" +
	"8e11be04e1cc210e61e6f9ac261c1397528384f6b07d9c46080d77f1fb2a095824c7e1efd2b699d4" +
	"cb07b5c61ebf0adda413e9d31e900fcfd3392c1c8290c6361577fb57a88dbe3cf2adfd009ddf990a" +
	"759af5372567671543fadb07a4895d54c75471c8203f446bf80fb7e50c35183df53b4ca0f0d3d391" +
	"c56f6de70d91941d3b40b003b91cbfe63582cc163a967f1cb538a1bb7e220db8cec1dd177290368a" +
	"c76b6d023f4dd8d2c63a600fc0a603b589a910f9343deb3915d70b7fe2b2b277d4d7fb991091a070" +
	"6d6408e1023afced22fae3baedaccfc112fe611a4d3b36107ab778e6c273b34dd13188892af91a21" +
	"5967af3e6006ba04442b738a48cb9f77d2b23ecb4456c701954b5e3f1655d084dd037393600e9489" +
	"74bbce12ffe31b258ce01860a3c54e3ec13d19b0071b710034ebccc4d2b6fe217b46e86c48573ef2" +
	"4f6a49ab46512b6f1838737a87b33b245f8ec626d22a5742f5a872c34f293aee220477bcca8f9c0c" +
	"5265b7e0208784a3630bd72aea905aff9e9ae46d582e89d3b5b7af0d26f3dc4f9c04e0093e8b01c5" +
	"ffce9db7d1377dc6824a4f20d1bbeae880a881438a3e74e060e5e1ca15d3449687e4620006d06bc4" +
	"63020b8b0885a6ce7226e3d323a9497ef23eea88e36f376a353b8e12b975943f01db8596a7684789" +
	"1b2f29917fd79044acf34a7519d602894729e67be0bbb4f4c34ae81f2b0df7607e5e925b080c0167" +
	"3259ae471e75afa370c1afd5e47c66441a19003b97a071153b8f7d3dcc5ee317f0a48c4b6e0939a9" +
	"6b83dfb5b05985ed736ad1c732d2b51cfb03f38a2ec8437eab3653191b6103013f934a09a2e92118" +
	"a7f7e38f8fa5b2eedb51abc57e3f09731d67445e75ea9d50254165be548046840a7af2d7f10fed46" +
	"f7867763fbc34376444587fde7aa6baef67b3977771c1c8234566e47bd2fae6148db1d2fffa5a294" +
	"205e4e2fa2b82affef823a04cc328c00db849ef006"

// Cheap parameters, so that a test may seal and open many files.
@(private = "file")
TEST_PARAMETERS :: KeyBackupParameters {
	memoryKiB   = 16,
	passes      = 1,
	parallelism = 1,
}

@(private = "file")
TEST_PASSPHRASE :: "a test passphrase"

@(private = "file")
decodeKAT :: proc(text: string) -> []u8 {
	data, err := hex.decode(transmute([]u8)text)
	assert(err == nil, "expected valid hex in a vector")
	return data
}

// The label's SHA-256, as label_bytes in e2ee-vectors.py.
@(private = "file")
testLabelBytes :: proc(label: string) -> [32]u8 {
	return cast([32]u8)common.hashBytes(transmute([]u8)label)
}

// Locks contents' account key, with which a backup of the newest version is written.
keyBackupTestLock :: proc(contents: ^KeyBackupContents, passphrase: string) {
	err: KeyBackupError
	contents.lockedKey, err = lockAccountKey(
		&contents.identityPrivateKey,
		passphrase,
		1_763_078_400,
		TEST_PARAMETERS,
	)
	assert(err == .None, fmt.tprintf("expected the account key locked, got %v", err))
}

// A filled backup: two servers, one pinned, and the pinned one's key store with a verified pin,
// a room head, an encrypted conversation and one room chain. Free with KeyBackupContents_deinit.
testKeyBackupContents :: proc() -> (contents: KeyBackupContents) {
	contents.identityPrivateKey = cast(common.IdentityPrivateKeyBytes)testLabelBytes("identity")
	contents.accountKey, _ = common.identityPublicKeyFromPrivateKey(contents.identityPrivateKey)
	keyBackupTestLock(&contents, TEST_PASSPHRASE)
	contents.encryptionPrivateKey = cast(common.EncryptionPrivateKeyBytes)testLabelBytes("x25519")
	seedD := testLabelBytes("seed d")
	seedZ := testLabelBytes("seed z")
	copy(contents.kemSeed[:32], seedD[:])
	copy(contents.kemSeed[32:], seedZ[:])
	contents.encryptionKeyCreatedAt = 1_763_078_400
	contents.createdAt = 1_766_534_400
	contents.displayName = strings.clone("Alice")
	serverKey := cast(common.IdentityPublicKeyBytes)testLabelBytes("server")
	append(
		&contents.servers,
		KeyBackupServer {
			name = strings.clone("Home"),
			shortName = strings.clone("Ho"),
			host = strings.clone("chat.example.org"),
			port = 12345,
			displayName = strings.clone("Alice at home"),
			pinned = true,
			pinnedKey = serverKey,
		},
		KeyBackupServer {
			name = strings.clone("Never joined"),
			shortName = strings.clone("NJ"),
			host = strings.clone("192.0.2.7"),
			port = 4000,
			displayName = strings.clone(""),
		},
	)
	store := KeyStore {
		loaded          = true,
		writable        = true,
		serverPublicKey = serverKey,
	}
	KeyStore_setPin(
		&store,
		testKeyPin(
			common.UserKeyBundle {
				userId = 2,
				identityPublicKey = cast(common.IdentityPublicKeyBytes)testLabelBytes("bob"),
				encryptionPublicKey = cast(common.EncryptionPublicKeyBytes)testLabelBytes("bob x"),
				createdAt = 1_763_000_000,
				kemAlgorithm = .MLKEM768,
			},
			verified = true,
		),
	)
	KeyStore_setRoomHead(&store, 5, {version = 3, hash = testLabelBytes("head")})
	KeyStore_markConversationEncrypted(&store, 2)
	KeyStore_addRoomChain(
		&store,
		KeyStoreRoomChain {
			roomID = 5,
			epoch = 3,
			senderUserID = 2,
			chainID = {0 = 1, 15 = 3},
			chainKey = cast(common.ChainKey)testLabelBytes("chain"),
		},
	)
	append(&contents.stores, store)

	// A second computer of the account wrote it, and had another encryption key before.
	accountKey := contents.accountKey
	contents.device = cast(common.DevicePublicKeyBytes)testLabelBytes("laptop")
	append(
		&contents.olderKeys,
		KeyBackupOlderKey {
			privateKey = cast(common.EncryptionPrivateKeyBytes)testLabelBytes("older x25519"),
			kemSeed = contents.kemSeed,
			createdAt = 1_763_000_000,
		},
	)
	entries: [dynamic]common.DeviceEntry
	defer delete(entries)
	common.addDevice(&entries, common.DevicePublicKeyBytes(accountKey), 1_763_000_000)
	common.addDevice(&entries, contents.device, 1_763_078_400)
	list: [common.DEVICE_LIST_MAX_BYTES]u8
	size, err := common.signDeviceList(
		contents.identityPrivateKey,
		1_763_078_400,
		entries[:],
		list[:],
	)
	assert(err == .None, fmt.tprintf("expected a device list, got %v", err))
	append(&contents.deviceLists, slice.clone(list[:size]))
	append(
		&contents.devices,
		KeyBackupDevice{common.DevicePublicKeyBytes(accountKey), strings.clone("Desktop"), 0},
		KeyBackupDevice{contents.device, strings.clone(""), 1_763_078_500},
	)
	return
}

@(private = "file")
testSealedFile :: proc(contents: ^KeyBackupContents) -> []u8 {
	header, headerErr := keyBackupNewHeader(TEST_PARAMETERS)
	assert(headerErr == .None, "expected a random header")
	file, err := keyBackupSeal(contents, TEST_PASSPHRASE, header)
	assert(err == .None, fmt.tprintf("expected the backup to seal, got %v", err))
	return file
}

// Opens a file that must not open, and expects nothing to be left in contents.
@(private = "file")
testOpenError :: proc(file: []u8, passphrase := TEST_PASSPHRASE) -> KeyBackupError {
	contents: KeyBackupContents
	err := keyBackupOpen(file, passphrase, &contents)
	assert(err != .None, "expected the file not to open")
	assert(
		contents.identityPrivateKey == {} && contents.servers == nil && contents.stores == nil,
		"expected a failed open to leave nothing behind",
	)
	return err
}

// RFC 9106, section 5.3: core's argon2id against the RFC's own vector.
@(test)
testKeyBackupArgon2idRFC9106 :: proc(t: ^testing.T) {
	password, secret, ad, salt: [32]u8
	slice.fill(password[:], 0x01)
	slice.fill(salt[:16], 0x02)
	slice.fill(secret[:8], 0x03)
	slice.fill(ad[:12], 0x04)
	parameters := argon2id.Parameters {
		memory_size = 32,
		passes      = 3,
		parallelism = 4,
	}
	tag: [32]u8
	err := argon2id.derive(&parameters, password[:], salt[:16], tag[:], secret[:8], ad[:12])
	testing.expect_value(t, err, nil)
	expected := decodeKAT("0d640df58d78766c08c037a34a8b53c9d01ef0452d75b65eb52520e96b01e659")
	defer delete(expected)
	testing.expect(t, slice.equal(tag[:], expected), "expected RFC 9106's argon2id tag")
}

// The key of a new file: argon2id with 64 MiB, 3 passes, 1 lane.
@(test)
testKeyBackupKeyVector :: proc(t: ^testing.T) {
	testing.expect_value(
		t,
		KEY_BACKUP_ARGON2ID,
		KeyBackupParameters{memoryKiB = 65536, passes = 3, parallelism = 1},
	)
	header := KeyBackupHeader {
		parameters = KEY_BACKUP_ARGON2ID,
	}
	salt := testLabelBytes("haychat-key-backup-test-1-salt")
	copy(header.salt[:], salt[:])
	key: [KEY_BACKUP_KEY_SIZE]u8
	err := passphraseDeriveKey(KAT_PASSPHRASE, header.parameters, header.salt, &key)
	testing.expect_value(t, err, KeyBackupError.None)
	expected := decodeKAT(KAT_KEY_BACKUP_KEY)
	defer delete(expected)
	testing.expect(t, slice.equal(key[:], expected), "expected the vector's key")
}

// The independent implementation's files open, and sealing the same contents with a version 4
// file's header gives the same bytes. What a version before that had can only be sealed again once
// its account key is locked.
@(test)
testKeyBackupFileVector :: proc(t: ^testing.T) {
	vectors := []string {
		KAT_KEY_BACKUP_NO_STORES,
		KAT_KEY_BACKUP_2,
		KAT_KEY_BACKUP_3,
		KAT_KEY_BACKUP_4,
	}
	for vector, index in vectors {
		file := decodeKAT(vector)
		defer delete(file)
		contents: KeyBackupContents
		defer KeyBackupContents_deinit(&contents)
		testing.expect_value(
			t,
			keyBackupOpen(file, KAT_PASSPHRASE, &contents),
			KeyBackupError.None,
		)
		testKeyBackupExpectVector(t, &contents)
		testing.expect(t, !contents.messages.present, "expected no messages")

		header, headerErr := keyBackupReadHeader(file)
		testing.expect_value(t, headerErr, KeyBackupError.None)
		testing.expect_value(t, header.version, u32(index + 1))
		isNewest := header.version == KEY_BACKUP_VERSION
		testing.expect_value(t, contents.lockedKey != {}, isNewest)
		sealed, sealErr := keyBackupSeal(&contents, KAT_PASSPHRASE, header)
		defer delete(sealed)
		testing.expect_value(t, sealErr, isNewest ? KeyBackupError.None : .NoIdentity)
		if isNewest {
			testing.expect(t, slice.equal(sealed, file), "expected the vector's bytes")
		}
	}
}

// The newest vector's contents. The caller frees them.
testKeyBackupOpenNewestVector :: proc(contents: ^KeyBackupContents) {
	file := decodeKAT(KAT_KEY_BACKUP_4)
	defer delete(file)
	err := keyBackupOpen(file, KAT_PASSPHRASE, contents)
	assert(err == .None, fmt.tprintf("expected the vector to open, got %v", err))
}

// The phone wrote the newest vector: a key of its own from before, the account's list, and a
// name for the other computer. An older file was written by the account's only one.
@(test)
testKeyBackupDevicesVector :: proc(t: ^testing.T) {
	DAY :: 86_400
	CREATED_AT :: 1_763_078_400
	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	testKeyBackupOpenNewestVector(&contents)
	accountKey, _ := common.identityPublicKeyFromPrivateKey(contents.identityPrivateKey)
	phoneSeed := testLabelBytes("haychat-key-backup-test-phone")
	phone, _ := common.identityPublicKeyFromPrivateKey(common.IdentityPrivateKeyBytes(phoneSeed))
	testing.expect_value(t, contents.device, common.DevicePublicKeyBytes(phone))
	if testing.expect_value(t, len(contents.olderKeys), 1) {
		older := contents.olderKeys[0]
		privateKey := testLabelBytes("haychat-key-backup-test-older-encryption")
		kemD := testLabelBytes("haychat-key-backup-test-older-kem-d")
		kemZ := testLabelBytes("haychat-key-backup-test-older-kem-z")
		testing.expect(t, slice.equal(older.privateKey[:], privateKey[:]))
		testing.expect(t, slice.equal(older.kemSeed[:32], kemD[:]))
		testing.expect(t, slice.equal(older.kemSeed[32:], kemZ[:]))
		testing.expect_value(t, older.createdAt, CREATED_AT - DAY)
	}
	if testing.expect_value(t, len(contents.deviceLists), 1) {
		entries: [common.DEVICES_EVER_MAX]common.DeviceEntry
		list, err := common.verifyDeviceList(contents.deviceLists[0], accountKey, entries[:])
		testing.expect_value(t, err, common.DeviceListError.None)
		testing.expect_value(t, list.createdAt, CREATED_AT + DAY)
		testing.expect_value(t, len(list.entries), 2)
	}
	if testing.expect_value(t, len(contents.devices), 2) {
		first, second := contents.devices[0], contents.devices[1]
		testing.expect_value(t, first.deviceKey, common.DevicePublicKeyBytes(accountKey))
		testing.expect_value(t, first.name, "Desktop Å")
		testing.expect_value(t, second.deviceKey, contents.device)
		testing.expect_value(t, second.name, "")
		testing.expect_value(t, first.lockedAt, 0)
		testing.expect_value(t, second.lockedAt, CREATED_AT + DAY + 1)
	}

	file := decodeKAT(KAT_KEY_BACKUP_2)
	defer delete(file)
	older: KeyBackupContents
	defer KeyBackupContents_deinit(&older)
	testing.expect_value(t, keyBackupOpen(file, KAT_PASSPHRASE, &older), KeyBackupError.None)
	testing.expect_value(t, older.device, common.DevicePublicKeyBytes(accountKey))
	testing.expect_value(t, len(older.deviceLists) + len(older.olderKeys) + len(older.devices), 0)
}

// The contents of the vectors without a key store.
testKeyBackupExpectVector :: proc(t: ^testing.T, contents: ^KeyBackupContents) {
	identity := testLabelBytes("haychat-key-backup-test-identity")
	encryption := testLabelBytes("haychat-key-backup-test-encryption")
	kemD := testLabelBytes("haychat-key-backup-test-kem-d")
	kemZ := testLabelBytes("haychat-key-backup-test-kem-z")
	testing.expect(t, slice.equal(contents.identityPrivateKey[:], identity[:]))
	testing.expect(t, slice.equal(contents.encryptionPrivateKey[:], encryption[:]))
	testing.expect(t, slice.equal(contents.kemSeed[:32], kemD[:]))
	testing.expect(t, slice.equal(contents.kemSeed[32:], kemZ[:]))
	testing.expect_value(t, contents.encryptionKeyCreatedAt, 1_763_078_400)
	testing.expect_value(t, contents.createdAt, 1_766_534_400)
	testing.expect_value(t, contents.displayName, "Alice Å")
	testing.expect_value(t, len(contents.stores), 0)
	if testing.expect_value(t, len(contents.servers), 2) {
		home, other := contents.servers[0], contents.servers[1]
		testing.expect_value(t, home.name, "Home")
		testing.expect_value(t, home.shortName, "Ho")
		testing.expect_value(t, home.host, "chat.example.org")
		testing.expect_value(t, home.port, 12345)
		testing.expect_value(t, home.displayName, "Alice at home")
		testing.expect(t, home.pinned, "expected the first server's pin")
		testing.expect_value(t, other.name, "Never joined")
		testing.expect_value(t, other.port, 4000)
		testing.expect(t, !other.pinned, "expected no pin for the second server")
	}
}

@(test)
testKeyBackupStoreVector :: proc(t: ^testing.T) {
	file := decodeKAT(KAT_KEY_BACKUP_WITH_STORE)
	defer delete(file)
	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	testing.expect_value(t, keyBackupOpen(file, KAT_PASSPHRASE, &contents), KeyBackupError.None)
	if !testing.expect_value(t, len(contents.stores), 1) {
		return
	}
	store := &contents.stores[0]
	testing.expect_value(t, store.serverPublicKey, contents.servers[0].pinnedKey)
	pin, pinned := KeyStore_pin(store, 2)
	testing.expect(t, pinned && pin.verified, "expected user 2 pinned and verified")
	testing.expect_value(t, KeyStore_roomHead(store^, 5).version, 3)
	testing.expect(t, KeyStore_conversationEncrypted(store^, 2), "expected the no-downgrade flag")
}

@(test)
testKeyBackupRoundTrip :: proc(t: ^testing.T) {
	made := testKeyBackupContents()
	defer KeyBackupContents_deinit(&made)
	file := testSealedFile(&made)
	defer delete(file)
	opened: KeyBackupContents
	defer KeyBackupContents_deinit(&opened)
	testing.expect_value(t, keyBackupOpen(file, TEST_PASSPHRASE, &opened), KeyBackupError.None)

	testing.expect(t, opened.identityPrivateKey == made.identityPrivateKey, "identity key")
	testing.expect(t, opened.encryptionPrivateKey == made.encryptionPrivateKey, "X25519 key")
	testing.expect(t, opened.kemSeed == made.kemSeed, "ML-KEM seed")
	testing.expect_value(t, opened.encryptionKeyCreatedAt, made.encryptionKeyCreatedAt)
	testing.expect_value(t, opened.createdAt, made.createdAt)
	testing.expect_value(t, opened.displayName, made.displayName)
	testing.expect_value(t, len(opened.servers), 2)
	for server, index in opened.servers {
		testing.expect_value(t, server, made.servers[index])
	}
	testing.expect_value(t, len(opened.stores), 1)
	before, after := &made.stores[0], &opened.stores[0]
	testing.expect_value(t, after.serverPublicKey, before.serverPublicKey)
	testing.expect(t, after.writable, "expected a usable key store")
	testing.expect_value(t, len(after.pins), 1)
	testing.expect_value(t, after.pins[0].verified, true)
	testing.expect_value(t, testKeyPinText(&after.pins[0]), testKeyPinText(&before.pins[0]))
	testing.expect_value(t, KeyStore_roomHead(after^, 5), KeyStore_roomHead(before^, 5))
	testing.expect(t, KeyStore_conversationEncrypted(after^, 2), "expected the no-downgrade flag")

	testing.expect_value(t, opened.device, made.device)
	testing.expect(t, slice.equal(opened.olderKeys[:], made.olderKeys[:]), "older keys")
	testing.expect(t, slice.equal(opened.devices[:], made.devices[:]), "computers")
	testing.expect_value(t, len(opened.deviceLists), 1)
	testing.expect(t, slice.equal(opened.deviceLists[0], made.deviceLists[0]), "device list")
}

// The received-chain cache never enters a backup, in the plaintext or after an import.
@(test)
testKeyBackupLeavesOutRoomChains :: proc(t: ^testing.T) {
	made := testKeyBackupContents()
	defer KeyBackupContents_deinit(&made)
	testing.expect_value(t, len(made.stores[0].roomChains), 1)
	plaintext: [dynamic]u8
	defer delete(plaintext)
	testing.expect_value(t, keyBackupEncodeContents(&plaintext, &made), KeyBackupError.None)
	chainKey := made.stores[0].roomChains[0].chainKey
	chainKeyHex := common.encodeBytesToHex(chainKey[:])
	defer delete(chainKeyHex)
	testing.expect(
		t,
		!strings.contains(string(plaintext[:]), chainKeyHex),
		"expected no chain key in the plaintext",
	)
	testing.expect_value(t, len(made.stores[0].roomChains), 1)

	// A file that carries chains anyway (another build wrote it) imports without them.
	storeBytes, encoded := keyStoreEncode(made.stores[0])
	defer delete(storeBytes)
	testing.expect(t, encoded, "expected the key store to encode")
	withChains: [dynamic]u8
	defer delete(withChains)
	storesAt := len(plaintext) - testStoreEntryLength(plaintext[:], made.stores[0])
	append(&withChains, ..plaintext[:storesAt])
	append(&withChains, ..made.stores[0].serverPublicKey[:])
	length: [4]u8
	endian.unchecked_put_u32le(length[:], u32(len(storeBytes)))
	append(&withChains, ..length[:])
	append(&withChains, ..storeBytes)
	append(&withChains, ..plaintext[len(plaintext) - 1 - testDevicesLength(made):])
	opened: KeyBackupContents
	defer KeyBackupContents_deinit(&opened)
	testing.expect_value(t, keyBackupDecodeContents(withChains[:], &opened), KeyBackupError.None)
	testing.expect_value(t, len(opened.stores), 1)
	testing.expect_value(t, len(opened.stores[0].roomChains), 0)
}

// The bytes of contents' computers in the plaintext.
@(private = "file")
testDevicesLength :: proc(contents: KeyBackupContents) -> int {
	length := 32 + 4 + (32 + 64 + 8) * len(contents.olderKeys) + 1 + 2
	for list in contents.deviceLists {
		length += 2 + len(list)
	}
	for device in contents.devices {
		length += 32 + 2 + len(device.name) + 8
	}
	return length
}

// The bytes from the last key store to the end of plaintext, whose last byte says whether there are
// messages.
@(private = "file")
testStoreEntryLength :: proc(plaintext: []u8, store: KeyStore) -> int {
	key := store.serverPublicKey
	at := strings.last_index(string(plaintext), string(key[:]))
	assert(at > 0, "expected the store's server key in the plaintext")
	return len(plaintext) - at
}

@(test)
testKeyBackupWrongPassphrase :: proc(t: ^testing.T) {
	made := testKeyBackupContents()
	defer KeyBackupContents_deinit(&made)
	file := testSealedFile(&made)
	defer delete(file)
	for passphrase in ([]string {
			"",
			"a test passphrasf",
			"a test passphrase ",
			"A test passphrase",
		}) {
		testing.expect_value(t, testOpenError(file, passphrase), KeyBackupError.WrongPassphrase)
	}
	long := strings.repeat("x", KEY_BACKUP_PASSPHRASE_MAX_BYTES + 1)
	defer delete(long)
	testing.expect_value(t, testOpenError(file, long), KeyBackupError.WrongPassphrase)
	text := keyBackupErrorText(.WrongPassphrase)
	testing.expect(
		t,
		strings.contains(text, "passphrase") && strings.contains(text, "damaged"),
		"expected the message to name both a wrong passphrase and a damaged file",
	)
}

// Every byte of the header is authenticated or refused, and so is every byte of the body.
@(test)
testKeyBackupTampered :: proc(t: ^testing.T) {
	made := testKeyBackupContents()
	defer KeyBackupContents_deinit(&made)
	file := testSealedFile(&made)
	defer delete(file)
	for index in 0 ..< KEY_BACKUP_HEADER_SIZE {
		file[index] ~= 1
		err := testOpenError(file)
		file[index] ~= 1
		switch {
		case index < 8:
			testing.expectf(t, err == .NotABackup, "byte %d: %v", index, err)
		case index < 12: // At the first it says version 5.
			testing.expectf(t, err == .NewerVersion, "byte %d: %v", index, err)
		case index < 24:
			testing.expectf(
				t,
				err == .WrongPassphrase || err == .BadParameters,
				"byte %d: %v",
				index,
				err,
			)
		case index < KEY_BACKUP_HEADER_SIZE_V1:
			testing.expectf(t, err == .WrongPassphrase, "byte %d: %v", index, err)
		case:
			// The block's length: now it is longer than the file, or a little shorter.
			testing.expectf(
				t,
				err == .WrongPassphrase || err == .Truncated,
				"byte %d: %v",
				index,
				err,
			)
		}
	}
	// Called an earlier version, it has another header.
	file[8] = 1
	testing.expect_value(t, testOpenError(file), KeyBackupError.WrongPassphrase)
	file[8] = 0
	testing.expect_value(t, testOpenError(file), KeyBackupError.NotABackup)
	file[8] = KEY_BACKUP_VERSION
	for index := KEY_BACKUP_HEADER_SIZE; index < len(file); index += 37 {
		file[index] ~= 0x80
		testing.expect_value(t, testOpenError(file), KeyBackupError.WrongPassphrase)
		file[index] ~= 0x80
	}
	file[len(file) - 1] ~= 1
	testing.expect_value(t, testOpenError(file), KeyBackupError.WrongPassphrase)
	file[len(file) - 1] ~= 1
	opened: KeyBackupContents
	defer KeyBackupContents_deinit(&opened)
	testing.expect_value(t, keyBackupOpen(file, TEST_PASSPHRASE, &opened), KeyBackupError.None)
}

@(test)
testKeyBackupTruncated :: proc(t: ^testing.T) {
	made := testKeyBackupContents()
	defer KeyBackupContents_deinit(&made)
	file := testSealedFile(&made)
	defer delete(file)
	testing.expect_value(t, testOpenError(nil), KeyBackupError.NotABackup)
	for length in 1 ..< KEY_BACKUP_HEADER_SIZE + KEY_BACKUP_TAG_SIZE {
		testing.expect_value(t, testOpenError(file[:length]), KeyBackupError.Truncated)
	}
	for length := KEY_BACKUP_HEADER_SIZE + KEY_BACKUP_TAG_SIZE; length < len(file); length += 41 {
		testing.expect_value(t, testOpenError(file[:length]), KeyBackupError.Truncated)
	}
	testing.expect_value(t, testOpenError(file[:len(file) - 1]), KeyBackupError.Truncated)

	// A part of the file is enough when it reaches to the end of the block, and nothing may
	// follow the block when it says so.
	longer := slice.concatenate([][]u8{file, {0}})
	defer delete(longer)
	testing.expect_value(t, testOpenError(longer), KeyBackupError.BadContents)

	// Version 1 does not say how long it is, so only the AEAD can tell.
	first := decodeKAT(KAT_KEY_BACKUP_NO_STORES)
	defer delete(first)
	shortest := KEY_BACKUP_HEADER_SIZE_V1 + KEY_BACKUP_TAG_SIZE
	testing.expect_value(t, testOpenError(first[:shortest - 1]), KeyBackupError.Truncated)
	for length := shortest; length < len(first); length += 41 {
		err := testOpenError(first[:length], KAT_PASSPHRASE)
		testing.expect_value(t, err, KeyBackupError.WrongPassphrase)
	}
}

@(test)
testKeyBackupUnknownVersion :: proc(t: ^testing.T) {
	made := testKeyBackupContents()
	defer KeyBackupContents_deinit(&made)
	file := testSealedFile(&made)
	defer delete(file)
	endian.unchecked_put_u32le(file[8:], KEY_BACKUP_VERSION + 1)
	testing.expect_value(t, testOpenError(file), KeyBackupError.NewerVersion)
	// Its header may be shorter than ours: the version still decides.
	testing.expect_value(t, testOpenError(file[:12]), KeyBackupError.NewerVersion)
	testing.expect(
		t,
		strings.contains(keyBackupErrorText(.NewerVersion), "newer version"),
		"expected its own message for an unknown version",
	)
	testing.expect_value(
		t,
		testOpenError(transmute([]u8)string(`{"private_key": "00"}`)),
		KeyBackupError.NotABackup,
	)
}

// A header cannot make the client spend more than the bounds: these are refused before
// anything is allocated, so the test would take gigabytes and minutes if they were not.
@(test)
testKeyBackupParameterBounds :: proc(t: ^testing.T) {
	Case :: struct {
		parameters: KeyBackupParameters,
		valid:      bool,
	}
	cases := []Case {
		{KEY_BACKUP_ARGON2ID, true},
		{{8, 1, 1}, true},
		{{32, 1, 4}, true},
		{{KEY_BACKUP_MEMORY_MAX_KIB, 4, 1}, true},
		{{KEY_BACKUP_MEMORY_MAX_KIB / 4, KEY_BACKUP_PASSES_MAX, 1}, true},
		{{0, 0, 0}, false},
		{{7, 1, 1}, false}, // argon2id needs 8 KiB per lane, and panics below it
		{{31, 1, 4}, false},
		{{64, 0, 1}, false},
		{{64, 1, 0}, false},
		{{64, 1, KEY_BACKUP_PARALLELISM_MAX + 1}, false},
		{{64, KEY_BACKUP_PASSES_MAX + 1, 1}, false},
		{{KEY_BACKUP_MEMORY_MAX_KIB + 1, 1, 1}, false},
		{{KEY_BACKUP_MEMORY_MAX_KIB, 5, 1}, false}, // each in range, the product not
		{{max(u32), max(u32), max(u32)}, false},
		{{max(u32), 1, 1}, false},
		{{64, max(u32), 1}, false},
	}
	file := make([]u8, KEY_BACKUP_HEADER_SIZE + KEY_BACKUP_TAG_SIZE + 64)
	defer delete(file)
	refusing := mem.Allocator {
		procedure = testRefusingAllocatorProc,
	}
	for entry in cases {
		testing.expect_value(t, keyBackupParametersAreValid(entry.parameters), entry.valid)
		headerBytes := keyBackupWriteHeader(
			{parameters = entry.parameters, blockLength = len(file) - KEY_BACKUP_HEADER_SIZE},
		)
		copy(file, headerBytes[:])
		header, err := keyBackupReadHeader(file)
		testing.expect_value(t, err, KeyBackupError.None if entry.valid else .BadParameters)
		if entry.valid {
			testing.expect_value(t, header.parameters, entry.parameters)
			continue
		}
		context.allocator = refusing
		testing.expect_value(t, testOpenError(file), KeyBackupError.BadParameters)
		key: [KEY_BACKUP_KEY_SIZE]u8
		testing.expect_value(
			t,
			passphraseDeriveKey(TEST_PASSPHRASE, entry.parameters, {}, &key),
			KeyBackupError.BadParameters,
		)
	}

	// Nor is a block read that no backup has.
	LengthCase :: struct {
		length: int,
		size:   i64,
		err:    KeyBackupError,
	}
	for entry in ([]LengthCase {
			{0, 1 << 40, .BadParameters},
			{KEY_BACKUP_TAG_SIZE - 1, 1 << 40, .BadParameters},
			{KEY_BACKUP_TAG_SIZE, KEY_BACKUP_HEADER_SIZE + KEY_BACKUP_TAG_SIZE, .None},
			{KEY_BACKUP_TAG_SIZE + 1, KEY_BACKUP_HEADER_SIZE + KEY_BACKUP_TAG_SIZE, .Truncated},
			{KEY_BACKUP_BLOCK_MAX_BYTES, 1 << 40, .None},
			{KEY_BACKUP_BLOCK_MAX_BYTES + 1, 1 << 40, .BadParameters},
			{int(max(u32)), 1 << 40, .BadParameters},
		}) {
		bytes := keyBackupWriteHeader(
			{parameters = KEY_BACKUP_ARGON2ID, blockLength = entry.length},
		)
		_, err := keyBackupReadHeader(bytes[:], entry.size)
		testing.expectf(t, err == entry.err, "%v: %v", entry, err)
	}

	// The memory the header asks for may still not be there.
	headerBytes := keyBackupWriteHeader(
		{parameters = KEY_BACKUP_ARGON2ID, blockLength = len(file) - KEY_BACKUP_HEADER_SIZE},
	)
	copy(file, headerBytes[:])
	{
		context.allocator = mem.Allocator {
			procedure = testOutOfMemoryAllocatorProc,
		}
		testing.expect_value(t, testOpenError(file), KeyBackupError.OutOfMemory)
	}
}

@(private = "file")
testRefusingAllocatorProc :: proc(
	allocatorData: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	oldMemory: rawptr,
	oldSize: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	assert(mode != .Alloc && mode != .Alloc_Non_Zeroed, "expected no allocation", loc)
	return nil, nil
}

@(private = "file")
testOutOfMemoryAllocatorProc :: proc(
	allocatorData: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	oldMemory: rawptr,
	oldSize: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	return nil, .Out_Of_Memory
}

// Two backups of the same contents under the same passphrase share neither salt nor nonce: the
// same key and nonce twice would give both away.
@(test)
testKeyBackupFreshSaltAndNonce :: proc(t: ^testing.T) {
	made := testKeyBackupContents()
	defer KeyBackupContents_deinit(&made)
	first, second := testSealedFile(&made), testSealedFile(&made)
	defer delete(first)
	defer delete(second)
	firstHeader, firstErr := keyBackupReadHeader(first)
	secondHeader, secondErr := keyBackupReadHeader(second)
	testing.expect_value(t, firstErr, KeyBackupError.None)
	testing.expect_value(t, secondErr, KeyBackupError.None)
	testing.expect(t, firstHeader.salt != secondHeader.salt, "expected another salt")
	testing.expect(t, firstHeader.nonce != secondHeader.nonce, "expected another nonce")
	testing.expect(t, firstHeader.salt != {} && firstHeader.nonce != {}, "expected random ones")
	testing.expect(
		t,
		!slice.equal(first[KEY_BACKUP_HEADER_SIZE:], second[KEY_BACKUP_HEADER_SIZE:]),
		"expected another ciphertext",
	)
}

// Names and addresses HayChat would not take in its settings are refused in a backup, however it
// was made, and never written into one.
@(test)
testKeyBackupNames :: proc(t: ^testing.T) {
	Change :: struct {
		field: enum {
			DisplayName,
			ServerName,
			ShortName,
			ServerDisplayName,
			Host,
			Port,
		},
		text:  string,
		port:  i32,
		ok:    bool,
		says:  string, // what the user is told is wrong
	}
	for change in ([]Change {
			{field = .DisplayName, text = "", ok = true},
			{field = .DisplayName, text = "Zoë", ok = true},
			{field = .DisplayName, text = "Al", ok = true},
			{field = .DisplayName, text = "A", says = `your display name "A"`},
			{field = .DisplayName, text = " Alice"},
			{field = .DisplayName, text = "Alice\nBob"},
			{field = .DisplayName, text = "a name that is longer than 32 bytes"},
			{field = .ServerName, text = "", ok = true},
			{
				field = .ServerName,
				text = "Home\n•  good.example",
				says = `the name of the server "Home\u000a• \u0020good.example"`,
			},
			{
				field = .ShortName,
				text = "H\x1b",
				says = `the short name "H\u001b" of the server "Never joined"`,
			},
			{field = .ServerDisplayName, text = "", ok = true},
			{
				field = .ServerDisplayName,
				text = "A\tB C",
				says = `your display name "A\u0009B C" on the server "Never joined"`,
			},
			{field = .Host, text = "::1", ok = true},
			{field = .Host, text = ""},
			{
				field = .Host,
				text = "chat.example.org ",
				says = `the address "chat.example.org " of the server "Never joined"`,
			},
			{field = .Host, text = "chat.example.org:1"},
			{field = .Host, text = "chat.example.org/x"},
			{field = .Host, text = "chat\x00.example.org"},
			{field = .Port, port = 1, ok = true},
			{field = .Port, port = 65535, ok = true},
			{field = .Port, port = 0, says = `the port 0 of the server "Never joined"`},
			{field = .Port, port = -1},
			{field = .Port, port = 65536},
		}) {
		made := testKeyBackupContents()
		defer KeyBackupContents_deinit(&made)
		server := &made.servers[1]
		text: ^string
		switch change.field {
		case .DisplayName:
			text = &made.displayName
		case .ServerName:
			text = &server.name
		case .ShortName:
			text = &server.shortName
		case .ServerDisplayName:
			text = &server.displayName
		case .Host:
			text = &server.host
		case .Port:
			server.port = change.port
		}
		if text != nil {
			delete(text^)
			text^ = strings.clone(change.text)
		}
		problem, ok := keyBackupCheckNames(&made)
		testing.expectf(t, ok == change.ok, "%v: expected ok %v", change, change.ok)
		testing.expect(t, ok == (len(problem) == 0), "expected a problem named")
		if len(change.says) > 0 {
			testing.expect_value(t, problem, change.says)
		}
		plaintext: [dynamic]u8
		defer delete(plaintext)
		expected := KeyBackupError.None if change.ok else KeyBackupError.BadNames
		testing.expect_value(t, keyBackupEncodeContents(&plaintext, &made), expected)
	}

	made := testKeyBackupContents()
	defer KeyBackupContents_deinit(&made)
	// A server without a name is called by its place.
	delete(made.servers[1].name)
	made.servers[1].name = ""
	made.servers[1].port = 0
	problem, _ := keyBackupCheckNames(&made)
	testing.expect_value(t, problem, "the port 0 of server 2 in the list")
	made.servers[1].name = strings.clone("Never joined")
	made.servers[1].port = 4000

	// The decoder asks the same question of a file somebody else made.
	plaintext: [dynamic]u8
	defer delete(plaintext)
	testing.expect_value(t, keyBackupEncodeContents(&plaintext, &made), KeyBackupError.None)
	for swap in ([][2]string {
			{"Alice", "Ali\nb"},
			{"chat.example.org", "chat.example/org"},
			{"Never joined", "Never\njoined"},
		}) {
		at := strings.index(string(plaintext[:]), swap[0])
		testing.expect(t, at > 0, "expected the text in the plaintext")
		copy(plaintext[at:], swap[1])
		contents: KeyBackupContents
		err := keyBackupDecodeContents(plaintext[:], &contents)
		testing.expect_value(t, err, KeyBackupError.BadContents)
		copy(plaintext[at:], swap[0])
	}
}

@(test)
testKeyBackupPassphraseRule :: proc(t: ^testing.T) {
	Case :: struct {
		passphrase: string,
		expected:   KeyBackupError,
	}
	cases := []Case {
		{"", .PassphraseTooShort},
		{"elevenchars", .PassphraseTooShort},
		{"twelve chars", .None},
		{"            ", .None}, // no composition rule
		{"åäöåäöåäöåä", .PassphraseTooShort}, // 11 characters, 22 bytes
		{"åäöåäöåäöåäö", .None},
	}
	made := testKeyBackupContents()
	defer KeyBackupContents_deinit(&made)
	for entry in cases {
		testing.expect_value(t, keyBackupCheckPassphrase(entry.passphrase), entry.expected)
		file, err := keyBackupSeal(&made, entry.passphrase, {parameters = TEST_PARAMETERS})
		defer delete(file)
		testing.expect_value(t, err, entry.expected)
		testing.expect_value(t, len(file) > 0, entry.expected == .None)
	}
	long := strings.repeat("x", KEY_BACKUP_PASSPHRASE_MAX_BYTES + 1)
	defer delete(long)
	testing.expect_value(t, keyBackupCheckPassphrase(long), KeyBackupError.PassphraseTooLong)
}

// The decoder on plaintexts that a passphrase holder could have written by hand: every cut,
// something left over, and counts and lengths that promise more than there is.
@(test)
testKeyBackupDecodeBounds :: proc(t: ^testing.T) {
	made := testKeyBackupContents()
	defer KeyBackupContents_deinit(&made)
	plaintext: [dynamic]u8
	defer delete(plaintext)
	testing.expect_value(t, keyBackupEncodeContents(&plaintext, &made), KeyBackupError.None)
	expectBad :: proc(t: ^testing.T, data: []u8, loc := #caller_location) {
		contents: KeyBackupContents
		err := keyBackupDecodeContents(data, &contents)
		testing.expect_value(t, err, KeyBackupError.BadContents, loc)
	}
	for length in 0 ..< len(plaintext) {
		// The key store's bytes are all alike to the reader; sample them.
		if length < 400 || length % 97 == 0 {
			expectBad(t, plaintext[:length])
		}
	}
	append(&plaintext, 0)
	expectBad(t, plaintext[:])
	pop(&plaintext)
	devicesAt := len(plaintext) - 1 - testDevicesLength(made)
	accountLength := size_of(made.accountKey) + size_of(made.lockedKey)
	// The last byte: no messages, messages, nonsense. Version 1 has none, and version 2 not the
	// computers in front of it. Both have the account key itself where version 4 has it locked.
	for flag in 0 ..= 2 {
		plaintext[len(plaintext) - 1] = u8(flag)
		if flag == 2 {
			expectBad(t, plaintext[:])
			continue
		}
		contents: KeyBackupContents
		defer KeyBackupContents_deinit(&contents)
		testing.expect_value(
			t,
			keyBackupDecodeContents(plaintext[:], &contents),
			KeyBackupError.None,
		)
		testing.expect_value(t, contents.messages.present, flag == 1)
	}
	plaintext[len(plaintext) - 1] = 0
	{
		contents: KeyBackupContents
		defer KeyBackupContents_deinit(&contents)
		older := slice.concatenate(
			[][]u8{made.identityPrivateKey[:], plaintext[accountLength:devicesAt], {0}},
		)
		defer delete(older)
		first := older[:len(older) - 1]
		testing.expect_value(t, keyBackupDecodeContents(first, &contents, 1), KeyBackupError.None)
		KeyBackupContents_deinit(&contents)
		testing.expect_value(t, keyBackupDecodeContents(older, &contents, 2), KeyBackupError.None)
		testing.expect_value(t, contents.accountKey, made.accountKey)
		KeyBackupContents_deinit(&contents)
		for version in ([]u32{1, 3}) {
			testing.expect_value(
				t,
				keyBackupDecodeContents(plaintext[:], &contents, version),
				KeyBackupError.BadContents,
			)
		}
	}

	serverCountAt := accountLength + 32 + 64 + 8 + 8 + 2 + len("Alice")
	testing.expect_value(t, endian.unchecked_get_u32le(plaintext[serverCountAt:]), 2)
	for count in ([]u32{3, KEY_BACKUP_SERVERS_MAX, KEY_BACKUP_SERVERS_MAX + 1, max(u32)}) {
		endian.unchecked_put_u32le(plaintext[serverCountAt:], count)
		expectBad(t, plaintext[:])
	}
	endian.unchecked_put_u32le(plaintext[serverCountAt:], 2)

	storeLengthAt := len(plaintext) - testStoreEntryLength(plaintext[:], made.stores[0]) + 32
	storeLength := endian.unchecked_get_u32le(plaintext[storeLengthAt:])
	for length in ([]u32{0, storeLength - 1, storeLength + 1, 1 << 31, max(u32)}) {
		endian.unchecked_put_u32le(plaintext[storeLengthAt:], length)
		expectBad(t, plaintext[:])
	}
	endian.unchecked_put_u32le(plaintext[storeLengthAt:], storeLength)

	// A key store of another server than the entry says, and the same store twice.
	plaintext[storeLengthAt - 32] ~= 1
	expectBad(t, plaintext[:])
	plaintext[storeLengthAt - 32] ~= 1
	endian.unchecked_put_u32le(plaintext[storeLengthAt - 36:], 2)
	twice := slice.concatenate(
		[][]u8 {
			plaintext[:devicesAt],
			plaintext[storeLengthAt - 32:devicesAt],
			plaintext[devicesAt:],
		},
	)
	defer delete(twice)
	expectBad(t, twice)
	endian.unchecked_put_u32le(plaintext[storeLengthAt - 36:], 1)

	// No keys, a locked key of another account or with a changed byte, and a name that is not
	// UTF-8.
	first := slice.clone(plaintext[:accountLength + 32])
	defer delete(first)
	for part in ([][2]int{{0, 32}, {32, accountLength}, {accountLength, accountLength + 32}}) {
		slice.zero(plaintext[part[0]:part[1]])
		expectBad(t, plaintext[:])
		copy(plaintext[:], first)
	}
	for at in ([]int{0, 32 + 5, accountLength - 1}) {
		plaintext[at] ~= 1
		expectBad(t, plaintext[:])
		plaintext[at] ~= 1
	}
	plaintext[serverCountAt - 1] = 0xff
	expectBad(t, plaintext[:])
	plaintext[serverCountAt - 1] = 'e'

	// The computers: too many of each, no key, a list with a changed byte, and a name with a
	// control character.
	keyCountAt := devicesAt + 32
	listCountAt := keyCountAt + 4 + 104
	deviceCountAt := listCountAt + 1 + 2 + len(made.deviceLists[0])
	Changed :: struct {
		at:    int,
		bytes: []u8,
	}
	noKey: [32]u8
	for changed in ([]Changed {
			{devicesAt, noKey[:]},
			{keyCountAt, {2}},
			{keyCountAt, {1, 0x10}}, // KEY_BACKUP_OLDER_KEYS_MAX + 1
			{keyCountAt, {0xff, 0xff, 0xff, 0xff}},
			{keyCountAt + 4, noKey[:]},
			{listCountAt, {common.DEVICE_LISTS_NAMED_MAX + 1}},
			{listCountAt, {0xff}},
			{listCountAt + 1, {0, 0}},
			{listCountAt + 1, {0xff, 0xff}},
			{listCountAt + 3 + 40, {0x77}},
			{deviceCountAt, {common.DEVICES_EVER_MAX + 1}},
			{deviceCountAt + 2 + 32 + 2, {'\n'}},
		}) {
		before := slice.clone(plaintext[changed.at:][:len(changed.bytes)])
		defer delete(before)
		copy(plaintext[changed.at:], changed.bytes)
		expectBad(t, plaintext[:])
		copy(plaintext[changed.at:], before)
	}

	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	testing.expect_value(
		t,
		keyBackupDecodeContents(plaintext[:], &contents),
		KeyBackupError.None,
	)
}

@(test)
testKeyBackupNewerKeyStore :: proc(t: ^testing.T) {
	made := testKeyBackupContents()
	defer KeyBackupContents_deinit(&made)
	plaintext: [dynamic]u8
	defer delete(plaintext)
	testing.expect_value(t, keyBackupEncodeContents(&plaintext, &made), KeyBackupError.None)
	current := fmt.tprintf(`"format": %d`, KEY_STORE_FORMAT)
	at := strings.index(string(plaintext[:]), current)
	if !testing.expect(t, at > 0, "expected the key store's format in the plaintext") {
		return
	}
	// As long as the one it replaces, because the backup has the store's length.
	NAME :: `"format":`
	newer := fmt.tprintf("%s%*d", NAME, len(current) - len(NAME), KEY_STORE_FORMAT + 1)
	copy(plaintext[at:], newer)
	contents: KeyBackupContents
	testing.expect_value(
		t,
		keyBackupDecodeContents(plaintext[:], &contents),
		KeyBackupError.NewerKeyStore,
	)
}
