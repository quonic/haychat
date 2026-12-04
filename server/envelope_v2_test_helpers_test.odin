package server

import "../common"
import "core:crypto/mlkem"

// Protocol 40 (#247): every envelope a client seals is version 2, with an ML-KEM-768 key per
// recipient. A fresh key's encapsulation half for sealing in tests, from the temporary
// allocator (the tests never open what they seal with it).
serverTestKEMKey :: proc() -> ^mlkem.Encapsulation_Key {
	seed, seedOK := common.generateKEMSeed()
	assert(seedOK, "expected an ML-KEM seed")
	decapsulationKey: mlkem.Decapsulation_Key
	defer mlkem.decapsulation_key_clear(&decapsulationKey)
	_, keyOK := common.kemKeyPairFromSeed(seed, &decapsulationKey)
	assert(keyOK, "expected an ML-KEM key")
	encapsulationKey := new(mlkem.Encapsulation_Key, context.temp_allocator)
	mlkem.encapsulation_key_set_decaps(encapsulationKey, &decapsulationKey)
	return encapsulationKey
}
