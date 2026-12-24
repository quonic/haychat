package server

import "../common"
import "core:fmt"
import "core:strings"
import "pg"

// Roles and server permissions (protocol 23, migration 11, #95, plan 2026-11-18 D1-D4).
//
// A role (server_roles) holds a set of common.ServerPermission bits in permissions (BIGINT,
// bit N is ServerPermission N). An account's effective permissions are the union (bit_or) of
// its roles' bits; the built-in admin role (server_roles.builtin, only `admin`) holds every
// bit, whatever its column says. Every statement that needs a permission checks it with the
// shared subquery below, in the same statement as the change (D4), so a role change between a
// check and the write cannot slip through.
//
// The shared subquery, for R2 and G1 to reuse:
//
//   DATABASE_SERVER_PERMISSIONS_OPEN_SQL + "<account ID expression>" +
//   DATABASE_SERVER_PERMISSIONS_CLOSE_SQL
//
// is a scalar BIGINT: -1 (every bit) for an admin, the bit_or of the roles' permissions
// otherwise, 0 for an account without roles. Test one permission with
//
//   "((" + <that subquery> + " & " + DATABASE_PERMISSION_<NAME>_SQL + ") <> 0)"
//
// as DATABASE_ACTOR_MANAGES_ROOMS_SQL does for $1. Its aliases start with perm_, so the
// expression may name any outer alias (for example "u.id"). serverPermissionsFromMask turns the
// mask into the wire set. testServerPermissionBitsMatchTheEnum pins the bit constants.
//
// Rank (protocol 47, migration 25, #113): server_roles.position, the smaller the higher, admin
// always 0 and alone there, and no two roles the same. An account ranks by its highest role
// (DATABASE_ACCOUNT_RANK_*), and acts on another only when it outranks it
// (DATABASE_OUTRANKS_*): an admin always, anyone else when its rank is strictly higher. The
// statements of database_admin.odin and the moderation delete (database_message_edits.odin) ask
// the same fragment. What a role gives, and whether an account has all of it, is
// DATABASE_ROLE_GRANTABLE_*.
//
// Role management (ManageRoles, checked in the statement). The refusals, in order; those marked
// * never concern an admin:
//
// - Save (create or edit): not_permitted; unknown_role (no role has the ID); role_outranks* (the
//   role is not strictly below the requester's rank); builtin_role (an edit of admin that
//   changes its name or does not send every permission); admin_only (another role given a
//   permission outside SERVER_PERMISSIONS_ASSIGNABLE); not_grantable* (a permission that the
//   edit adds or takes away is one the requester does not hold: adding it would hand out what
//   they do not have, and taking it away is something they could not put right again);
//   holder_outranks* (the edit changes what an account may do that the requester does not
//   outrank; its own permissions may only shrink this way, since it holds what it adds);
//   name_taken; too_many_roles (a create when SERVER_ROLES_MAX roles exist). A new role ranks
//   below every other, and an edit keeps the role's place.
// - Move (below another role; admin's ID is the top): not_permitted; unknown_role; builtin_role
//   (admin stays at the top); role_outranks* (the role, or its new place, is not strictly below
//   the requester's rank).
// - Delete: not_permitted; unknown_role; role_outranks*; builtin_role (admin cannot be deleted);
//   not_grantable* (the role gives something the requester does not have); holder_outranks* (an
//   account the requester does not outrank holds it, and would lose it).
// - SetUserRoles: not_permitted; unknown_user (also an account the requester may not see, D17);
//   self*; outranked*; unknown_role (an ID that names no role or the built-in one);
//   role_outranks* and not_grantable* (for the roles it adds); restricted_room (a role it adds
//   opens a Role room to a restricted account, and the requester does not manage that room's
//   members, D11). Taking a role away needs no more than the rank. The account's non-built-in
//   roles become exactly the given set; its admin role is ClientAdminSetRole's
//   (database_admin.odin).
//
// Save, Delete and SetUserRoles also return every account whose effective permissions the
// change altered (before and after computed in the statement), so the router can send those
// accounts ServerAccountUpdated. Listing needs no permission: role names show next to accounts.
//
// Every one of them that changes something writes its moderation_log row in the same statement
// (database_moderation.odin).

// The effective permissions of one account; see the file comment.
DATABASE_SERVER_PERMISSIONS_OPEN_SQL ::
	"(SELECT CASE WHEN bool_or(perm_role.builtin) THEN -1::bigint " +
	"ELSE COALESCE(bit_or(perm_role.permissions), 0)::bigint END " +
	"FROM user_server_roles perm_holder JOIN server_roles perm_role " +
	"ON perm_role.id = perm_holder.role_id WHERE perm_holder.user_id = "
DATABASE_SERVER_PERMISSIONS_CLOSE_SQL :: ")"

// The account a request acts for: its ID, or NULL while it is banned, so that a banned account
// holds no permission and no rank and is a member of nothing where a statement asks what it may
// do. Its requests may still wait in the database queue when the ban goes through, and its roles
// stay with it. Built as OPEN + the account ID expression + CLOSE.
//
// Every fragment about a requester below and in database_room_permissions.odin goes through it, and
// so does the requester of a statement that asks for no permission (a direct message, a read
// marker, a key): each compares with it where it looks for the room's membership or the other
// account, so that a NULL finds neither and the statement refuses as it does for a stranger.
// DATABASE_SERVER_PERMISSIONS_* and DATABASE_ACCOUNT_RANK_* do not: they also say what a target
// holds, which a ban does not change (its rank still protects it from an unban by someone below).
DATABASE_ACTING_ACCOUNT_OPEN_SQL ::
	"(SELECT acting.id FROM users acting WHERE acting.banned_at IS NULL AND acting.id = ("
DATABASE_ACTING_ACCOUNT_CLOSE_SQL :: ")::bigint)"

// The requester ($1) as the account it acts for.
DATABASE_ACTOR_ACCOUNT_SQL ::
	DATABASE_ACTING_ACCOUNT_OPEN_SQL + "$1" + DATABASE_ACTING_ACCOUNT_CLOSE_SQL

