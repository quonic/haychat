package server

import "../common"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// Router tests for the account encryption keys (router_encryption_keys.odin, protocol 16), with
// stubbed database results; the statements run in database_encryption_keys_test.odin.

ROUTER_KEYS_TEST_ALICE :: 51
ROUTER_KEYS_TEST_BOB :: 52

// alice (peer 1) and bob (peer 2), with alice's identity private key, presence consumed.
@(private = "file")
routerKeysTestConnect :: proc(
	h: ^RouterTestHarness,
) -> (
	clients: [2]RouterVoiceTestClient,
	alicePrivateKey: common.IdentityPrivateKeyBytes,
) {
	clients = [2]RouterVoiceTestClient {
		{peerID = 1, userID = ROUTER_KEYS_TEST_ALICE},
		{peerID = 2, userID = ROUTER_KEYS_TEST_BOB},
	}
	for &client, index in clients {
		h.state.connectedPeers[client.peerID] = true
		client.transport = routerCompleteHandshake(
			h,
			client.peerID,
			client.userID,
			fmt.tprintf("keys-user-%d", client.userID),
			identityPrivateKeyOut = index == 0 ? &alicePrivateKey : nil,
		)
		drain := routerVoiceTestDrain(h, clients[:])
		RouterVoiceTestDrain_deinit(&drain)
	}
	return
}

// A heap copy of ids; the caller frees it.
@(private = "file")
routerKeysTestIDs :: proc(ids: ..int) -> [dynamic]int {
	list := make([dynamic]int, 0, len(ids))
	append(&list, ..ids)
	return list
}

@(private = "file")
routerKeysTestBundle :: proc(
	h: ^RouterTestHarness,
	identityPrivateKey: common.IdentityPrivateKeyBytes,
	createdAt: u64 = 1_700_000_000,
) -> common.DeviceKeyBundle {
	keyPair, keyOK := common.generateEncryptionKeyPair()
	assert(keyOK, "expected an encryption key pair")
	defer common.EncryptionKeyPair_wipe(&keyPair)
	seed, seedOK := common.generateKEMSeed()
	assert(seedOK, "expected an ML-KEM seed")
	accountKey, accountOK := common.identityPublicKeyFromPrivateKey(identityPrivateKey)
	assert(accountOK, "expected the account key")
	bundle, signErr := common.signDeviceKeyBundleFromSeed(
		identityPrivateKey,
		accountKey,
		{},
		h.state.serverIdentityPublicKey,
		keyPair.publicKey,
		seed,
		createdAt,
	)
	assert(signErr == .None, fmt.tprintf("expected the bundle to be signed, got %v", signErr))
	return bundle
}

@(private = "file")
routerKeysTestPublishPayload :: proc(
	bundle: common.DeviceKeyBundle,
) -> common.ClientPublishEncryptionKeyPayload {
	return common.ClientPublishEncryptionKeyPayload {
		encryptionPublicKey = bundle.encryptionPublicKey,
		createdAt = bundle.createdAt,
		signature = bundle.signed.signature,
		kemAlgorithm = bundle.kemAlgorithm,
		kemPublicKey = bundle.kemPublicKey,
		deviceLists = bundle.signed.lists,
	}
}

@(private = "file")
routerKeysTestExpectProtocolError :: proc(
	drain: ^RouterVoiceTestDrain,
	peerID: u32,
	message: string,
) {
	protocolError := routerAdminTestDecode(
		drain,
		peerID,
		.ServerProtocolError,
		common.ProtocolErrorResponse,
	)
	defer delete(protocolError.message)
	assert(
		protocolError.message == message,
		fmt.tprintf("expected %q, got %q", message, protocolError.message),
	)
}

