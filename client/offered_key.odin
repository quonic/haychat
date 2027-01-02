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

// The texts are for somebody who does not know what a key is, and who proves who they are to the
// person who runs the server with their voice or face.
OFFERED_KEY_TITLE :: "Was it you who set a new passphrase for your account?"
// Of the computer that came with a passphrase that was not the user's.
OFFERED_KEY_REFUSED_TITLE :: "A computer on your account may not be yours."
OFFERED_KEY_REFUSED_NOTICE_TEXT ::
	"You said that it was not you who set the new passphrase. If that computer is not yours, remove " +
	"it. For the rest, click \"What you have to do…\" in Settings → Devices."
// Instead of ACCOUNT_PASSPHRASE_WRONG_TEXT: the user may have typed the one of the other computer.
OFFERED_KEY_WRONG_TEXT ::
	"This is not the passphrase of this computer. A new one was set on another computer. It works " +
	"here only after you have said that it was you."

// What the user is told who did not set the passphrase, and has to do (DevicesPage.NotMine), in the
// order in which they can: one click stops the other one for now, and the new account may need an
// invite from the admin.
NOT_MINE_TITLE :: "Somebody else can use your account."
NOT_MINE_ABOUT ::
	"They can come back at any time, also after you have removed their computer. That cannot be " +
	"undone for this account, so you need a new one."
NOT_MINE_REMOVE_TEXT :: "1.  Remove every computer that is not yours. That stops them for now."
// When account.dat was lost.
NOT_MINE_MISSING_TEXT ::
	"This computer cannot do that now. Start HayChat on another computer of yours, or use a key " +
	"backup. If you have neither, go on with step 2."
NOT_MINE_NO_OTHER_TEXT :: "No other computer is on your account now. Look here again later."
NOT_MINE_NEW_ACCOUNT_STEP :: 1 // Which of these has the button for it
NOT_MINE_STEPS := [?]string {
	"2.  Talk to the person who runs your server (an admin), by voice or camera, so that they hear " +
	"or see that it is you. Do not only write: somebody else can write in your name. If you are on " +
	"several servers, talk to the admin of each.",
	"3.  Make a new account, and use only that one from now on.",
	"4.  Tell the admin the name of the new account: with \"Has a new account…\" they ban the old one " +
	"and give the new one its roles and rooms.",
	"5.  Tell your friends, by voice or camera too.",
}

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

// Whether a copy from another computer is taken without a question: only when the account key is
// here in no form (account.dat was lost), so there is nothing to keep. And then never the copy that
// waits or that the user did not want, nor one that counts for more than that.
//
// With a key here every copy that counts for more is asked about, whoever sends it. That the user
// has given its sender a name, or has said "It was me" of it, says nothing of the passphrase, and
// the time in a copy is the word of whoever made it.
State_takesUnasked :: proc(state: ^State, locked: LockedAccountKey) -> bool {
	if !State_accountKeyIsMissing(state) {
		return false
	}
	offered, answer := Config_offeredKey(state.config)
	return answer == .None || lockedKeyCountsMore(offered, locked)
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
	if device, found := State_offeredKeyDevice(state, offered, devices); found {
		notice.device = device
	}
	notice.text = fmt.tprintf(
		"It was set%s on another computer that uses your account. If it was you, this computer uses " +
		"it too from now on. If it was not you, HayChat shows you what to do. Until you answer, the " +
		"new passphrase does not work here.",
		offeredKeyDayText(offered),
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

// Whether a computer that was removed offers the way back, with the account key that it still has:
// while a copy of a passphrase waits for the user's answer, or they have said no to it. Else the
// user mostly removed it themselves, and whoever has a lost computer would undo that with one
// click.
State_canReturnWithKey :: proc(state: ^State) -> bool {
	if len(state.config.private_key) == 0 && state.config.lockedKey == {} {
		return false
	}
	_, answer := Config_offeredKey(state.config)
	return answer != .None
}