// The mask of each common.ServerPermission, 1 << its value, as SQL literals.
DATABASE_PERMISSION_MANAGE_ROOMS_SQL :: "1"
DATABASE_PERMISSION_MANAGE_ROOM_MEMBERS_SQL :: "2"
DATABASE_PERMISSION_CREATE_INVITES_SQL :: "4"
DATABASE_PERMISSION_APPROVE_REGISTRATIONS_SQL :: "8"
// Protocol 47 (#113); each reaches only accounts and roles below its holder's rank.
DATABASE_PERMISSION_MANAGE_ROLES_SQL :: "16"
DATABASE_PERMISSION_KICK_MEMBERS_SQL :: "64"
DATABASE_PERMISSION_BAN_MEMBERS_SQL :: "128"
DATABASE_PERMISSION_RENAME_MEMBERS_SQL :: "256"
// Protocol 45 (#154).
DATABASE_PERMISSION_MANAGE_MESSAGES_SQL :: "512"

// The requester's ($1) effective permissions.
DATABASE_ACTOR_PERMISSIONS_SQL ::
	DATABASE_SERVER_PERMISSIONS_OPEN_SQL + DATABASE_ACTOR_ACCOUNT_SQL +
	DATABASE_SERVER_PERMISSIONS_CLOSE_SQL

// Whether the requester ($1) holds ManageRooms / ManageRoomMembers.
DATABASE_ACTOR_MANAGES_ROOMS_SQL ::
	"((" + DATABASE_ACTOR_PERMISSIONS_SQL + " & " + DATABASE_PERMISSION_MANAGE_ROOMS_SQL +
	") <> 0)"
DATABASE_ACTOR_MANAGES_ROOM_MEMBERS_SQL ::
	"((" + DATABASE_ACTOR_PERMISSIONS_SQL + " & " + DATABASE_PERMISSION_MANAGE_ROOM_MEMBERS_SQL +
	") <> 0)"

// Whether the requester ($1) holds the built-in admin role.
DATABASE_ACTOR_IS_ADMIN_SQL ::
	"EXISTS (SELECT 1 FROM user_server_roles admin_holder JOIN server_roles admin_role " +
	"ON admin_role.id = admin_holder.role_id WHERE admin_holder.user_id = " +
	DATABASE_ACTOR_ACCOUNT_SQL + " AND admin_role.builtin)"

// Whether the requester ($1) holds ManageRoles.
DATABASE_ACTOR_MANAGES_ROLES_SQL ::
	"((" + DATABASE_ACTOR_PERMISSIONS_SQL + " & " + DATABASE_PERMISSION_MANAGE_ROLES_SQL +
	") <> 0)"

// The rank of one account, a scalar integer: the position of its highest role, 0 for an admin,
// and below every role (common.ACCOUNT_RANK_NONE) without one. Built as OPEN + the account ID
// expression + CLOSE; its aliases start with rank_.
DATABASE_ACCOUNT_RANK_OPEN_SQL ::
	"(SELECT COALESCE(min(rank_role.position), 2147483647) " +
	"FROM user_server_roles rank_holder JOIN server_roles rank_role " +
	"ON rank_role.id = rank_holder.role_id WHERE rank_holder.user_id = "
DATABASE_ACCOUNT_RANK_CLOSE_SQL :: ")"

// The requester's ($1) rank.
DATABASE_ACTOR_RANK_SQL ::
	DATABASE_ACCOUNT_RANK_OPEN_SQL + DATABASE_ACTOR_ACCOUNT_SQL +
	DATABASE_ACCOUNT_RANK_CLOSE_SQL

// Whether one account outranks another, a scalar boolean: an admin outranks everyone (the
// guards between admins are the statements' own), anyone else only accounts that rank strictly
// lower, so nobody outranks itself, and a banned actor nobody. Built as
//
//   DATABASE_OUTRANKS_OPEN_SQL + "<actor's ID>" + DATABASE_OUTRANKS_TARGET_SQL +
//   "<target's ID>" + DATABASE_OUTRANKS_CLOSE_SQL
//
// Its aliases start with outrank_ (and rank_). It says nothing about the permission to act.
DATABASE_OUTRANKS_OPEN_SQL ::
	"(SELECT outrank_ranks.actor = 0 OR outrank_ranks.actor < outrank_ranks.target " +
	"FROM (SELECT " + DATABASE_ACCOUNT_RANK_OPEN_SQL + "outrank_ids.actor_id" +
	DATABASE_ACCOUNT_RANK_CLOSE_SQL + " AS actor, " + DATABASE_ACCOUNT_RANK_OPEN_SQL +
	"outrank_ids.target_id" + DATABASE_ACCOUNT_RANK_CLOSE_SQL + " AS target FROM (SELECT " +
	DATABASE_ACTING_ACCOUNT_OPEN_SQL
DATABASE_OUTRANKS_TARGET_SQL :: DATABASE_ACTING_ACCOUNT_CLOSE_SQL + " AS actor_id, ("
DATABASE_OUTRANKS_CLOSE_SQL :: ")::bigint AS target_id) outrank_ids) outrank_ranks)"

// Whether an account has everything a role gives its holders, a scalar boolean (NULL when the
// role does not exist): the role's server permissions, its grants in every room (the account's
// own room permissions there), and the Role rooms it opens (as a member, or as someone who
// manages that room's members). An admin has everything. What else a member of such a room gets
// there through roles it already holds is not asked, as when a member adds someone to a Member
// invite room. Built as
//
//   DATABASE_ROLE_GRANTABLE_OPEN_SQL + "<account ID>" + DATABASE_ROLE_GRANTABLE_ROLE_SQL +
//   "<role ID>" + DATABASE_ROLE_GRANTABLE_CLOSE_SQL
//
// Its aliases start with grantable_ (and those of the permission subqueries).
DATABASE_ROLE_GRANTABLE_OPEN_SQL ::
	"(SELECT (grantable_role.permissions & ~" + DATABASE_SERVER_PERMISSIONS_OPEN_SQL +
	"grantable_ids.account_id" + DATABASE_SERVER_PERMISSIONS_CLOSE_SQL + ") = 0 " +
	"AND NOT EXISTS (SELECT 1 FROM room_role_permissions grantable_grant " +
	"WHERE grantable_grant.role_id = grantable_role.id AND (grantable_grant.permissions & ~" +
	DATABASE_ROOM_PERMISSIONS_OPEN_SQL + "grantable_ids.account_id" +
	DATABASE_ROOM_PERMISSIONS_ROOM_SQL + "grantable_grant.room_id" +
	DATABASE_ROOM_PERMISSIONS_CLOSE_SQL + ") <> 0) " +
	"AND NOT EXISTS (SELECT 1 FROM room_access_roles grantable_access " +
	"JOIN rooms grantable_room ON grantable_room.id = grantable_access.room_id " +
	"AND grantable_room.access = 4 WHERE grantable_access.role_id = grantable_role.id " +
	"AND NOT EXISTS (SELECT 1 FROM room_members grantable_member " +
	"WHERE grantable_member.room_id = grantable_room.id " +
	"AND grantable_member.user_id = grantable_ids.account_id) " +
	"AND (" + DATABASE_ROOM_PERMISSIONS_OPEN_SQL + "grantable_ids.account_id" +
	DATABASE_ROOM_PERMISSIONS_ROOM_SQL + "grantable_room.id" +
	DATABASE_ROOM_PERMISSIONS_CLOSE_SQL + " & " + DATABASE_ROOM_PERMISSION_MANAGE_MEMBERS_SQL +
	") = 0) FROM (SELECT " + DATABASE_ACTING_ACCOUNT_OPEN_SQL
