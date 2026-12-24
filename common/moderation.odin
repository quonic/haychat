package common

import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

// The moderation log and the ban list (protocol 47, #113).
//
// Every action on an account or a role (grant or revoke admin, rename, kick, ban, unban,
// restrict, and creating, editing, deleting, moving and giving roles) writes one row to
// moderation_log in the statement that makes the change, whoever made it: an admin, a role with
// the permission, or an operator with one of the helpers in deploy/sql. Names are kept as they
// were, so an entry stays readable after a rename or a deleted role, and nothing deletes one.
// It holds no secret, invite code or message text. The roles that a new account gets from its
// invite code are in it since protocol 51 (#303), by whoever made the code.
//
// Admins read it (ClientAdminListModerationLog, paged like the removed files), all of it or what
// is about one account or done by one (ModerationLogFilter). Holders of BanMembers do not; they,
// and admins, get the bans there are (ClientAdminListBans, paged since protocol 51), with the
// reason and who set them, so that they can decide about lifting one.

// What a moderation log entry is about. The values are the database's (moderation_log.action)
// and the wire's, pinned in moderation_test.odin; new ones go at the end.
ModerationAction :: enum u8 {
	Unknown     = 0, // Never written; what a client shows for a newer server's value
	GrantAdmin  = 1,
	RevokeAdmin = 2,
	Rename      = 3, // newName "" when only the lock changed; nameLocked after it
	Kick        = 4,
	Ban         = 5, // Also a ban of a banned account, which replaces the reason
	Unban       = 6,
	Restrict    = 7,
	Unrestrict  = 8,
	CreateRole  = 9,
	EditRole    = 10, // newName "" when the name stayed
	DeleteRole  = 11,
	MoveRole    = 12,
	SetRoles    = 13, // The account's permissions before and after, and the roles that changed
	InviteRoles = 14, // What SetRoles has, for a new account and the code's maker as the actor
}

// Most entries one ServerAdminModerationLog page carries.
MODERATION_LOG_PAGE_MAX :: 50
// Most bans one ServerAdminBans page carries.
ADMIN_BANS_PAGE_MAX :: 500

// One entry. id is the page cursor, createdAt PostgreSQL timestamptz text. actorUserId is 0 for
// an operator (SQL), also for a code that an operator made. The rest is set where the action has
// it: the target account, the role (permissionsBefore and permissionsAfter are then the role's
// own), a role change's names, and a moved role's places in the order, 1 being the one below
// admin. Strings are owned once decoded (ModerationLogEntry_deinit).
ModerationLogEntry :: struct {
	id:                int,
	action:            ModerationAction,
	createdAt:         string,
	actorUserId:       int,
	actorName:         string,
	targetUserId:      int,
	targetName:        string,
	roleId:            int,
	roleName:          string,
	newName:           string,
	nameLocked:        bool,
	reason:            string,
	permissionsBefore: ServerPermissions,
	permissionsAfter:  ServerPermissions,
	rolesAdded:        string, // Names, ", " between them
	rolesRemoved:      string,
	placeBefore:       int,
	placeAfter:        int,
	roomsFailed:       string, // A ban: encrypted rooms that still list the account, like roles
}

ModerationLogEntry_deinit :: proc(entry: ^ModerationLogEntry) {
	delete(entry.createdAt)
	delete(entry.actorName)
	delete(entry.targetName)
	delete(entry.roleName)
	delete(entry.newName)
	delete(entry.reason)
	delete(entry.rolesAdded)
	delete(entry.rolesRemoved)
	delete(entry.roomsFailed)
	entry^ = {}
}

ModerationLogEntries_deinit :: proc(entries: ^[dynamic]ModerationLogEntry) {
	for &entry in entries {
		ModerationLogEntry_deinit(&entry)
	}
	delete(entries^)
	entries^ = nil
}

// Which entries to read (protocol 51, #303): those about targetUserId, those of what actorUserId
// did, or with both what one did to the other. 0 is anybody. The accounts are matched by ID, so
// a renamed account keeps its entries; an entry about a role has no target.
ModerationLogFilter :: struct {
	targetUserId: int,
	actorUserId:  int,
}

moderationLogFilterIsValid :: proc(filter: ModerationLogFilter) -> bool {
	return filter.targetUserId >= 0 && filter.actorUserId >= 0
}

moderationLogFilterMatches :: proc(
	filter: ModerationLogFilter,
	entry: ModerationLogEntry,
) -> bool {
	return(
		(filter.targetUserId == 0 || entry.targetUserId == filter.targetUserId) &&
		(filter.actorUserId == 0 || entry.actorUserId == filter.actorUserId) \
	)
}

// ClientAdminListModerationLog: a page of the log (admins only), newest first. beforeId is the
// cursor, 0 for the newest page, otherwise the oldest entry ID the client holds. Answered by
// ServerAdminModerationLog, or a ServerProtocolError ("Admin permission required", "Invalid
// admin request" for a negative cursor or ID).
ClientAdminListModerationLogPayload :: struct {
	beforeId: int,
	filter:   ModerationLogFilter,
}

// ServerAdminModerationLog: the page asked for (beforeId and filter echoed, so that a client
// that changed its filter meanwhile can tell), at most MODERATION_LOG_PAGE_MAX entries newest
// first, and whether older ones that match follow. Owned once decoded.
ServerAdminModerationLogPayload :: struct {
	beforeId: int,
	filter:   ModerationLogFilter,
	entries:  [dynamic]ModerationLogEntry,
	hasMore:  bool,
}

