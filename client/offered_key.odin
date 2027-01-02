package client

import "../common"
import "core:fmt"
import "core:strings"

// A passphrase that was set on another computer, before this one takes it (#463, docs/plan/
// 2026-12-24-multi-device.md 12.2 "Asking first"). Whoever has a copy of the account key from when
// it had no passphrase can set one. A computer that took it unasked deleted the only thing with
// which its owner can still remove the other one. So it keeps what it has, and asks.
//
// - One copy waits, the one that counts most, in config.json. That is all: nothing of the account
//   is different until the answer.
// - Yes takes it (State_takeLockedKey). No keeps what is here, and the copy, so that it is known
//   when it comes again, and for the user who says afterwards that it was them.
// - After a no only a later copy is asked about.

OfferedKeyAnswer :: enum u8 {
	None, // No copy is there
	Open, // The user has not said anything yet
	Refused, // They have said that it was not them
}

OFFERED_KEY_TITLE :: "Was it you who set a new passphrase for your account?"
OFFERED_KEY_REFUSED_NOTICE_TEXT ::
	"You said that it was not you who set the passphrase. Remove that computer: this one can do it, " +
	"because your account's key is still on it. Then make a new account. Whoever set the " +
	"passphrase has the key of this one for good."
// Instead of ACCOUNT_PASSPHRASE_WRONG_TEXT: the user may have typed the one of the other computer.
OFFERED_KEY_WRONG_TEXT ::
	"This is not the passphrase that this computer has. Another one was set on another computer. " +
	"It only counts here once you have said that it was you."

// What the user is told who did not set the passphrase, and has to do (DevicesPage.NotMine).
NOT_MINE_TITLE :: "Somebody else has your account's key."
NOT_MINE_ABOUT ::
	"This computer did not take their passphrase. Your account's key is still on it, so you can " +
	"remove computers and tell people. But whoever set the passphrase has the key for good. They " +
	"can add a computer again at any time, and nobody can take the key away from them. So:"
NOT_MINE_REMOVE_TEXT ::
	"1.  Remove every computer that is not yours. It can then no longer sign in or read new messages."
NOT_MINE_NO_OTHER_TEXT :: "No other computer is on your account now. Look here again later."
NOT_MINE_ACCOUNT_TEXT ::
	"2.  Make a new account, and use that one from now on. This one does not become safe again."
NOT_MINE_CONTACTS_TEXT ::
	"3.  Tell your contacts about the new account, with a call or when you meet. Messages from the " +
	"old one can be from whoever has its key."
NOT_MINE_BAN_TEXT :: "4.  Ask an admin of each of your servers to ban the old account."

// ── In the profile ───────────────────────────────────────────────

// The copy that another computer sent, if it still counts for more than the one that is here.
Config_offeredKey :: proc(
	config: Config,
) -> (
	offered: LockedAccountKey,
	answer: OfferedKeyAnswer,
) {
	if !common.decodeHexIntoBuffer(config.offered_locked_key, offered[:]) ||
	   !lockedKeyCountsMore(offered, config.lockedKey) {
		return {}, .None
	}
	return offered, config.offered_key_refused_at == 0 ? .Open : .Refused
}

Config_forgetOfferedKey :: proc(config: ^Config) {
	delete(config.offered_locked_key)
	config.offered_locked_key = ""
	config.offered_key_refused_at = 0
}

// Drops a copy that does not count any more, because this computer has it or a later one: also
// when the client ended between account.dat and config.json. Or that is none of this account.
// Whether something changed.
Config_tidyOfferedKey :: proc(config: ^Config) -> bool {
	if len(config.offered_locked_key) == 0 && config.offered_key_refused_at == 0 {
		return false
	}
	if offered, answer := Config_offeredKey(config^);
	   answer != .None && Config_isNewLockedKey(config^, offered) {
		return false
	}
	Config_forgetOfferedKey(config)
	return true
}

// Whether the copy takes the place of the one that waits or was refused, and the user is asked.
@(private = "file")
Config_isOffer :: proc(config: Config, locked: LockedAccountKey) -> bool {
	offered, answer := Config_offeredKey(config)
	switch answer {
	case .None:
		return true
	case .Open:
		return lockedKeyCountsMore(locked, offered)
	case .Refused:
		return(
			locked != offered &&
			LockedAccountKey_lockedAt(locked) > config.offered_key_refused_at \
		)
	}
	return false
}