DATABASE_ROLE_GRANTABLE_ROLE_SQL :: DATABASE_ACTING_ACCOUNT_CLOSE_SQL + " AS account_id, ("
DATABASE_ROLE_GRANTABLE_CLOSE_SQL ::
	")::bigint AS role_id) grantable_ids JOIN server_roles grantable_role " +
	"ON grantable_role.id = grantable_ids.role_id)"

// Columns of one role for databaseGetRoleSummary, for a server_roles row aliased r. The
// built-in role reads as every permission.
DATABASE_ROLE_COLUMNS_SQL ::
	"r.id::text, r.name, (CASE WHEN r.builtin THEN -1 ELSE r.permissions END)::text, " +
	"r.builtin::text, r.position::text"

DATABASE_LIST_ROLES_SQL ::
	"SELECT " + DATABASE_ROLE_COLUMNS_SQL + " FROM server_roles r ORDER BY r.position, r.id"

// Columns of an account whose permissions changed, for databaseGetAffectedAccount, from a row
// aliased a with user_id and after (the mask after the change), joined to users u. NULL when
// nothing changed.
@(private = "file")
DATABASE_AFFECTED_COLUMNS_SQL ::
	"a.user_id::text, u.nickname, u.nickname_locked::text, EXISTS (SELECT 1 " +
	"FROM user_server_roles ah JOIN server_roles ar ON ar.id = ah.role_id " +
	"WHERE ah.user_id = a.user_id AND ar.builtin)::text, a.after::text"

// The requester of a role statement ($1): whether it manages roles, whether it is an admin, its
// permissions and its rank.
@(private = "file")
DATABASE_ROLE_ACTOR_SQL ::
	"WITH actor AS (SELECT " + DATABASE_ACTOR_MANAGES_ROLES_SQL + " AS ok, " +
	DATABASE_ACTOR_IS_ADMIN_SQL + " AS admin, " + DATABASE_ACTOR_PERMISSIONS_SQL + " AS mask, " +
	DATABASE_ACTOR_RANK_SQL + " AS rank), "

// $1 the requester, $2 the role (0 creates), $3 the name, $4 the permissions mask, $5 the mask
// of every permission (what admin must keep), $6 SERVER_ROLES_MAX, $7 the mask of
// SERVER_PERMISSIONS_ASSIGNABLE. Columns: outcome, changed, the stored role (5 columns,
// DATABASE_ROLE_COLUMNS_SQL order), then one affected account per row (5 columns).
DATABASE_SAVE_ROLE_SQL ::
	DATABASE_ROLE_ACTOR_SQL +
	"current AS (SELECT id, name, builtin, permissions, position FROM server_roles " +
	"WHERE id = $2::bigint), " +
	"taken AS (SELECT 1 FROM server_roles WHERE name = $3::text AND id <> $2::bigint), " +
	// The role's holders, with their mask as if the role already had $4, and those of them
	// whose mask that changes.
	"after AS (SELECT h.user_id, CASE WHEN bool_or(r.builtin) THEN -1::bigint " +
	"ELSE COALESCE(bit_or(CASE WHEN r.id = $2::bigint THEN $4::bigint " +
	"ELSE r.permissions END), 0)::bigint END AS after " +
	"FROM user_server_roles h JOIN server_roles r ON r.id = h.role_id WHERE h.user_id IN " +
	"(SELECT user_id FROM user_server_roles WHERE role_id = $2::bigint) GROUP BY h.user_id), " +
	"differs AS (SELECT a.user_id, a.after FROM after a WHERE a.after <> " +
	DATABASE_SERVER_PERMISSIONS_OPEN_SQL + "a.user_id" + DATABASE_SERVER_PERMISSIONS_CLOSE_SQL +
	"), " +
	"decision AS (SELECT CASE " +
	"WHEN NOT (SELECT ok FROM actor) THEN 'not_permitted' " +
	"WHEN $2::bigint <> 0 AND NOT EXISTS (SELECT 1 FROM current) THEN 'unknown_role' " +
	"WHEN $2::bigint <> 0 AND (SELECT NOT a.admin AND c.position <= a.rank " +
	"FROM actor a, current c) THEN 'role_outranks' " +
	"WHEN COALESCE((SELECT builtin FROM current), false) AND " +
	"((SELECT name FROM current) <> $3::text OR $4::bigint <> $5::bigint) THEN 'builtin_role' " +
	"WHEN NOT COALESCE((SELECT builtin FROM current), false) " +
	"AND ($4::bigint & ~$7::bigint) <> 0 THEN 'admin_only' " +
	"WHEN (SELECT NOT a.admin AND ((COALESCE((SELECT permissions FROM current), 0) " +
	"# $4::bigint) & ~a.mask) <> 0 FROM actor a) THEN 'not_grantable' " +
	"WHEN EXISTS (SELECT 1 FROM differs f WHERE f.user_id <> $1::bigint AND NOT " +
	DATABASE_OUTRANKS_OPEN_SQL + "$1" + DATABASE_OUTRANKS_TARGET_SQL + "f.user_id" +
	DATABASE_OUTRANKS_CLOSE_SQL + ") THEN 'holder_outranks' " +
	"WHEN EXISTS (SELECT 1 FROM taken) THEN 'name_taken' " +
	"WHEN $2::bigint = 0 AND (SELECT count(*) FROM server_roles) >= $6::bigint " +
	"THEN 'too_many_roles' " +
	"ELSE 'applied' END AS outcome), " +
	// The position's default is the place below every other role (migration 25).
	"created AS (INSERT INTO server_roles (name, permissions) SELECT $3::text, $4::bigint " +
	"FROM decision WHERE outcome = 'applied' AND $2::bigint = 0 " +
	"RETURNING id, name, permissions, builtin, position), " +
	"updated AS (UPDATE server_roles SET name = $3::text, " +
	"permissions = CASE WHEN server_roles.builtin THEN $5::bigint ELSE $4::bigint END " +
	"FROM decision d WHERE server_roles.id = $2::bigint AND d.outcome = 'applied' " +
	"AND (server_roles.name <> $3::text OR server_roles.permissions <> " +
	"CASE WHEN server_roles.builtin THEN $5::bigint ELSE $4::bigint END) " +
	"RETURNING server_roles.id, server_roles.name, server_roles.permissions, " +
	"server_roles.builtin, server_roles.position), " +
	"stored AS (SELECT * FROM created UNION ALL SELECT * FROM updated " +
	"UNION ALL SELECT id, name, permissions, builtin, position FROM current " +
	"WHERE (SELECT outcome FROM decision) = 'applied' " +
	"AND NOT EXISTS (SELECT 1 FROM updated)), " +
	"logged AS (INSERT INTO moderation_log (action, actor_user_id, actor_name, role_id, " +
	"role_name, new_name, permissions_before, permissions_after) " +
	"SELECT " + DATABASE_MODERATION_CREATE_ROLE_SQL + ", " + DATABASE_MODERATION_ACTOR_SQL +
	", n.id, n.name, '', 0, n.permissions FROM created n " +
	// admin's row still holds the permissions there were when it was made. Saving the role
	// brings it up to date, which changes nothing for anyone and is not logged.
	"UNION ALL SELECT " + DATABASE_MODERATION_EDIT_ROLE_SQL + ", " +
	DATABASE_MODERATION_ACTOR_SQL + ", n.id, c.name, CASE WHEN n.name <> c.name THEN n.name " +
	"ELSE '' END, c.permissions, n.permissions FROM updated n JOIN current c ON NOT c.builtin), " +
	"affected AS (SELECT f.user_id, f.after FROM differs f WHERE EXISTS (SELECT 1 FROM updated)) " +
	"SELECT d.outcome, (EXISTS (SELECT 1 FROM created) OR EXISTS (SELECT 1 FROM updated))::text, " +
	"r.id::text, r.name, (CASE WHEN r.builtin THEN -1 ELSE r.permissions END)::text, " +
	"r.builtin::text, r.position::text, " + DATABASE_AFFECTED_COLUMNS_SQL + " " +
	"FROM decision d LEFT JOIN stored r ON true LEFT JOIN affected a ON true " +
	"LEFT JOIN users u ON u.id = a.user_id ORDER BY a.user_id"

