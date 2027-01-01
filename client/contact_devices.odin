package client

import "../common"
import "core:fmt"
import "core:slice"
import "core:strings"

// What a person's contacts see of their devices (#86, docs/plan/2026-12-24-multi-device.md, 5.6): a
// grey line in the direct conversation when one was added or removed, and when each came in the
// dialog that compares keys. Nothing here warns or asks: a contact could do nothing about it.

// The times are what the person's own computers said, or when this one heard of the device, if that
// does not fit what it knew (keystore_pin_heard.odin). Texts are temporary.
ContactDeviceLine :: struct {
	at:        i64, // Unix seconds
	lineID:    int, // Negative, the same for the same change as long as the devices are the same
	text:      string,
	isRemoval: bool,
}

// The changes of the peer's devices, oldest first. The account's own first entry is none of them:
// that computer was there from the start. Nor is the key that it gets when the account is protected
// with a passphrase: it is still the same computer, and which one that is was decided when this
// computer first heard of it (common.KnownDeviceLists.successor). A device that says later that it
// came then has its line. Without a pin there are none. No device goes before it came.
contactDeviceLines :: proc(
	state: ^State,
	serverID, userID: int,
	name: string,
	allocator := context.temp_allocator,
) -> [dynamic]ContactDeviceLine {
	lines := make([dynamic]ContactDeviceLine, allocator)
	pin := State_contactPin(state, serverID, userID)
	if pin == nil {
		return lines
	}
	name := common.nameInText(name)
	accountDevice := common.DevicePublicKeyBytes(pin.known.accountKey)
	after, _, wasLeft := common.KnownDeviceLists_deviceAfterAccountKey(&pin.known)
	for device, index in pin.known.devices {
		if device.deviceKey == accountDevice {
			continue
		}
		addedAt := contactDeviceTime(device.addedAt)
		if heardAt := KeyPin_heardLateAt(pin^, device.deviceKey); heardAt != 0 {
			addedAt = heardAt
		}
		if !wasLeft || device.deviceKey != after.deviceKey {
			text := fmt.aprintf("%s added a device.", name, allocator = allocator)
			if day, _ := contactDeviceOtherDay(pin^, device); len(day) > 0 {
				text = fmt.aprintf(
					"%s added a device, dated %s.",
					name,
					day,
					allocator = allocator,
				)
			}
			append(
				&lines,
				ContactDeviceLine {
					at = addedAt,
					lineID = -(2 * index + 1),
					text = text,
				},
			)
		}
		if device.removedAt != 0 {
			append(
				&lines,
				ContactDeviceLine {
					at = max(contactDeviceTime(device.removedAt), addedAt),
					lineID = -(2 * index + 2),
					text = fmt.aprintf("%s removed a device.", name, allocator = allocator),
					isRemoval = true,
				},
			)
		}
	}
	slice.stable_sort_by(lines[:], proc(a, b: ContactDeviceLine) -> bool {
		return a.at < b.at
	})
	return lines
}

// Two clocks that differ by less say the same of a day.
@(private = "file")
CONTACT_DEVICE_CLOCKS_SECONDS :: 24 * 60 * 60

// The day that a device is dated, and the one on which this computer heard of it, if those are not
// the same, or "". Nothing says why: the contact's clock may be wrong or this one's, a server may
// have been slow to tell, or somebody who has the account's key wrote the date. All of that looks
// the same from here.
@(private = "file")
contactDeviceOtherDay :: proc(
	pin: KeyPin,
	device: common.DeviceEntry,
) -> (
	dated: string,
	heard: string,
) {
	heardAt := KeyPin_heardLateAt(pin, device.deviceKey)
	if heardAt - contactDeviceTime(device.addedAt) < CONTACT_DEVICE_CLOCKS_SECONDS {
		return "", ""
	}
	return messageDeviceDate(device.addedAt), messageDeviceDate(u64(heardAt))
}

// Any number can be signed as a time.
contactDeviceTime :: proc(seconds: u64) -> i64 {
	return i64(min(seconds, u64(max(i64))))
}

State_contactPin :: proc(state: ^State, serverID, userID: int) -> ^KeyPin {
	index := State_e2eeServerIndex(state^, serverID)
	if index < 0 || userID <= 0 {
		return nil
	}
	pin, hasPin := KeyStore_pin(&state.e2ee[index].store, userID)
	return hasPin ? pin : nil
}

// The line of a transcript about something that nobody wrote.
transcriptEventLine :: proc(lineID: int, text: string) -> TranscriptLine {
	return TranscriptLine{messageID = lineID, content = text, placeholder = true, isEvent = true}
}