// ── What comes from another computer ─────────────────────────────

// Keeps a copy that counts for more than the one that is here until the user has answered. Another
// one that waits is gone with that. False when it could not be written: then it has to come again.
State_offerLockedKey :: proc(state: ^State, locked: LockedAccountKey) -> (isDone: bool) {
	if !Config_isOffer(state.config, locked) {
		return true
	}
	next := Config_clone(state.config)
	defer Config_deinit(&next)
	Config_forgetOfferedKey(&next)
	locked := locked
	next.offered_locked_key = common.encodeBytesToHex(locked[:])
	if !State_changeDevices(state, &next) {
		return false
	}
	fmt.println("[Info] A passphrase was set on another computer. This one asks whether to take it")
	return true
}

// Whether a copy from another computer is taken without a question:
//
// - The account key is here in no form (account.dat was lost), so there is nothing to keep. But
//   never the very copy that the user did not want.
// - The user has said "It was me" of the computer that took the account key's place because of a
//   passphrase (OwnDeviceNoticeKind.NewKey), and this one is from then and comes from a computer
//   that they know.
State_takesUnasked :: proc(
	state: ^State,
	from: common.DevicePublicKeyBytes,
	locked: LockedAccountKey,
) -> bool {
	if State_accountKeyIsMissing(state) {
		offered, answer := Config_offeredKey(state.config)
		return answer != .Refused || locked != offered
	}
	if state.config.lockedKey != {} {
		return false
	}
	known := State_ownDeviceLists(state)
	after, account, isReplaced := common.KnownDeviceLists_deviceAfterAccountKey(known)
	lockedAt := LockedAccountKey_lockedAt(locked)
	own, _ := Config_deviceKey(state.config)
	return(
		isReplaced &&
		after.deviceKey != own &&
		Config_ownDeviceIndex(state.config, after.deviceKey) >= 0 &&
		Config_ownDeviceIndex(state.config, from) >= 0 &&
		account.removedAt >= lockedAt &&
		account.removedAt - lockedAt <= ACCOUNT_KEY_LEFT_WITHIN_SECONDS \
	)
}

// ── The user's answer ────────────────────────────────────────────

// Whether it was the user who set the passphrase of offered, the copy that they were asked about.
// Nothing happens when another one has come since: the question is about that now.
State_answerOfferedKey :: proc(
	state: ^State,
	offered: LockedAccountKey,
	isMine: bool,
) -> DeviceChange {
	current, answer := Config_offeredKey(state.config)
	if answer == .None || current != offered {
		return .Done
	}
	lockedAt := LockedAccountKey_lockedAt(offered)
	if isMine {
		isSameSecond := lockedAt == LockedAccountKey_lockedAt(state.config.lockedKey)
		switch State_takeLockedKey(state, offered) {
		case .Taken, .NotNew:
		case .NotSaved:
			return .NotSaved
		case .Refused:
			return .NotPossible
		}
		if isSameSecond {
			// What is noted of the others goes by the time alone (Config_setLockedKey). They say
			// it once more.
			State_askForEverything(state)
		}
		return .Done
	}
	if answer == .Refused {
		return .Done
	}
	next := Config_clone(state.config)
	defer Config_deinit(&next)
	// Somebody with the account key can date a copy years ahead. The user's own next passphrase
	// has an earlier time then, and is to be asked about all the same.
	next.offered_key_refused_at = clamp(lockedAt, 1, deviceNow())
	return State_changeDevices(state, &next) ? .Done : .NotSaved
}

// Yes, with the device that came with it (State_offeredKeyDevice), if there is one.
State_offeredKeyWasMine :: proc(
	state: ^State,
	offered: LockedAccountKey,
	device: common.DevicePublicKeyBytes,
) -> DeviceChange {
	State_answerOfferedKey(state, offered, true) or_return
	return device == {} || State_knowDevice(state, device) ? .Done : .NotSaved
}