@(test)
testMainRouterPublishEncryptionKeyStoresAVerifiedBundleAndAnnouncesIt :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients, alicePrivateKey := routerKeysTestConnect(&h)
	defer routerVoiceTestDisconnectAll(clients[:])

	bundle := routerKeysTestBundle(&h, alicePrivateKey)
	aliceKey, _ := common.identityPublicKeyFromPrivateKey(alicePrivateKey)
	stored := common.UserKeyBundle_fromDeviceKeyBundle(bundle, aliceKey, ROUTER_KEYS_TEST_ALICE)
	routerTestSendSealed(
		&h,
		&clients[0].transport,
		1,
		.ClientPublishEncryptionKey,
		routerKeysTestPublishPayload(bundle),
	)
	query := routerPollDatabaseQuery(&h)
	defer IPC__database_query_request_deinit(query.request)
	request, ok := query.request.(common.DatabasePublishEncryptionKeyRequest)
	assert(ok, fmt.tprintf("expected one publish statement, got %v", query))
	assert(
		request.bundle == stored && request.deviceKey == common.DevicePublicKeyBytes(aliceKey),
		"expected alice's bundle, with its ML-KEM key, under her own account and device",
	)

	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		query.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabasePublishEncryptionKeyResult {
				stored = true,
				replaced = true,
				bundle = stored,
			},
		},
	)
	drain := routerVoiceTestDrain(&h, clients[:])
	defer RouterVoiceTestDrain_deinit(&drain)
	for peerID in ([]u32{1, 2}) {
		changed := routerAdminTestDecode(
			&drain,
			peerID,
			.ServerUserKeyChanged,
			common.ServerUserKeyChangedPayload,
		)
		assert(
			changed.bundle == stored,
			fmt.tprintf("expected peer %d to get alice's new bundle", peerID),
		)
	}
	assert(len(drain.packets) == 2, fmt.tprintf("expected 2 packets, got %d", len(drain.packets)))

	// The same bundle again: the statement stores nothing and nobody hears about it.
	routerTestSendSealed(
		&h,
		&clients[0].transport,
		1,
		.ClientPublishEncryptionKey,
		routerKeysTestPublishPayload(bundle),
	)
	repeat := routerPollDatabaseQuery(&h)
	defer IPC__database_query_request_deinit(repeat.request)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		repeat.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabasePublishEncryptionKeyResult{},
		},
	)
	quiet := routerVoiceTestDrain(&h, clients[:])
	defer RouterVoiceTestDrain_deinit(&quiet)
	assert(len(quiet.packets) == 0, "expected an identical bundle to be announced to nobody")
}

// Protocol 49: past its allowance a device's publish is refused before the database (the
// allowance itself is in router_seal_refused_test.odin), and the bundle that was stored last still
// goes through.
@(test)
testMainRouterPublishEncryptionKeyRefusesTooManyChanges :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients, alicePrivateKey := routerKeysTestConnect(&h)
	defer routerVoiceTestDisconnectAll(clients[:])
	publish :: proc(
		h: ^RouterTestHarness,
		client: ^RouterVoiceTestClient,
		bundle: common.DeviceKeyBundle,
	) {
		routerTestSendSealed(
			h,
			&client.transport,
			1,
			.ClientPublishEncryptionKey,
			routerKeysTestPublishPayload(bundle),
		)
	}
	last: common.DeviceKeyBundle
	for index in 0 ..< common.ENCRYPTION_KEY_CHANGES_MAX {
		last = routerKeysTestBundle(&h, alicePrivateKey, 1_700_000_000 + u64(index))
		publish(&h, &clients[0], last)
		query := routerPollDatabaseQuery(&h)
		defer IPC__database_query_request_deinit(query.request)
		MainRouterState_handleDatabaseResult(
			&h.pm,
			&h.state,
			query.request_id,
			common.DatabaseQueryResponse {
				success = true,
				result = common.DatabasePublishEncryptionKeyResult {
					stored = true,
					replaced = index > 0,
					bundle = query.request.(common.DatabasePublishEncryptionKeyRequest).bundle,
				},
			},
		)
		announced := routerVoiceTestDrain(&h, clients[:])
		RouterVoiceTestDrain_deinit(&announced)
	}
	publish(&h, &clients[0], routerKeysTestBundle(&h, alicePrivateKey))
	drain := routerVoiceTestDrain(&h, clients[:])
	defer RouterVoiceTestDrain_deinit(&drain)
	routerKeysTestExpectProtocolError(&drain, 1, common.ENCRYPTION_KEY_RATE_MESSAGE)
	routerTestExpectNoDatabaseQuery(&h, "expected the change past the allowance to stay local")
	publish(&h, &clients[0], last)
	query := routerPollDatabaseQuery(&h)
	IPC__database_query_request_deinit(query.request)
}