// Protocol 47 (#113). $1 the requester, $2 the role, $3 the role it goes directly below (admin's
// ID is the top). One row per role, highest first: outcome, changed (the order did), then the
// role after the move (DATABASE_ROLE_COLUMNS_SQL order), NULL for a refusal.
//
// The other roles keep their order; every role but admin gets a new position: the lowest run of
// places in which no role is now, from 1 or from above one of the roles, so that no row ever
// meets a position another row still has (server_roles_position_unique is checked row by row).
// SERVER_ROLES_MAX roles leave such a run far below the largest position there may be, wherever
// SQL put them.
DATABASE_MOVE_ROLE_SQL ::
	DATABASE_ROLE_ACTOR_SQL +
	"roles AS (SELECT id, name, permissions, builtin, position FROM server_roles), " +
	"places AS (SELECT id, row_number() OVER (ORDER BY position, id) AS place " +
	"FROM roles WHERE NOT builtin), " +
	"others AS (SELECT id, row_number() OVER (ORDER BY position, id) AS place " +
	"FROM roles WHERE NOT builtin AND id <> $2::bigint), " +
	// The place of $3 among the others, 0 for admin.
	"anchor AS (SELECT COALESCE((SELECT place FROM others WHERE id = $3::bigint), 0) AS place), " +
	"wanted AS (SELECT o.id, CASE WHEN o.place > a.place THEN o.place + 1 ELSE o.place END " +
	"AS place FROM others o, anchor a UNION ALL SELECT $2::bigint, a.place + 1 FROM anchor a), " +
	"decision AS (SELECT CASE " +
	"WHEN NOT (SELECT ok FROM actor) THEN 'not_permitted' " +
	"WHEN $2::bigint = $3::bigint OR (SELECT count(*) FROM roles " +
	"WHERE id IN ($2::bigint, $3::bigint)) <> 2 THEN 'unknown_role' " +
	"WHEN (SELECT builtin FROM roles WHERE id = $2::bigint) THEN 'builtin_role' " +
	"WHEN (SELECT NOT a.admin AND (m.position <= a.rank OR b.position < a.rank) " +
	"FROM actor a, roles m, roles b WHERE m.id = $2::bigint AND b.id = $3::bigint) " +
	"THEN 'role_outranks' ELSE 'applied' END AS outcome), " +
	"base AS (SELECT min(b.position) AS base FROM roles b WHERE NOT EXISTS (SELECT 1 " +
	"FROM roles r WHERE r.position > b.position " +
	"AND r.position <= b.position + (SELECT count(*) FROM places))), " +
	"moved AS (UPDATE server_roles SET position = b.base + w.place FROM wanted w, base b, " +
	"decision d WHERE server_roles.id = w.id AND d.outcome = 'applied' " +
	"AND EXISTS (SELECT 1 FROM wanted x JOIN places p ON p.id = x.id " +
	"WHERE x.id = $2::bigint AND x.place <> p.place) " +
	"RETURNING server_roles.id, server_roles.position), " +
	"logged AS (INSERT INTO moderation_log (action, actor_user_id, actor_name, role_id, " +
	"role_name, place_before, place_after) SELECT " + DATABASE_MODERATION_MOVE_ROLE_SQL + ", " +
	DATABASE_MODERATION_ACTOR_SQL + ", r.id, r.name, p.place, w.place FROM moved m " +
	"JOIN roles r ON r.id = m.id JOIN places p ON p.id = m.id JOIN wanted w ON w.id = m.id " +
	"WHERE m.id = $2::bigint) " +
	"SELECT d.outcome, EXISTS (SELECT 1 FROM moved)::text, r.id::text, r.name, " +
	"(CASE WHEN r.builtin THEN -1 ELSE r.permissions END)::text, r.builtin::text, " +
	"COALESCE(m.position, r.position)::text FROM decision d LEFT JOIN roles r " +
	"ON d.outcome = 'applied' LEFT JOIN moved m ON m.id = r.id " +
	"ORDER BY COALESCE(m.position, r.position)"