// The device that took the account key's place once the passphrase of the copy was set, if the user
// has not said that they know it. Both come from one thing that was done, so it is asked only once.
State_offeredKeyDevice :: proc(
	state: ^State,
	offered: LockedAccountKey,
	devices: []common.DeviceEntry,
) -> (
	deviceKey: common.DevicePublicKeyBytes,
	found: bool,
) {
	known := State_ownDeviceLists(state)
	after, account, isReplaced := common.KnownDeviceLists_deviceAfterAccountKey(known)
	if !isReplaced ||
	   account.removedAt < LockedAccountKey_lockedAt(offered) ||
	   !State_deviceIsNews(state, devices, after.deviceKey) {
		return {}, false
	}
	return after.deviceKey, true
}

// The question (OwnDeviceNoticeKind.Offered), or none. Texts are temporary or static.
State_offeredKeyNotice :: proc(
	state: ^State,
	devices: []common.DeviceEntry,
) -> (
	notice: OwnDeviceNotice,
) {
	offered, answer := Config_offeredKey(state.config)
	if answer != .Open {
		return
	}
	notice.kind = .Offered
	notice.offered = offered
	notice.title = OFFERED_KEY_TITLE
	because := ""
	if device, found := State_offeredKeyDevice(state, offered, devices); found {
		notice.device = device
		title := State_deviceTitle(state, device)
		own, _ := Config_deviceKey(state.config)
		switch {
		case !state.config.device.isSet || Config_ownDeviceIndex(state.config, own) < 0:
			// This one went by the account key. The other one goes by the name that the user gave
			// to this one (State_ownDeviceNotice).
			because = " That computer has taken this one's place in your account."
		case title == DEVICE_WITHOUT_NAME:
			because = " One of your computers got a key of its own because of it."
		case:
			because = fmt.tprintf(" %s got a key of its own because of it.", title)
		}
	}
	keeps := " Until you answer, your account's key stays on this computer without a passphrase."
	if State_accountKeyIsMissing(state) {
		keeps = ""
	} else if Config_hasPassphrase(state.config) {
		keeps = " Until you answer, the passphrase from before goes on counting on this computer."
	}
	notice.text = fmt.tprintf(
		"It was set on another computer of your account%s.%s If it was you, this computer uses it " +
		"from now on too.%s",
		offeredKeyDayText(offered),
		because,
		keeps,
	)
	return
}

// " on 2027-01-02 14:03 UTC", or "" for a time that nobody has. Temporary.
offeredKeyDayText :: proc(offered: LockedAccountKey) -> string {
	lockedAt := LockedAccountKey_lockedAt(offered)
	if len(messageDeviceDate(lockedAt)) == 0 {
		return ""
	}
	return strings.concatenate({" on ", formatUnixTimeUTC(i64(lockedAt))}, context.temp_allocator)
}

// Why a job did not work (accountKeyErrorText), for a user who may know the passphrase that waits
// for their answer (static).
State_accountKeyErrorText :: proc(state: ^State, err: KeyBackupError, fromBackup: bool) -> string {
	if _, answer := Config_offeredKey(state.config);
	   err == .WrongPassphrase && !fromBackup && answer != .None {
		return OFFERED_KEY_WRONG_TEXT
	}
	return accountKeyErrorText(err, fromBackup)
}

// ── A computer that somebody removed ─────────────────────────────

// Whether a computer that was removed offers the way back, with the account key that it still has.
// Mostly the user removed it themselves, and a click would undo that. But if a passphrase was set
// that they have not called their own here, it can have been somebody else: there is a copy of it,
// or another computer took the account key's place.
State_canReturnWithKey :: proc(state: ^State) -> bool {
	if len(state.config.private_key) == 0 && state.config.lockedKey == {} {
		return false
	}
	if _, answer := Config_offeredKey(state.config); answer != .None {
		return true
	}
	known := State_ownDeviceLists(state)
	after, _, isReplaced := common.KnownDeviceLists_deviceAfterAccountKey(known)
	own, _ := Config_deviceKey(state.config)
	return(
		isReplaced &&
		after.deviceKey != own &&
		Config_ownDeviceIndex(state.config, after.deviceKey) < 0 \
	)
}