@(test)
testMainRouterPublishEncryptionKeyRefusesBundlesTheSessionDidNotSign :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients, alicePrivateKey := routerKeysTestConnect(&h)
	defer routerVoiceTestDisconnectAll(clients[:])

	otherPrivateKey, _, otherOK := common.generateIdentityKeyPair()
	assert(otherOK, "expected another identity key")
	valid := routerKeysTestBundle(&h, alicePrivateKey)
	tampered := valid
	tampered.createdAt += 1
	smallOrder := valid
	smallOrder.encryptionPublicKey = {}
	tooLate := routerKeysTestBundle(&h, alicePrivateKey, u64(max(i64)) + 1)
	aliceKey, _ := common.identityPublicKeyFromPrivateKey(alicePrivateKey)
	// Protocol 50: a version 2 bundle, which the account key signed for every server.
	versionTwo := valid
	accountBundle, accountErr := common.signEncryptionKeyBundle(
		alicePrivateKey,
		valid.encryptionPublicKey,
		valid.kemPublicKey,
		valid.createdAt,
	)
	assert(accountErr == .None, "expected a version 2 bundle")
	versionTwo.signed.signature = accountBundle.signature
	// Signed for another server, and one that names a list, which nothing here says exists: the
	// database decides about that, so its signature has to be right for it to get there.
	otherServer, otherServerErr := common.signDeviceKeyBundle(
		alicePrivateKey,
		aliceKey,
		{},
		aliceKey,
		valid.encryptionPublicKey,
		valid.kemPublicKey,
		valid.createdAt,
	)
	assert(otherServerErr == .None, "expected a bundle for another server")
	withList := valid
	withList.signed.lists.count = 1
	badCount := valid
	badCount.signed.lists.count = common.DEVICE_LISTS_NAMED_MAX + 1
	// A bundle whose ML-KEM key fails its encoding check (a coefficient of 0xFFF), with alice's
	// signature over it: refused for the key, not the signature.
	badKEM := valid
	badKEM.kemPublicKey[0] = 0xff
	badKEM.kemPublicKey[1] = 0xff
	signed := common.makeDeviceKeyBundleSignedBytes(
		h.state.serverIdentityPublicKey,
		badKEM.encryptionPublicKey,
		.MLKEM768,
		common.kemPublicKeyDigest(badKEM.kemPublicKey),
		badKEM.createdAt,
	)
	badSignature, badSignOK := common.signWithDevice(alicePrivateKey, aliceKey, {}, signed[:])
	assert(badSignOK, "expected the bad key's bundle to be signed")
	badKEM.signed = badSignature
	assert(
		common.checkDeviceKeyBundleOf(
			&badKEM,
			h.state.serverIdentityPublicKey,
			aliceKey,
			common.DevicePublicKeyBytes(aliceKey),
		) ==
		.BadKEMPublicKey,
		"expected the bad ML-KEM key to be the only fault",
	)
	unknownAlgorithm := valid
	unknownAlgorithm.kemAlgorithm = common.KEMAlgorithm(2)
	cases := [?]common.DeviceKeyBundle {
		// Signed by someone else: valid on its own, but not by this session's identity key.
		routerKeysTestBundle(&h, otherPrivateKey),
		tampered,
		smallOrder,
		tooLate,
		versionTwo,
		otherServer,
		withList,
		badCount,
		badKEM,
		unknownAlgorithm,
	}
	for bundle, index in cases {
		routerTestSendSealed(
			&h,
			&clients[0].transport,
			1,
			.ClientPublishEncryptionKey,
			routerKeysTestPublishPayload(bundle),
		)
		routerTestExpectNoDatabaseQuery(
			&h,
			fmt.tprintf("expected bad bundle %d to reach no statement", index),
		)
		drain := routerVoiceTestDrain(&h, clients[:])
		routerKeysTestExpectProtocolError(&drain, 1, common.ENCRYPTION_KEY_INVALID_MESSAGE)
		assert(
			routerAdminTestCount(&drain, 2, .ServerUserKeyChanged) == 0,
			"expected no announcement of a refused bundle",
		)
		RouterVoiceTestDrain_deinit(&drain)
	}
}