// $1 the requester, $2 the role. Columns: outcome, changed, then one affected account per row
// (5 columns). The holders' user_server_roles rows go with the role (ON DELETE CASCADE).
//
// Protocol 24 (#96): every row also carries the Role room memberships the deletion ended
// (DATABASE_ROLE_ROOM_CHANGES_COLUMN_SQL: a holder leaves each Role room whose access roles
// include this one and no other role it holds) and the role's holders, whose room permissions
// may change (comma separated). The room's grants and access role rows go with the role too.
DATABASE_DELETE_ROLE_SQL ::
	DATABASE_ROLE_ACTOR_SQL +
	"current AS (SELECT id, name, permissions, builtin, position FROM server_roles " +
	"WHERE id = $2::bigint), " +
	"decision AS (SELECT CASE " +
	"WHEN NOT (SELECT ok FROM actor) THEN 'not_permitted' " +
	"WHEN NOT EXISTS (SELECT 1 FROM current) THEN 'unknown_role' " +
	"WHEN (SELECT NOT a.admin AND c.position <= a.rank FROM actor a, current c) " +
	"THEN 'role_outranks' " +
	"WHEN (SELECT builtin FROM current) THEN 'builtin_role' " +
	"WHEN NOT " + DATABASE_ROLE_GRANTABLE_OPEN_SQL + "$1" + DATABASE_ROLE_GRANTABLE_ROLE_SQL +
	"$2" + DATABASE_ROLE_GRANTABLE_CLOSE_SQL + " THEN 'not_grantable' " +
	"WHEN EXISTS (SELECT 1 FROM user_server_roles h WHERE h.role_id = $2::bigint " +
	"AND h.user_id <> $1::bigint AND NOT " + DATABASE_OUTRANKS_OPEN_SQL + "$1" +
	DATABASE_OUTRANKS_TARGET_SQL + "h.user_id" + DATABASE_OUTRANKS_CLOSE_SQL + ") " +
	"THEN 'holder_outranks' " +
	"ELSE 'applied' END AS outcome), " +
	"deleted AS (DELETE FROM server_roles USING decision d " +
	"WHERE server_roles.id = $2::bigint AND d.outcome = 'applied' RETURNING server_roles.id), " +
	"after AS (SELECT h.user_id, " +
	"CASE WHEN bool_or(r.builtin) FILTER (WHERE r.id <> $2::bigint) THEN -1::bigint " +
	"ELSE COALESCE(bit_or(r.permissions) FILTER (WHERE r.id <> $2::bigint), 0)::bigint END " +
	"AS after FROM user_server_roles h JOIN server_roles r ON r.id = h.role_id " +
	"WHERE EXISTS (SELECT 1 FROM deleted) AND h.user_id IN " +
	"(SELECT user_id FROM user_server_roles WHERE role_id = $2::bigint) GROUP BY h.user_id), " +
	"affected AS (SELECT a.user_id, a.after FROM after a WHERE a.after <> " +
	DATABASE_SERVER_PERMISSIONS_OPEN_SQL + "a.user_id" + DATABASE_SERVER_PERMISSIONS_CLOSE_SQL +
	"), " +
	"holders AS (SELECT user_id FROM user_server_roles WHERE role_id = $2::bigint " +
	"AND EXISTS (SELECT 1 FROM deleted)), " +
	"changes AS (SELECT m.room_id, m.user_id, false AS joined FROM room_members m " +
	"JOIN rooms r ON r.id = m.room_id AND r.access = 4 " +
	"JOIN room_access_roles ar ON ar.room_id = m.room_id AND ar.role_id = $2::bigint " +
	"WHERE m.user_id IN (SELECT user_id FROM holders) AND NOT EXISTS (" +
	"SELECT 1 FROM room_access_roles other JOIN user_server_roles h " +
	"ON h.role_id = other.role_id WHERE other.room_id = m.room_id " +
	"AND other.role_id <> $2::bigint AND h.user_id = m.user_id)), " +
	"left_rooms AS (DELETE FROM room_members m USING changes c " +
	"WHERE m.room_id = c.room_id AND m.user_id = c.user_id), " +
	"unmarked AS (DELETE FROM room_read_markers k USING changes c " +
	"WHERE k.room_id = c.room_id AND k.user_id = c.user_id), " +
	"logged AS (INSERT INTO moderation_log (action, actor_user_id, actor_name, role_id, " +
	"role_name, permissions_before) SELECT " + DATABASE_MODERATION_DELETE_ROLE_SQL + ", " +
	DATABASE_MODERATION_ACTOR_SQL + ", c.id, c.name, c.permissions " +
	"FROM deleted x JOIN current c ON c.id = x.id) " +
	"SELECT d.outcome, EXISTS (SELECT 1 FROM deleted)::text, " + DATABASE_AFFECTED_COLUMNS_SQL +
	", " + DATABASE_ROLE_ROOM_CHANGES_COLUMN_SQL + ", COALESCE((SELECT string_agg(" +
	"user_id::text, ',' ORDER BY user_id) FROM holders), '') " +
	"FROM decision d LEFT JOIN affected a ON true LEFT JOIN users u ON u.id = a.user_id " +
	"ORDER BY a.user_id"

