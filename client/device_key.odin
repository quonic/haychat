package client

import "../common"
import "core:crypto"

// The key that this computer signs in, writes messages and signs its encryption keys with (#86,
// docs/plan/2026-12-24-multi-device.md). For the account's first computer it is the account key
// itself, so a profile needs nothing but its config.json. Another computer has a key of its own and
// is a device because a list signed by the account key says so (common/device_list.odin).
// The key and the lists are in config.json (config_devices.odin).

// In memory only, part of Config (json:"-").
ConfigDevice :: struct {
	isSet:      bool, // False: the device is the account key
	privateKey: common.IdentityPrivateKeyBytes,
	publicKey:  common.DevicePublicKeyBytes,
}

ConfigDevice_wipe :: proc(device: ^ConfigDevice) {
	crypto.zero_explicit(&device.privateKey, size_of(device.privateKey))
	device^ = {}
}

// This device's key pair and its account's public key. The caller wipes privateKey. False when the
// profile's identity key is missing or damaged. The computers of an account with a passphrase all
// have a key of their own (config_account.odin).
Config_deviceKeys :: proc(
	config: Config,
) -> (
	privateKey: common.IdentityPrivateKeyBytes,
	deviceKey: common.DevicePublicKeyBytes,
	accountKey: common.IdentityPublicKeyBytes,
	ok: bool,
) {
	accountKey = common.identityPublicKeyFromHex(config.public_key) or_return
	if config.device.isSet {
		return config.device.privateKey, config.device.publicKey, accountKey, true
	}
	privateKey = Config_accountPrivateKey(config) or_return
	return privateKey, common.DevicePublicKeyBytes(accountKey), accountKey, true
}

// The public part alone.
Config_deviceKey :: proc(config: Config) -> (deviceKey: common.DevicePublicKeyBytes, ok: bool) {
	if config.device.isSet {
		return config.device.publicKey, true
	}
	accountKey := common.identityPublicKeyFromHex(config.public_key) or_return
	return common.DevicePublicKeyBytes(accountKey), true
}