// A device changes its keys common.ENCRYPTION_KEY_CHANGES_MAX times at once and then once a minute.
@(test)
testEncryptionKeyChangesGrowBack :: proc(t: ^testing.T) {
	_ = t
	state := MainRouterState{}
	defer delete(state.encryptionKeyChanges)
	alice := EncryptionKeyDevice{1, {0 = 1}}
	bundle := common.UserKeyBundle {
		kemAlgorithm = .MLKEM768,
	}
	take :: proc(
		state: ^MainRouterState,
		device: EncryptionKeyDevice,
		bundle: common.UserKeyBundle,
		now: time.Tick,
	) -> bool {
		taken, ok := MainRouterState_takeEncryptionKeyChange(state, device, bundle, now)
		assert(taken.device == (ok ? device : {}), "expected what was taken to be named")
		MainRouterState_settleEncryptionKeyChange(state, taken, stored = ok)
		return ok
	}
	start := time.tick_now()
	for index in 0 ..< common.ENCRYPTION_KEY_CHANGES_MAX {
		bundle.encryptionPublicKey[0] = u8(index)
		assert(take(&state, alice, bundle, start), fmt.tprintf("expected change %d", index))
	}
	taken, free := MainRouterState_takeEncryptionKeyChange(&state, alice, bundle, start)
	assert(free && taken == {}, "expected the bundle of the last change to be free")
	// Everything that is stored of a bundle makes another one.
	fields: [6]common.UserKeyBundle
	for &field in fields {
		field = bundle
	}
	fields[0].encryptionPublicKey[1] = 1
	fields[1].kemPublicKey[0] = 1
	fields[2].kemAlgorithm = .None
	fields[3].createdAt = 1
	fields[4].signature[0] = 1
	fields[5].deviceLists.names[0][0] = 1
	for field, index in fields {
		assert(!take(&state, alice, field, start), fmt.tprintf("expected no change %d left", index))
	}
	// Another account's device with the same key, and another device, have their own.
	assert(take(&state, {2, alice.deviceKey}, bundle, start), "expected bob's own changes")
	assert(take(&state, {1, {0 = 2}}, bundle, start), "expected the second device's own changes")

	minute := common.ENCRYPTION_KEY_RETRY_SECONDS * time.Second
	assert(!take(&state, alice, fields[0], time.tick_add(start, minute - 1)), "expected to wait")
	assert(take(&state, alice, fields[0], time.tick_add(start, minute)), "expected one a minute")
	assert(!take(&state, alice, fields[1], time.tick_add(start, minute)), "expected only one")
	later := time.tick_add(start, 100 * minute)
	assert(take(&state, alice, fields[1], later), "expected changes after a long time")
	assert(
		state.encryptionKeyChanges[alice].left == common.ENCRYPTION_KEY_CHANGES_MAX - 1,
		"expected no more than a full allowance",
	)

	// A bundle that was not stored costs nothing, and is not free when it comes again.
	for stored in ([?]bool{false, false, true}) {
		refused, allowed := MainRouterState_takeEncryptionKeyChange(&state, alice, bundle, later)
		assert(allowed && refused.device == alice, "expected the bundle to cost a change")
		MainRouterState_settleEncryptionKeyChange(&state, refused, stored)
		left := state.encryptionKeyChanges[alice].left
		expected := common.ENCRYPTION_KEY_CHANGES_MAX - (stored ? 2 : 1)
		assert(left == expected, fmt.tprintf("expected %d changes left, got %d", expected, left))
	}
	taken, free = MainRouterState_takeEncryptionKeyChange(&state, alice, bundle, later)
	assert(free && taken == {}, "expected the bundle free once it is stored")

	// A device with its full allowance is like one that has never published: nothing is kept.
	for _ in 0 ..< 3 {
		MainRouterState_returnEncryptionKeyChange(&state, alice)
	}
	MainRouterState_returnEncryptionKeyChange(&state, {})
	assert(
		len(state.encryptionKeyChanges) == 2 && alice not_in state.encryptionKeyChanges,
		"expected alice's device dropped, and nothing for no device",
	)
	for index in 0 ..< 20 {
		madeUp := EncryptionKeyDevice{1, {1 = u8(index + 1)}}
		change, allowed := MainRouterState_takeEncryptionKeyChange(&state, madeUp, bundle, later)
		assert(allowed, "expected a device that has never published to have changes")
		MainRouterState_settleEncryptionKeyChange(&state, change, stored = false)
	}
	assert(len(state.encryptionKeyChanges) == 2, "expected nothing kept of made-up devices")

	// Two of a new device's bundles wait at once, and the first is refused.
	first, _ := MainRouterState_takeEncryptionKeyChange(&state, alice, bundle, later)
	second, _ := MainRouterState_takeEncryptionKeyChange(&state, alice, fields[0], later)
	MainRouterState_settleEncryptionKeyChange(&state, first, stored = false)
	again, _ := MainRouterState_takeEncryptionKeyChange(&state, alice, bundle, later)
	assert(
		second.device == alice && again.device == alice,
		"expected the refused bundle to cost a change when it comes again",
	)
}