// $1 the requester, $2 the account, $3 its new non-built-in roles (a bigint array literal).
// One row: outcome, changed, the account's ID, nickname, nickname lock, admin flag, ban flag,
// identity key hex ('' without one), whether it has an encryption key, its role IDs after
// (comma separated), and its permission masks before and after. The account columns are NULL
// for unknown_user and for not_admin of a missing account.
//
// Protocol 24 (#96): the account joins every Role room one of its roles after the change gives
// access to and leaves every other Role room (deleting its read marker there), in the same
// statement; column 12 lists those changes (DATABASE_ROLE_ROOM_CHANGES_COLUMN_SQL). Column 13
// (protocol 25) is whether the account is restricted.
DATABASE_SET_USER_ROLES_SQL ::
	DATABASE_ROLE_ACTOR_SQL +
	"target AS (SELECT u.id, u.nickname, u.nickname_locked, u.banned_at IS NOT NULL AS banned, " +
	"u.restricted, COALESCE(encode(u.public_key, 'hex'), '') AS public_key_hex, " +
	DATABASE_ENCRYPTION_KEY_STATUS_SQL + " AS key_status, " +
	DATABASE_SERVER_PERMISSIONS_OPEN_SQL + "u.id" + DATABASE_SERVER_PERMISSIONS_CLOSE_SQL +
	" AS before FROM users u WHERE u.id = $2::bigint), " +
	"wanted AS (SELECT DISTINCT unnest($3::bigint[]) AS role_id), " +
	"held AS (SELECT h.role_id, r.builtin FROM user_server_roles h " +
	"JOIN server_roles r ON r.id = h.role_id WHERE h.user_id = $2::bigint), " +
	"gained AS (SELECT role_id FROM wanted EXCEPT SELECT role_id FROM held), " +
	"decision AS (SELECT CASE " +
	"WHEN NOT (SELECT ok FROM actor) THEN 'not_permitted' " +
	"WHEN NOT EXISTS (SELECT 1 FROM target) OR NOT " + DATABASE_ACTOR_SEES_OPEN_SQL + "$2" +
	DATABASE_ACTOR_SEES_CLOSE_SQL + " THEN 'unknown_user' " +
	"WHEN $1::bigint = $2::bigint AND NOT (SELECT admin FROM actor) THEN 'self' " +
	"WHEN NOT " + DATABASE_OUTRANKS_OPEN_SQL + "$1" + DATABASE_OUTRANKS_TARGET_SQL + "$2" +
	DATABASE_OUTRANKS_CLOSE_SQL + " THEN 'outranked' " +
	"WHEN EXISTS (SELECT 1 FROM wanted w LEFT JOIN server_roles r ON r.id = w.role_id " +
	"WHERE r.id IS NULL OR r.builtin) THEN 'unknown_role' " +
	"WHEN EXISTS (SELECT 1 FROM gained g JOIN server_roles r ON r.id = g.role_id, actor a " +
	"WHERE NOT a.admin AND r.position <= a.rank) THEN 'role_outranks' " +
	"WHEN EXISTS (SELECT 1 FROM gained g WHERE NOT " + DATABASE_ROLE_GRANTABLE_OPEN_SQL + "$1" +
	DATABASE_ROLE_GRANTABLE_ROLE_SQL + "g.role_id" + DATABASE_ROLE_GRANTABLE_CLOSE_SQL +
	") THEN 'not_grantable' " +
	"WHEN (SELECT restricted FROM target) AND EXISTS (SELECT 1 FROM gained g " +
	"JOIN room_access_roles ar ON ar.role_id = g.role_id " +
	"JOIN rooms r ON r.id = ar.room_id AND r.access = 4 " +
	"WHERE NOT EXISTS (SELECT 1 FROM room_members m WHERE m.room_id = r.id " +
	"AND m.user_id = $2::bigint) AND (" + DATABASE_ROOM_PERMISSIONS_OPEN_SQL + "$1" +
	DATABASE_ROOM_PERMISSIONS_ROOM_SQL + "r.id" + DATABASE_ROOM_PERMISSIONS_CLOSE_SQL + " & " +
	DATABASE_ROOM_PERMISSION_MANAGE_MEMBERS_SQL + ") = 0) THEN 'restricted_room' " +
	"ELSE 'applied' END AS outcome), " +
	"removed AS (DELETE FROM user_server_roles h USING server_roles r, decision d " +
	"WHERE h.user_id = $2::bigint AND r.id = h.role_id AND NOT r.builtin " +
	"AND h.role_id NOT IN (SELECT role_id FROM wanted) AND d.outcome = 'applied' " +
	"RETURNING h.role_id), " +
	"added AS (INSERT INTO user_server_roles (user_id, role_id) " +
	"SELECT $2::bigint, w.role_id FROM wanted w, decision d WHERE d.outcome = 'applied' " +
	"ON CONFLICT DO NOTHING RETURNING role_id), " +
	"roles_after AS (SELECT role_id FROM held WHERE builtin OR (SELECT outcome FROM decision) " +
	"<> 'applied' UNION SELECT role_id FROM wanted WHERE (SELECT outcome FROM decision) = " +
	"'applied'), " +
	"after AS (SELECT CASE WHEN EXISTS (SELECT 1 FROM held WHERE builtin) THEN -1::bigint " +
	"ELSE COALESCE((SELECT bit_or(r.permissions) FROM server_roles r " +
	"WHERE r.id IN (SELECT role_id FROM roles_after)), 0)::bigint END AS mask), " +
	"role_rooms AS (SELECT r.id AS room_id, EXISTS (SELECT 1 FROM room_access_roles ar " +
	"WHERE ar.room_id = r.id AND ar.role_id IN (SELECT role_id FROM roles_after)) AS holds, " +
	"EXISTS (SELECT 1 FROM room_members m WHERE m.room_id = r.id " +
	"AND m.user_id = $2::bigint) AS is_member FROM rooms r " +
	"WHERE r.access = 4 AND (SELECT outcome FROM decision) = 'applied'), " +
	"changes AS (SELECT room_id, $2::bigint AS user_id, holds AS joined FROM role_rooms " +
	"WHERE holds <> is_member), " +
	"joined_rooms AS (INSERT INTO room_members (room_id, user_id) " +
	"SELECT room_id, user_id FROM changes WHERE joined ON CONFLICT DO NOTHING), " +
	"left_rooms AS (DELETE FROM room_members m USING changes c " +
	"WHERE m.room_id = c.room_id AND m.user_id = c.user_id AND NOT c.joined), " +
	"unmarked AS (DELETE FROM room_read_markers k USING changes c " +
	"WHERE k.room_id = c.room_id AND k.user_id = c.user_id AND NOT c.joined), " +
	"logged AS (INSERT INTO moderation_log (action, actor_user_id, actor_name, " +
	"target_user_id, target_name, permissions_before, permissions_after, roles_added, " +
	"roles_removed) SELECT " + DATABASE_MODERATION_SET_ROLES_SQL + ", " +
	DATABASE_MODERATION_ACTOR_SQL + ", t.id, t.nickname, t.before, (SELECT mask FROM after), " +
	"COALESCE((SELECT string_agg(r.name, ', ' ORDER BY r.position) FROM added x " +
	"JOIN server_roles r ON r.id = x.role_id), ''), " +
	"COALESCE((SELECT string_agg(r.name, ', ' ORDER BY r.position) FROM removed x " +
	"JOIN server_roles r ON r.id = x.role_id), '') FROM target t " +
	"WHERE EXISTS (SELECT 1 FROM removed) OR EXISTS (SELECT 1 FROM added)) " +
	"SELECT d.outcome, (EXISTS (SELECT 1 FROM removed) OR EXISTS (SELECT 1 FROM added))::text, " +
	"t.id::text, t.nickname, t.nickname_locked::text, " +
	"EXISTS (SELECT 1 FROM held WHERE builtin)::text, t.banned::text, " +
	"COALESCE(t.public_key_hex, ''), COALESCE(t.key_status, 0)::text, " +
	"COALESCE((SELECT string_agg(role_id::text, ',' ORDER BY role_id) FROM roles_after), ''), " +
	"t.before::text, (SELECT mask FROM after)::text, " + DATABASE_ROLE_ROOM_CHANGES_COLUMN_SQL +
	", COALESCE(t.restricted, false)::text FROM decision d LEFT JOIN target t ON true"

