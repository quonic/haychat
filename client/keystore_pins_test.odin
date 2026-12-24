package client

import "../common"
import "core:strings"

// What a server's answer with this bundle alone would leave of an account, without the ML-KEM key
// in memory.
testKeyPin :: proc(bundle: common.UserKeyBundle, verified := false) -> KeyPin {
	pin := KeyPin_init(bundle.userId, bundle.identityPublicKey, 1_731_600_000)
	pin.verified = verified
	pinned := KeyPinBundle {
		deviceKey           = common.DevicePublicKeyBytes(bundle.identityPublicKey),
		encryptionPublicKey = bundle.encryptionPublicKey,
		createdAt           = bundle.createdAt,
		kemAlgorithm        = bundle.kemAlgorithm,
	}
	if bundle.kemAlgorithm != .None {
		pinned.kemDigest = common.kemPublicKeyDigest(bundle.kemPublicKey)
	}
	append(&pin.bundles, pinned)
	return pin
}

// Everything that the key store keeps of a pin, to compare two of them. Temporary.
testKeyPinText :: proc(pin: ^KeyPin) -> string {
	store := KeyStore {
		loaded = true,
		pins   = make([dynamic]KeyPin, 0, 1, context.temp_allocator),
	}
	append(&store.pins, pin^)
	data, ok := keyStoreEncode(store)
	assert(ok, "expected the pin to encode")
	defer delete(data)
	return strings.clone(string(data), context.temp_allocator)
}

// The account's pin goes, as if this client had never heard of its key.
testRemovePin :: proc(store: ^KeyStore, userID: int) {
	if index := KeyStore_pinIndex(store^, userID); index >= 0 {
		KeyPin_deinit(&store.pins[index])
		ordered_remove(&store.pins, index)
	}
}