@(test)
testMainRouterFetchUserKeysAnswersOnlyTheRequester :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients, alicePrivateKey := routerKeysTestConnect(&h)
	defer routerVoiceTestDisconnectAll(clients[:])

	userIDs := routerKeysTestIDs(ROUTER_KEYS_TEST_ALICE, 99)
	defer delete(userIDs)
	routerTestSendSealed(
		&h,
		&clients[1].transport,
		2,
		.ClientFetchUserKeys,
		common.ClientFetchUserKeysPayload{userIds = userIDs},
	)
	query := routerPollDatabaseQuery(&h)
	defer IPC__database_query_request_deinit(query.request)
	request, ok := query.request.(common.DatabaseFetchUserKeysRequest)
	// #103 (D17): the statement decides what bob may see, so it must know who asks.
	assert(
		ok &&
		request.requesterUserId == ROUTER_KEYS_TEST_BOB &&
		len(request.userIds) == 2 &&
		request.userIds[0] == ROUTER_KEYS_TEST_ALICE &&
		request.userIds[1] == 99 &&
		!request.digestsOnly,
		fmt.tprintf("expected bob's fetch of alice and 99, got %v", query),
	)

	bundle := routerKeysTestBundle(&h, alicePrivateKey)
	aliceKey, _ := common.identityPublicKeyFromPrivateKey(alicePrivateKey)
	keys := make([dynamic]common.UserKeyBundle, 0, 1)
	append(
		&keys,
		common.UserKeyBundle_fromDeviceKeyBundle(bundle, aliceKey, ROUTER_KEYS_TEST_ALICE),
	)
	missing := make([dynamic]int, 0, 1)
	append(&missing, 99)
	outdated := make([dynamic]int, 0, 1)
	append(&outdated, 98)
	response := common.DatabaseQueryResponse {
		success = true,
		result = common.DatabaseFetchUserKeysResult {
			keys = keys,
			missingUserIds = missing,
			outdatedUserIds = outdated,
		},
	}
	expected := keys[0]
	// handleDatabaseResult frees the response.
	MainRouterState_handleDatabaseResult(&h.pm, &h.state, query.request_id, response)

	drain := routerVoiceTestDrain(&h, clients[:])
	defer RouterVoiceTestDrain_deinit(&drain)
	answer := routerAdminTestDecode(&drain, 2, .ServerUserKeys, common.ServerUserKeysPayload)
	defer common.ServerUserKeysPayload_deinit(&answer)
	assert(
		len(answer.keys) == 1 &&
		answer.keys[0] == expected &&
		len(answer.missingUserIds) == 1 &&
		answer.missingUserIds[0] == 99 &&
		len(answer.outdatedUserIds) == 1 &&
		answer.outdatedUserIds[0] == 98,
		fmt.tprintf("expected alice's bundle, 99 missing and 98 outdated, got %v", answer),
	)
	assert(len(drain.packets) == 1, "expected the answer only for the session that asked")
}