// Reads one role in DATABASE_ROLE_COLUMNS_SQL order starting at first. name is owned.
databaseGetRoleSummary :: proc(
	result: pg.Result,
	row: i32,
	first: i32,
) -> (
	role: common.RoleSummary,
	ok: bool,
) {
	role.id, ok = databaseGetInt(result, row, first)
	if !ok {
		return {}, false
	}
	role.name = databaseGetText(result, row, first + 1)
	mask, _ := databaseGetInt(result, row, first + 2)
	role.builtin = databaseGetBool(result, row, first + 3)
	role.permissions = common.serverPermissionsFromMask(i64(mask))
	if role.builtin {
		role.permissions = common.SERVER_PERMISSIONS_ALL
	}
	role.position, _ = databaseGetInt(result, row, first + 4)
	return role, true
}

// Appends the affected account in DATABASE_AFFECTED_COLUMNS_SQL order at first, when the row
// has one.
@(private = "file")
databaseAppendAffectedAccount :: proc(
	affected: ^[dynamic]common.DatabaseAccountPermissions,
	result: pg.Result,
	row: i32,
	first: i32,
) {
	userID, ok := databaseGetInt(result, row, first)
	if !ok {
		return
	}
	mask, _ := databaseGetInt(result, row, first + 4)
	append(
		affected,
		common.DatabaseAccountPermissions {
			userId = userID,
			nickname = databaseGetText(result, row, first + 1),
			nicknameLocked = databaseGetBool(result, row, first + 2),
			isAdmin = databaseGetBool(result, row, first + 3),
			permissions = common.serverPermissionsFromMask(i64(mask)),
		},
	)
}

databaseRoleOutcomeFromText :: proc(text: string) -> (common.DatabaseAdminOutcome, bool) {
	switch text {
	case "unknown_role":
		return .UnknownRole, true
	case "builtin_role":
		return .BuiltinRole, true
	case "name_taken":
		return .RoleNameTaken, true
	case "too_many_roles":
		return .TooManyRoles, true
	case "admin_only":
		return .AdminOnlyPermission, true
	case "role_outranks":
		return .RoleOutranks, true
	case "not_grantable":
		return .NotGrantable, true
	case "holder_outranks":
		return .HolderOutranks, true
	case "restricted_room":
		return .RestrictedRoom, true
	}
	return databaseAdminOutcomeFromText(text)
}

databaseExecuteRoleRequest :: proc(
	conn: pg.Conn,
	request: common.DatabaseRoleRequest,
) -> common.DatabaseQueryResponse {
	switch request.action {
	case .List:
		return databaseExecuteListRoles(conn)
	case .Save:
		return databaseExecuteSaveRole(conn, request)
	case .Delete:
		return databaseExecuteDeleteRole(conn, request)
	case .SetUserRoles:
		return databaseExecuteSetUserRoles(conn, request)
	case .Move:
		return databaseExecuteMoveRole(conn, request)
	}
	return databaseErrorResponse(strings.clone("unknown role request"))
}

@(private = "file")
databaseExecuteListRoles :: proc(conn: pg.Conn) -> common.DatabaseQueryResponse {
	result := databaseExecParams(conn, DATABASE_LIST_ROLES_SQL, nil)
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK {
		return databaseResultError(&result)
	}
	roleResult := common.DatabaseRoleResult {
		outcome = .Applied,
		roles   = make([dynamic]common.RoleSummary, 0, pg.n_tuples(result)),
	}
	for row in 0 ..< pg.n_tuples(result) {
		if role, ok := databaseGetRoleSummary(result, row, 0); ok {
			append(&roleResult.roles, role)
		}
	}
	return databaseSuccess(roleResult)
}

// Reads the first two columns, outcome and changed, shared by every role statement. ok false
// means the outcome was unknown, and the response to return is set.
@(private = "file")
databaseRoleOutcome :: proc(
	result: pg.Result,
) -> (
	roleResult: common.DatabaseRoleResult,
	failure: common.DatabaseQueryResponse,
	ok: bool,
) {
	outcomeText := databaseGetText(result, 0, 0)
	defer delete(outcomeText)
	outcome, outcomeOK := databaseRoleOutcomeFromText(outcomeText)
	if !outcomeOK {
		message := strings.clone("database returned an unknown role outcome")
		return {}, databaseErrorResponse(message), false
	}
	roleResult.outcome = outcome
	roleResult.changed = outcome == .Applied && databaseGetBool(result, 0, 1)
	return roleResult, {}, true
}

@(private = "file")
databaseExecuteSaveRole :: proc(
	conn: pg.Conn,
	request: common.DatabaseRoleRequest,
) -> common.DatabaseQueryResponse {
	actorParam := databaseIntParam(request.actorUserId)
	defer delete(actorParam)
	roleParam := databaseIntParam(request.roleId)
	defer delete(roleParam)
	nameParam := strings.clone_to_cstring(request.name)
	defer delete(nameParam)
	maskParam := fmt.caprintf("%d", common.serverPermissionsMask(request.permissions))
	defer delete(maskParam)
	allParam := fmt.caprintf("%d", common.serverPermissionsMask(common.SERVER_PERMISSIONS_ALL))
	defer delete(allParam)
	maxParam := databaseIntParam(common.SERVER_ROLES_MAX)
	defer delete(maxParam)
	assignableParam := fmt.caprintf(
		"%d",
		common.serverPermissionsMask(common.SERVER_PERMISSIONS_ASSIGNABLE),
	)
	defer delete(assignableParam)
	params := [?][^]byte {
		transmute([^]byte)actorParam,
		transmute([^]byte)roleParam,
		transmute([^]byte)nameParam,
		transmute([^]byte)maskParam,
		transmute([^]byte)allParam,
		transmute([^]byte)maxParam,
		transmute([^]byte)assignableParam,
	}
	result := databaseExecParams(conn, DATABASE_SAVE_ROLE_SQL, params[:])
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK || pg.n_tuples(result) < 1 {
		return databaseResultError(&result)
	}
	roleResult, failure, ok := databaseRoleOutcome(result)
	if !ok {
		return failure
	}
	if roleResult.outcome != .Applied {
		return databaseSuccess(roleResult)
	}
	role, roleOK := databaseGetRoleSummary(result, 0, 2)
	if !roleOK {
		return databaseErrorResponse(strings.clone("database returned no saved role"))
	}
	roleResult.role = role
	roleResult.affected = make([dynamic]common.DatabaseAccountPermissions)
	for row in 0 ..< pg.n_tuples(result) {
		databaseAppendAffectedAccount(&roleResult.affected, result, row, 7)
	}
	return databaseSuccess(roleResult)
}

