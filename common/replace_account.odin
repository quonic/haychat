package common

// Somebody's new account in the place of their old one (protocol 62, #467).
//
// Whoever lost their computer and has no passphrase makes a new account, and proves to an admin
// in a call who they are. The admin picks the new account in the old one's row, and
// ClientAdminReplaceAccount does the rest in one transaction
// (server/database_replace_account.odin):
//
// - The old account is banned, with all that a ban does, gives up its name ("bob" is "bob (old)"
//   from then on) and stops being an admin. Its other roles and its messages stay with it.
// - The new one gets the old one's name and name lock, its restriction, and, besides what it has,
//   its roles and its rooms. Not the encrypted ones: only their managers can let anybody in, so
//   the answer names them and who that is.
//
// The server says nothing to anybody about the two being the same person, and no check mark
// moves: the other members see a new account and compare its safety number as with any other.
//
// An account that was banned before left its encrypted rooms then, and nobody can say which they
// were (wasBanned). One that has a new account already is refused until somebody unbans it. The
// invite codes that it made go on working, as after any ban, so the answer counts them.
//
// The same message with confirmed false asks what would happen. The server then does all of it and
// takes it back, so that the answer is the one that the change gives.

// ClientAdminListNewAccounts: no fields. For admins; answered by ServerAdminNewAccounts.
ClientAdminListNewAccountsPayload :: struct {}

// Most accounts one ServerAdminNewAccounts names.
ADMIN_NEW_ACCOUNTS_MAX :: 200

// When an account was made, as PostgreSQL timestamptz text. Owned once decoded.
AdminNewAccount :: struct {
	userId:    int,
	createdAt: string,
}

AdminNewAccounts_deinit :: proc(accounts: ^[dynamic]AdminNewAccount) {
	for account in accounts {
		delete(account.createdAt)
	}
	delete(accounts^)
	accounts^ = nil
}

// ServerAdminNewAccounts: the newest accounts, newest first. Not those from before the server
// wrote down when an account is made (migration 40). It is not in UserSummary, because everybody
// gets that.
ServerAdminNewAccountsPayload :: struct {
	accounts: [dynamic]AdminNewAccount,
}

// ClientAdminReplaceAccount: admins only. newUserId may be the sender's own account (an admin who
// lost a computer, and whom an operator made an admin again), oldUserId never. confirmed false asks
// what would happen and changes nothing. Answered by ServerAdminReplacedAccount, or by a
// ServerProtocolError with the reason, and then nothing has changed.
ClientAdminReplaceAccountPayload :: struct {
	oldUserId: int,
	newUserId: int,
	confirmed: bool,
}

// An encrypted room of the old account in which the new one is not. managerIds are those who can
// let it in, without banned ones; membersCanAdd is set where every member can. Neither, when the
// old account was the last who could.
AdminReplacedAccountRoom :: struct {
	roomId:        int,
	name:          string,
	managerIds:    [dynamic]int,
	membersCanAdd: bool,
	youCanAdd:     bool, // The admin who asks is one of them
}

// ServerAdminReplacedAccount: what the change did, or (confirmed false) would do. Owned once
// decoded.
ServerAdminReplacedAccountPayload :: struct {
	oldUserId:         int,
	newUserId:         int,
	confirmed:         bool,
	name:              string, // The old account's until now, the new one's from then on
	oldName:           string, // What the old account is called from then on
	roleIds:           [dynamic]int, // What the new one did not have yet, without admin
	becomesAdmin:      bool,
	isRestricted:      bool, // The new account, after it
	restrictedChanged: bool,
	roomsAdded:        int,
	// The old account was banned before, so encryptedRooms lacks those that it left then.
	wasBanned:         bool,
	inviteCodes:       int, // Of the old account, those that still work
	encryptedRooms:    [dynamic]AdminReplacedAccountRoom,
	// Encrypted rooms that still list the old account, as in ServerAdminActionResult.
	failedRoomIds:     [dynamic]int,
}

ServerAdminReplacedAccountPayload_deinit :: proc(payload: ^ServerAdminReplacedAccountPayload) {
	delete(payload.name)
	delete(payload.oldName)
	delete(payload.roleIds)
	for room in payload.encryptedRooms {
		delete(room.name)
		delete(room.managerIds)
	}
	delete(payload.encryptedRooms)
	delete(payload.failedRoomIds)
	payload^ = {}
}

// What the person reads who still tries the old account, and the reason on the list of bans.
REPLACED_ACCOUNT_BAN_REASON :: "You have a new account on this server"

// ── Database IPC ─────────────────────────────────────────────────────────────────────────

DatabaseReplaceAccountRequest :: struct {
	actorUserId:             int,
	oldUserId:               int,
	newUserId:               int,
	confirmed:               bool,
	serverIdentityPublicKey: IdentityPublicKeyBytes, // As for a ban
}

// Everything is owned, and set only when outcome is Applied, except answer.name: when it is
// AlreadyReplaced, that is what the new account it has already is called, if that is still there.
// changes has the two accounts as they are afterwards, the old one first with the encrypted rooms
// it left, the new one with the Public rooms it joined (addedRoomIDs), and the other memberships
// that changed. After a question (answer.confirmed false) none of it is true, and the router drops
// it.
DatabaseReplaceAccountResult :: struct {
	outcome: DatabaseAdminOutcome,
	answer:  ServerAdminReplacedAccountPayload,
	changes: DatabaseAccountChangesResult,
}