// Protocol 43 (#259): a digest request reaches the same statement, as the same requester, with
// digestsOnly, and only the session that asked gets the digests.
@(test)
testMainRouterFetchUserKeyDigestsAnswersOnlyTheRequester :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients, alicePrivateKey := routerKeysTestConnect(&h)
	defer routerVoiceTestDisconnectAll(clients[:])

	userIDs := routerKeysTestIDs(ROUTER_KEYS_TEST_ALICE, 99, 98)
	defer delete(userIDs)
	routerTestSendSealed(
		&h,
		&clients[1].transport,
		2,
		.ClientFetchUserKeyDigests,
		common.ClientFetchUserKeyDigestsPayload{userIds = userIDs},
	)
	query := routerPollDatabaseQuery(&h)
	defer IPC__database_query_request_deinit(query.request)
	request, ok := query.request.(common.DatabaseFetchUserKeysRequest)
	assert(
		ok &&
		request.digestsOnly &&
		request.requesterUserId == ROUTER_KEYS_TEST_BOB &&
		len(request.userIds) == 3 &&
		request.userIds[0] == ROUTER_KEYS_TEST_ALICE &&
		request.userIds[1] == 99 &&
		request.userIds[2] == 98,
		fmt.tprintf("expected bob's digest fetch of the three, got %v", query),
	)

	bundle := routerKeysTestBundle(&h, alicePrivateKey)
	aliceKey, _ := common.identityPublicKeyFromPrivateKey(alicePrivateKey)
	expected := common.UserKeyBundle_digest(
		common.UserKeyBundle_fromDeviceKeyBundle(bundle, aliceKey, ROUTER_KEYS_TEST_ALICE),
	)
	digests := make([dynamic]common.UserKeyDigest, 0, 1)
	append(&digests, expected)
	// handleDatabaseResult frees the response.
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		query.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseFetchUserKeysResult {
				digests = digests,
				missingUserIds = routerKeysTestIDs(99),
				outdatedUserIds = routerKeysTestIDs(98),
			},
		},
	)

	drain := routerVoiceTestDrain(&h, clients[:])
	defer RouterVoiceTestDrain_deinit(&drain)
	answer := routerAdminTestDecode(
		&drain,
		2,
		.ServerUserKeyDigests,
		common.ServerUserKeyDigestsPayload,
	)
	defer common.ServerUserKeyDigestsPayload_deinit(&answer)
	assert(
		len(answer.digests) == 1 &&
		answer.digests[0] == expected &&
		len(answer.missingUserIds) == 1 &&
		answer.missingUserIds[0] == 99 &&
		len(answer.outdatedUserIds) == 1 &&
		answer.outdatedUserIds[0] == 98,
		fmt.tprintf("expected alice's digest, 99 missing and 98 outdated, got %v", answer),
	)
	assert(len(drain.packets) == 1, "expected the answer only for the session that asked")
}