@(private = "file")
databaseExecuteMoveRole :: proc(
	conn: pg.Conn,
	request: common.DatabaseRoleRequest,
) -> common.DatabaseQueryResponse {
	actorParam := databaseIntParam(request.actorUserId)
	defer delete(actorParam)
	roleParam := databaseIntParam(request.roleId)
	defer delete(roleParam)
	belowParam := databaseIntParam(request.belowRoleId)
	defer delete(belowParam)
	params := [?][^]byte {
		transmute([^]byte)actorParam,
		transmute([^]byte)roleParam,
		transmute([^]byte)belowParam,
	}
	result := databaseExecParams(conn, DATABASE_MOVE_ROLE_SQL, params[:])
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK || pg.n_tuples(result) < 1 {
		return databaseResultError(&result)
	}
	roleResult, failure, ok := databaseRoleOutcome(result)
	if !ok {
		return failure
	}
	if roleResult.outcome != .Applied {
		return databaseSuccess(roleResult)
	}
	roleResult.roles = make([dynamic]common.RoleSummary, 0, pg.n_tuples(result))
	for row in 0 ..< pg.n_tuples(result) {
		role, roleOK := databaseGetRoleSummary(result, row, 2)
		if !roleOK {
			continue
		}
		append(&roleResult.roles, role)
		if role.id == request.roleId {
			roleResult.role = common.RoleSummary_clone(role)
		}
	}
	return databaseSuccess(roleResult)
}

@(private = "file")
databaseExecuteDeleteRole :: proc(
	conn: pg.Conn,
	request: common.DatabaseRoleRequest,
) -> common.DatabaseQueryResponse {
	actorParam := databaseIntParam(request.actorUserId)
	defer delete(actorParam)
	roleParam := databaseIntParam(request.roleId)
	defer delete(roleParam)
	params := [?][^]byte{transmute([^]byte)actorParam, transmute([^]byte)roleParam}
	result := databaseExecParams(conn, DATABASE_DELETE_ROLE_SQL, params[:])
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK || pg.n_tuples(result) < 1 {
		return databaseResultError(&result)
	}
	roleResult, failure, ok := databaseRoleOutcome(result)
	if !ok {
		return failure
	}
	if roleResult.outcome != .Applied {
		return databaseSuccess(roleResult)
	}
	roleResult.role.id = request.roleId
	roleResult.affected = make([dynamic]common.DatabaseAccountPermissions)
	for row in 0 ..< pg.n_tuples(result) {
		databaseAppendAffectedAccount(&roleResult.affected, result, row, 2)
	}
	changes := databaseGetText(result, 0, 7)
	defer delete(changes)
	roleResult.membershipChanges = make([dynamic]common.DatabaseRoomMembershipChange)
	databaseParseRoleRoomChanges(changes, &roleResult.membershipChanges)
	holders := databaseGetText(result, 0, 8)
	defer delete(holders)
	roleResult.roomPermissionUserIDs = databaseParseIDList(holders)
	return databaseSuccess(roleResult)
}

@(private = "file")
databaseExecuteSetUserRoles :: proc(
	conn: pg.Conn,
	request: common.DatabaseRoleRequest,
) -> common.DatabaseQueryResponse {
	actorParam := databaseIntParam(request.actorUserId)
	defer delete(actorParam)
	targetParam := databaseIntParam(request.targetUserId)
	defer delete(targetParam)
	rolesParam := databaseIntArrayParam(request.roleIds[:])
	defer delete(rolesParam)
	params := [?][^]byte {
		transmute([^]byte)actorParam,
		transmute([^]byte)targetParam,
		transmute([^]byte)rolesParam,
	}
	result := databaseExecParams(conn, DATABASE_SET_USER_ROLES_SQL, params[:])
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK || pg.n_tuples(result) != 1 {
		return databaseResultError(&result)
	}
	roleResult, failure, ok := databaseRoleOutcome(result)
	if !ok {
		return failure
	}
	if roleResult.outcome != .Applied {
		return databaseSuccess(roleResult)
	}
	userID, userOK := databaseGetInt(result, 0, 2)
	if !userOK {
		return databaseErrorResponse(strings.clone("database returned an invalid user ID"))
	}
	roleIDs := databaseGetText(result, 0, 9)
	defer delete(roleIDs)
	roleResult.user = common.UserSummary {
		id               = userID,
		nickname         = databaseGetText(result, 0, 3),
		isAdmin          = databaseGetBool(result, 0, 5),
		isBanned         = databaseGetBool(result, 0, 6),
		encryptionKey    = databaseGetEncryptionKeyStatus(result, 0, 8),
		roleIds          = databaseParseIDList(roleIDs),
		isRestricted     = databaseGetBool(result, 0, 13),
	}
	roleResult.user.identityPublicKey = databaseGetIdentityPublicKey(result, 0, 7)
	before, _ := databaseGetInt(result, 0, 10)
	after, _ := databaseGetInt(result, 0, 11)
	changes := databaseGetText(result, 0, 12)
	defer delete(changes)
	roleResult.membershipChanges = make([dynamic]common.DatabaseRoomMembershipChange)
	databaseParseRoleRoomChanges(changes, &roleResult.membershipChanges)
	roleResult.roomPermissionUserIDs = make([dynamic]int)
	if roleResult.changed {
		append(&roleResult.roomPermissionUserIDs, userID)
	}
	roleResult.affected = make([dynamic]common.DatabaseAccountPermissions)
	if before != after {
		append(
			&roleResult.affected,
			common.DatabaseAccountPermissions {
				userId = userID,
				nickname = strings.clone(roleResult.user.nickname),
				nicknameLocked = databaseGetBool(result, 0, 4),
				isAdmin = roleResult.user.isAdmin,
				permissions = common.serverPermissionsFromMask(i64(after)),
			},
		)
	}
	return databaseSuccess(roleResult)
}