ServerAdminModerationLogPayload_deinit :: proc(payload: ^ServerAdminModerationLogPayload) {
	ModerationLogEntries_deinit(&payload.entries)
}

// Whether a decoded entry is well formed. Unknown actions pass: a client shows them neutrally.
moderationLogEntryIsValid :: proc(entry: ModerationLogEntry) -> bool {
	return(
		entry.id > 0 &&
		entry.actorUserId >= 0 &&
		entry.targetUserId >= 0 &&
		entry.roleId >= 0 &&
		entry.placeBefore >= 0 &&
		entry.placeAfter >= 0 &&
		len(entry.createdAt) <= 64 \
	)
}

// One banned account: the reason ("" for none), when (PostgreSQL timestamptz text) and who
// banned it, from the moderation log: 0 and "" for a ban made in SQL or before the log.
AdminBan :: struct {
	userId:         int,
	reason:         string,
	bannedAt:       string,
	bannedByUserId: int,
	bannedByName:   string,
}

AdminBan_deinit :: proc(ban: ^AdminBan) {
	delete(ban.reason)
	delete(ban.bannedAt)
	delete(ban.bannedByName)
	ban^ = {}
}

AdminBans_deinit :: proc(bans: ^[dynamic]AdminBan) {
	for &ban in bans {
		AdminBan_deinit(&ban)
	}
	delete(bans^)
	bans^ = nil
}

// ClientAdminListBans: a page of the bans, for admins and holders of BanMembers. beforeId is the
// cursor (protocol 51, #303): 0 for the first page, otherwise the account of the last ban on the
// page before. Answered by ServerAdminBans, or a ServerProtocolError.
ClientAdminListBansPayload :: struct {
	beforeId: int,
}

// ServerAdminBans: banned accounts the requester may see (a restricted one only to those who
// share a room with it, as in the user list), at most ADMIN_BANS_PAGE_MAX, the highest account
// ID first. The order is the accounts' and not the bans', because an ID stays what it is while
// somebody pages: banning and unbanning meanwhile neither repeats nor skips another account.
// beforeId is echoed. Owned once decoded.
ServerAdminBansPayload :: struct {
	beforeId: int,
	bans:     [dynamic]AdminBan,
	hasMore:  bool,
}

ServerAdminBansPayload_deinit :: proc(payload: ^ServerAdminBansPayload) {
	AdminBans_deinit(&payload.bans)
}

adminBanIsValid :: proc(ban: AdminBan) -> bool {
	return ban.userId > 0 && ban.bannedByUserId >= 0 && len(ban.bannedAt) <= 64
}

// Kicks, bans and unbans one session may ask for in a minute, so that nobody floods the log with
// them; the server refuses the rest of the minute's with the message.
ADMIN_REMOVALS_PER_MINUTE :: 30
ADMIN_REMOVALS_LIMIT_MESSAGE :: "Too many kicks and bans at once; wait a minute"

// ── Reasons ──────────────────────────────────────────────────────────────────────────────

// A kick's, ban's or unban's reason: 0..ADMIN_REASON_MAX_BYTES bytes of valid UTF-8 without a
// control character (C0, DEL or C1), so that it fits one line of a log and a dialog.
adminReasonIsValid :: proc(reason: string) -> bool {
	if len(reason) > ADMIN_REASON_MAX_BYTES || !utf8.valid_string(reason) {
		return false
	}
	for r in reason {
		if r < 0x20 || (r >= 0x7F && r <= 0x9F) {
			return false
		}
	}
	return true
}

// The reason as the server keeps it: without the spaces around it, and "" when it shows
// nothing at all, so that a required reason cannot be filled with invisible characters.
// Borrowed from reason.
adminReasonNormalized :: proc(reason: string) -> string {
	for r in reason {
		if !unicode.is_space(r) && !runeIsInvisible(r) {
			return strings.trim_space(reason)
		}
	}
	return ""
}

// The characters that draw nothing without being spaces: soft hyphen, the zero-width and
// direction marks, word joiner and the invisible operators, the fillers, variation selectors,
// the byte order mark and the tag characters.
@(private = "file")
runeIsInvisible :: proc(r: rune) -> bool {
	switch r {
	case 0x00AD, 0x034F, 0x061C, 0x115F, 0x1160, 0x17B4, 0x17B5, 0x2800, 0x3164, 0xFEFF, 0xFFA0:
		return true
	case 0x180B ..= 0x180F, 0x200B ..= 0x200F, 0x202A ..= 0x202E, 0x2060 ..= 0x206F:
		return true
	case 0xFE00 ..= 0xFE0F, 0xE0000 ..= 0xE0FFF:
		return true
	}
	return false
}

// ── Database IPC ─────────────────────────────────────────────────────────────────────────

DatabaseModerationAction :: enum u8 {
	Log, // A page of moderation_log
	Bans, // The banned accounts
}

// Reads for actorUserId, whose right is checked in the statement: the admin role for Log,
// BanMembers for Bans.
DatabaseModerationRequest :: struct {
	action:      DatabaseModerationAction,
	actorUserId: int,
	beforeId:    int,
	limit:       int,
	filter:      ModerationLogFilter, // Log
}

// permitted false: nothing was read. Everything is owned.
DatabaseModerationResult :: struct {
	permitted: bool,
	entries:   [dynamic]ModerationLogEntry,
	bans:      [dynamic]AdminBan,
	hasMore:   bool,
}