// A digest request the database could not answer is a protocol error, like the fetch.
@(test)
testMainRouterFetchUserKeyDigestsReportsAFailedQuery :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients, _ := routerKeysTestConnect(&h)
	defer routerVoiceTestDisconnectAll(clients[:])
	userIDs := routerKeysTestIDs(ROUTER_KEYS_TEST_ALICE)
	defer delete(userIDs)
	routerTestSendSealed(
		&h,
		&clients[1].transport,
		2,
		.ClientFetchUserKeyDigests,
		common.ClientFetchUserKeyDigestsPayload{userIds = userIDs},
	)
	query := routerPollDatabaseQuery(&h)
	defer IPC__database_query_request_deinit(query.request)
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		query.request_id,
		common.DatabaseQueryResponse{success = false, message = strings.clone("down")},
	)
	drain := routerVoiceTestDrain(&h, clients[:])
	defer RouterVoiceTestDrain_deinit(&drain)
	assert(
		len(drain.packets) == 1 &&
		routerAdminTestCount(&drain, 2, .ServerProtocolError) == 1,
		"expected one protocol error for bob",
	)
}

@(test)
testMainRouterFetchUserKeysRefusesInvalidLists :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients, _ := routerKeysTestConnect(&h)
	defer routerVoiceTestDisconnectAll(clients[:])

	tooMany := make([dynamic]int, 0, common.USER_KEYS_FETCH_MAX + 1)
	defer delete(tooMany)
	for index in 0 ..= common.USER_KEYS_FETCH_MAX {
		append(&tooMany, index + 1)
	}
	empty: [dynamic]int
	duplicate := routerKeysTestIDs(3, 4, 3)
	defer delete(duplicate)
	zero := routerKeysTestIDs(3, 0)
	defer delete(zero)
	negative := routerKeysTestIDs(-1)
	defer delete(negative)
	cases := [?][dynamic]int{empty, tooMany, duplicate, zero, negative}
	// Protocol 43: the digest request takes the same lists and refuses the same ones.
	for digests in ([2]bool{false, true}) {
		for userIDs, index in cases {
			if digests {
				routerTestSendSealed(
					&h,
					&clients[0].transport,
					1,
					.ClientFetchUserKeyDigests,
					common.ClientFetchUserKeyDigestsPayload{userIds = userIDs},
				)
			} else {
				routerTestSendSealed(
					&h,
					&clients[0].transport,
					1,
					.ClientFetchUserKeys,
					common.ClientFetchUserKeysPayload{userIds = userIDs},
				)
			}
			routerTestExpectNoDatabaseQuery(
				&h,
				fmt.tprintf("expected invalid list %d to reach no statement", index),
			)
			drain := routerVoiceTestDrain(&h, clients[:])
			routerKeysTestExpectProtocolError(
				&drain,
				1,
				common.USER_KEYS_INVALID_REQUEST_MESSAGE,
			)
			RouterVoiceTestDrain_deinit(&drain)
		}
	}

	// Exactly USER_KEYS_FETCH_MAX IDs is allowed.
	resize(&tooMany, common.USER_KEYS_FETCH_MAX)
	routerTestSendSealed(
		&h,
		&clients[0].transport,
		1,
		.ClientFetchUserKeys,
		common.ClientFetchUserKeysPayload{userIds = tooMany},
	)
	query := routerPollDatabaseQuery(&h)
	defer IPC__database_query_request_deinit(query.request)
	request, ok := query.request.(common.DatabaseFetchUserKeysRequest)
	assert(
		ok && len(request.userIds) == common.USER_KEYS_FETCH_MAX,
		fmt.tprintf("expected a fetch of %d IDs, got %v", common.USER_KEYS_FETCH_MAX, query),
	)
}
