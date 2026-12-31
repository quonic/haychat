package client

import "../common"

// Which of the account's devices are online, and when each was last here, as each server says it
// (protocol 57, #86, common/device_protocol.odin). It is told only to the account's own devices,
// and only when there are several. A server can say what it likes: which devices there are comes
// from the signed lists alone, and this is only shown beside them (Settings → Devices).

// ServerAccountDevices. A device of this account that has just come may hold keys that this one
// lacks, so it is asked as another member would be (State_roomChainsMemberOnline).
State_receiveAccountDevices :: proc(
	state: ^State,
	serverID: int,
	devices: []common.AccountDevice,
) {
	e2ee := State_e2eeServer(state, serverID)
	ownKey, _ := Config_deviceKey(state.config)
	hasCome := false
	for device in devices {
		hasCome ||=
			device.isOnline &&
			device.deviceKey != ownKey &&
			!accountDeviceIsOnline(e2ee.accountDevices[:], device.deviceKey)
	}
	clear(&e2ee.accountDevices)
	append(&e2ee.accountDevices, ..devices)
	State_ownMessageSession(state, serverID).knowsDevices = true
	State_ownDevicesCame(state, serverID, devices)
	if hasCome {
		State_roomChainsMemberOnline(state, serverID, State_selfUserID(state, serverID))
	}
}

@(private = "file")
accountDeviceIsOnline :: proc(
	devices: []common.AccountDevice,
	deviceKey: common.DevicePublicKeyBytes,
) -> bool {
	for device in devices {
		if device.deviceKey == deviceKey {
			return device.isOnline
		}
	}
	return false
}

// The session ended: nobody is known to be online.
State_forgetOnlineDevices :: proc(state: ^State, serverID: int) {
	index := State_e2eeServerIndex(state^, serverID)
	if index < 0 {
		return
	}
	for &device in state.e2ee[index].accountDevices {
		device.isOnline = false
	}
}

// What all servers say of one device: online on one of them, and the last day on any of them (days
// since 1970, 0 when none knows).
State_deviceSeen :: proc(
	state: ^State,
	deviceKey: common.DevicePublicKeyBytes,
) -> (
	seen: common.AccountDevice,
) {
	seen.deviceKey = deviceKey
	for e2ee in state.e2ee {
		for device in e2ee.accountDevices {
			if device.deviceKey == deviceKey {
				seen.isOnline ||= device.isOnline
				seen.lastSeenDay = max(seen.lastSeenDay, device.lastSeenDay)
			}
		}
	}
	return
}