// Below every line of a device.
CONTACT_RESTORED_LINE_ID :: -(2 * common.DEVICES_EVER_MAX + 1)

// What this computer may not know of a contact, because it was set up from a backup and they have
// not written since (KeyPin.restoredFrom), or "".
contactRestoredNote :: proc(
	state: ^State,
	serverID, userID: int,
	name: string,
	allocator := context.temp_allocator,
) -> string {
	pin := State_contactPin(state, serverID, userID)
	if pin == nil || pin.restoredFrom <= 0 {
		return ""
	}
	name := common.nameInText(name)
	store := &state.e2ee[State_e2eeServerIndex(state^, serverID)].store
	if entry := KeyStore_takenBackOf(store, userID); entry != nil && entry.key {
		return fmt.aprintf(
			"This computer has the key of %s only from %s, which was lost. Compare the numbers " +
			"with %s before you write anything secret.",
			name,
			State_deviceTitleInText(state, entry.deviceKey),
			name,
			allocator = allocator,
		)
	}
	return fmt.aprintf(
		"This computer was set up from a backup of %s. If %s has removed a device since, it " +
		"learns that with the next message from %s.",
		messageDeviceDate(u64(pin.restoredFrom)),
		name,
		name,
		allocator = allocator,
	)
}

// "You compared the numbers on Work laptop, on 2026-12-31 or earlier", or "" when they were compared
// here, or not at all. The day is when this computer heard of it, that of the key backup which said
// so, or when a copy of the profile became a computer of its own. The computer is named that
// compared them, and if this one has it from a third, that one too: it may be the third's word
// alone.
contactVerifiedElsewhere :: proc(
	state: ^State,
	serverID, userID: int,
	allocator := context.temp_allocator,
) -> string {
	pin := State_contactPin(state, serverID, userID)
	source := pin != nil ? KeyPin_verifiedBy(pin^) : nil
	if source == nil {
		return ""
	}
	teller := State_deviceTitleInText(state, source.deviceKey)
	day := messageDeviceDate(u64(source.verifiedAt))
	if source.viaCount == 0 {
		return fmt.aprintf(
			"You compared the numbers on %s, on %s or earlier",
			teller,
			day,
			allocator = allocator,
		)
	}
	return fmt.aprintf(
		"You compared the numbers on %s, on %s or earlier. This computer has that from %s",
		State_deviceTitleInText(state, source.via[source.viaCount - 1]),
		day,
		teller,
		allocator = allocator,
	)
}

// A device's title within a sentence, and where it got that name if not from the user here: a
// stolen computer can call itself like any other. Temporary or static.
@(private = "file")
State_deviceTitleInText :: proc(
	state: ^State,
	deviceKey: common.DevicePublicKeyBytes,
) -> string {
	title := State_deviceTitle(state, deviceKey)
	if title == DEVICE_WITHOUT_NAME {
		return "a computer without a name"
	}
	if namedOn := State_deviceNamedOn(state, deviceKey); len(namedOn) > 0 {
		return fmt.tprintf("%s (named on %s)", title, namedOn)
	}
	return title
}

// "3 devices: since 2026-05-12, since 2026-11-30, since 2027-01-03", for the dialog that compares
// keys, or "" for an account that has never said which it has. A device whose date does not fit has
// the day on which this computer heard of it too: "since 2026-03-03 (known here since 2026-12-31)".
contactDevicesText :: proc(
	state: ^State,
	serverID, userID: int,
	allocator := context.temp_allocator,
) -> string {
	pin := State_contactPin(state, serverID, userID)
	if pin == nil || len(pin.known.devices) == 0 {
		return ""
	}
	buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
	devices := common.activeDevices(pin.known.accountKey, pin.known.devices[:], &buffer)
	for &device in devices {
		device.addedAt = common.KnownDeviceLists_deviceKnownSince(&pin.known, device.deviceKey)
	}
	slice.sort_by(devices, proc(a, b: common.DeviceEntry) -> bool {
		return a.addedAt < b.addedAt
	})
	builder := strings.builder_make(allocator)
	fmt.sbprintf(&builder, "%d %s", len(devices), len(devices) == 1 ? "device" : "devices")
	separator := ": "
	for device in devices {
		if day := messageDeviceDate(device.addedAt); len(day) > 0 {
			fmt.sbprintf(&builder, "%ssince %s", separator, day)
			separator = ", "
		}
		if _, heard := contactDeviceOtherDay(pin^, device); len(heard) > 0 {
			fmt.sbprintf(&builder, " (known here since %s)", heard)
		}
	}
	return strings.to_string(builder)
}
