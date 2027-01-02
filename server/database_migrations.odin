package server

import "core:fmt"
import "core:strings"
import "core:time"
import "pg"

// Schema migrations. The database process runs them at startup (databaseMigrateSchema), before
// it reports readiness, and records each applied one in schema_migrations, so upgrading a server
// keeps every account, room, and message. The server never drops tables on its own: a database
// it cannot migrate stops startup with a [Startup] error and is left exactly as it was.
//
// DATABASE_MIGRATIONS is append-only. A migration that has merged is never edited, reordered,
// or removed, because databases in the field already recorded it; change the schema by
// appending the next version. Every migration runs inside the startup transaction, so a
// statement that cannot run in a transaction block (CREATE INDEX CONCURRENTLY, VACUUM, CREATE
// DATABASE, ...) is not supported.
//
// To add one:
// 1. Append {version, name, sql, checks} to the list. It runs once per database, so it need not be
//    idempotent, but it keeps existing rows: columns get defaults, and nothing is dropped that a
//    client can still read. testMergedMigrationsAreNeverEdited wants its hash.
// 2. Put what it adds into its checks, and append those to DATABASE_SCHEMA_VALIDATION_SQL too. When
//    it changes an object of the baseline, replace DATABASE_BASELINE_SCHEMA_CHECKS in both with an
//    edited copy; the constant itself stays for adopting a database from rc1.
// 3. Add an SQL test in database_migrations_test.odin that migrates a schema with rows from the
//    version before, and name it in SQL_TESTS in dev/live-proof.sh.
// 4. Say in the release notes that the schema changed.
//
// A migration may take as long as it needs (#327): the log says when each begins and ends, main
// says every now and then that one is still running, and a server that is stopped or killed
// meanwhile leaves nothing behind (DATABASE_MIGRATION_SESSION_SQL).

// One schema change, applied at most once per database, in version order. checks holds the
// rows (`('name', condition)`, comma separated) that DATABASE_SCHEMA_VALIDATION_SQL adds for
// what this migration creates; the runner validates a list against its own migrations' checks,
// so a test can stop at an older version. Migration 1 leaves it empty: the baseline checks are
// DATABASE_BASELINE_SCHEMA_CHECKS.
DatabaseMigration :: struct {
	version: int,
	name:    string,
	sql:     string,
	checks:  string,
}

// The oldest PostgreSQL that HayChat works with (databaseServerRefusal).
DATABASE_POSTGRESQL_VERSION_MIN :: 17

// What one startup did to the schema version.
DatabaseMigrationOutcome :: struct {
	// The version recorded before this start: 0 for an empty or an unversioned database.
	previousVersion: int,
	// The version recorded after this start: the newest migration.
	version:         int,
	// The database held HayChat tables from before migrations (v0.1.0-rc1 or a dev database)
	// and was adopted as version 1 without running a destructive step.
	adopted:         bool,
}

// Key of the transaction-scoped advisory lock taken before reading or changing the schema
// version, so two servers starting against one database migrate one after the other. Never
// change it: an old and a new server would then not exclude each other.
DATABASE_MIGRATION_LOCK_KEY :: i64(0x4861_7943_6861_7401)

// The runner's own bookkeeping, created before the migrations are read. Not a migration, so
// that every migration, the baseline included, is recorded in it.
DATABASE_SCHEMA_MIGRATIONS_CREATE_SQL ::
	"CREATE TABLE IF NOT EXISTS schema_migrations (" +
	"version INTEGER PRIMARY KEY, " +
	"name TEXT NOT NULL, " +
	"applied_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP)"

// The tables of the baseline schema. A database with any of them but no recorded version
// predates migrations and is adopted rather than treated as empty. Frozen with migration 1.
DATABASE_BASELINE_TABLES_SQL_LIST ::
	"'users', 'server_roles', 'user_server_roles', 'rooms', 'room_members', " +
	"'chat_messages', 'direct_messages'"

// Columns: the highest recorded version (0 when none), the number of recorded versions, the
// lowest recorded version (1 when none), and how many baseline tables the current schema holds.
DATABASE_MIGRATION_STATE_SQL ::
	"SELECT COALESCE(max(version), 0)::text, count(*)::text, COALESCE(min(version), 1)::text, " +
	"(SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace " +
	"WHERE n.nspname = current_schema() AND c.relkind IN ('r', 'p') " +
	"AND c.relname IN (" + DATABASE_BASELINE_TABLES_SQL_LIST + "))::text " +
	"FROM schema_migrations"

DATABASE_MIGRATION_LOCK_SQL :: "SELECT pg_advisory_xact_lock($1::bigint)"

// Settings of the migrations' transaction, which end with it.
// - A statement_timeout of the role or the database would undo a slow migration at every start, and
//   a transaction_timeout would end its session. Every PostgreSQL that gets here knows both
//   (databaseServerRefusal).
// - PostgreSQL notices that a client is gone only when it has something to say to it. Without the
//   check, the session of a server that was stopped or killed would go on with its migration and
//   keep the server lock, and the next server would be refused until then. PostgreSQL does not
//   have it on every system (Windows), and a SET that failed would end the transaction, hence the
//   block.
DATABASE_MIGRATION_SESSION_SQL ::
	"SET LOCAL statement_timeout = 0; SET LOCAL transaction_timeout = 0; " +
	"DO $$ BEGIN SET LOCAL client_connection_check_interval = '2s'; " +
	"EXCEPTION WHEN OTHERS THEN NULL; END $$"

DATABASE_MIGRATION_RECORD_SQL ::
	"INSERT INTO schema_migrations (version, name) VALUES ($1::integer, $2)"

// Appended to every refusal: what the operator can do about it.
DATABASE_MIGRATION_RECOVERY_HINT ::
	"The server rolled back and changed nothing; it never drops tables. Restore the backup " +
	"taken before the upgrade, or, for a throwaway database, reset it (see \"Upgrades\" in " +
	"the deploy guide, deploy/README.md)"

// Migration 1: the schema of v0.1.0-rc1, statement for statement. Every statement is
// idempotent, which is what lets the runner adopt databases created before migrations existed:
// it runs this again on them, which also upgrades a protocol 7 rooms table in place.
// Never edit it; append a migration instead.
DATABASE_MIGRATION_1_BASELINE_SQL ::
	"CREATE TABLE IF NOT EXISTS users (" +
	"id BIGINT GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY, " +
	"nickname VARCHAR(32) NOT NULL UNIQUE, " +
	"public_key BYTEA, " +
	"CHECK (char_length(nickname) BETWEEN 3 AND 32)); " +
	"ALTER TABLE users ADD COLUMN IF NOT EXISTS public_key BYTEA; " +
	"CREATE UNIQUE INDEX IF NOT EXISTS users_public_key_unique ON users (public_key); " +
	"CREATE TABLE IF NOT EXISTS server_roles (" +
	"id BIGINT GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY, " +
	"name VARCHAR(32) NOT NULL UNIQUE, " +
	"CHECK (char_length(name) BETWEEN 3 AND 32)); " +
	"CREATE TABLE IF NOT EXISTS user_server_roles (" +
	"user_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE, " +
	"role_id BIGINT NOT NULL REFERENCES server_roles(id) ON DELETE CASCADE, " +
	"PRIMARY KEY (user_id, role_id)); " +
	"CREATE TABLE IF NOT EXISTS rooms (" +
	"id BIGINT GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY, " +
	"name VARCHAR(64) NOT NULL UNIQUE, " +
	"description VARCHAR(256) NOT NULL DEFAULT '', " +
	"created_by_user_id BIGINT REFERENCES users(id), " +
	"created_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP, " +
	"CHECK (char_length(name) BETWEEN 1 AND 64)); " +
	// The server creates the default room itself, before any account exists, so a room may
	// have no creator. Protocol 7 databases have the NOT NULL; this upgrades them in place.
	"ALTER TABLE rooms ALTER COLUMN created_by_user_id DROP NOT NULL; " +
	"CREATE TABLE IF NOT EXISTS room_members (" +
	"room_id BIGINT NOT NULL REFERENCES rooms(id) ON DELETE CASCADE, " +
	"user_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE, " +
	"joined_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP, " +
	"PRIMARY KEY (room_id, user_id)); " +
	"CREATE TABLE IF NOT EXISTS chat_messages (" +
	"id BIGINT GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY, " +
	"room_id BIGINT NOT NULL REFERENCES rooms(id) ON DELETE CASCADE, " +
	"sender_user_id BIGINT NOT NULL REFERENCES users(id), " +
	"content TEXT NOT NULL, " +
	"created_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP, " +
	"CHECK (char_length(content) BETWEEN 1 AND 4000)); " +
	"CREATE TABLE IF NOT EXISTS direct_messages (" +
	"id BIGINT GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY, " +
	"sender_user_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE, " +
	"recipient_user_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE, " +
	"content TEXT NOT NULL, " +
	"created_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP, " +
	"CHECK (char_length(content) BETWEEN 1 AND 4000), " +
	"CHECK (sender_user_id <> recipient_user_id)); " +
	"CREATE INDEX IF NOT EXISTS room_members_by_user_id ON room_members (user_id, room_id); " +
	"CREATE INDEX IF NOT EXISTS chat_messages_by_room_id_and_id " +
	"ON chat_messages (room_id, id DESC); " +
	// One index per direction: a conversation page reads both, and the conversation list
	// scans each user's sent and received messages.
	"CREATE INDEX IF NOT EXISTS direct_messages_by_sender_and_recipient " +
	"ON direct_messages (sender_user_id, recipient_user_id, id); " +
	"CREATE INDEX IF NOT EXISTS direct_messages_by_recipient_and_sender " +
	"ON direct_messages (recipient_user_id, sender_user_id, id);"

// Migration 2: per-user read markers for rooms and direct conversations (package B3), so unread
// counts survive a client restart and follow the account to every device.
//
// A marker is the newest message ID the user has read. Unread means (see also the list
// statements in database.odin and database_direct_messages.odin):
// - Rooms: messages from other users with an ID above the marker. Without a marker row, the
//   messages from others created after the user's room_members.joined_at, so a new account or
//   a newly created room starts with nothing unread.
// - Direct conversations: messages from the peer with an ID above the marker. Without a row,
//   every message from the peer.
// Counts are capped at common.UNREAD_COUNT_CAP.
//
// The backfill gives every existing room member a marker at the room's newest message and both
// sides of every existing conversation a marker at its newest message, so an upgraded rc1
// database starts with zero unread instead of every old message counting.
// Never edit it; append a migration instead.
DATABASE_MIGRATION_2_READ_MARKERS_SQL ::
	"CREATE TABLE room_read_markers (" +
	"user_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE, " +
	"room_id BIGINT NOT NULL REFERENCES rooms(id) ON DELETE CASCADE, " +
	"last_read_message_id BIGINT NOT NULL CHECK (last_read_message_id >= 0), " +
	"updated_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP, " +
	"PRIMARY KEY (user_id, room_id)); " +
	"CREATE TABLE direct_read_markers (" +
	"user_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE, " +
	"peer_user_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE, " +
	"last_read_message_id BIGINT NOT NULL CHECK (last_read_message_id >= 0), " +
	"updated_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP, " +
	"PRIMARY KEY (user_id, peer_user_id), " +
	"CHECK (user_id <> peer_user_id)); " +
	// The primary keys serve every lookup by user. These serve the cascades: deleting a room
	// or an account finds its markers without scanning every marker.
	"CREATE INDEX room_read_markers_by_room_id ON room_read_markers (room_id); " +
	"CREATE INDEX direct_read_markers_by_peer_user_id ON direct_read_markers (peer_user_id); " +
	// A member without a marker counts the messages created after joined_at; this index keeps
	// that a range scan instead of a walk over the room's whole history.
	"CREATE INDEX chat_messages_by_room_id_and_created_at " +
	"ON chat_messages (room_id, created_at); " +
	"INSERT INTO room_read_markers (user_id, room_id, last_read_message_id) " +
	"SELECT rm.user_id, rm.room_id, newest.id FROM room_members rm " +
	"JOIN (SELECT room_id, max(id) AS id FROM chat_messages GROUP BY room_id) newest " +
	"ON newest.room_id = rm.room_id; " +
	"INSERT INTO direct_read_markers (user_id, peer_user_id, last_read_message_id) " +
	"SELECT side.user_id, side.peer_user_id, max(side.id) FROM (" +
	"SELECT sender_user_id AS user_id, recipient_user_id AS peer_user_id, id " +
	"FROM direct_messages UNION ALL " +
	"SELECT recipient_user_id, sender_user_id, id FROM direct_messages) side " +
	"GROUP BY side.user_id, side.peer_user_id;"

// What migration 2 adds, for DATABASE_SCHEMA_VALIDATION_SQL.
DATABASE_READ_MARKERS_CHECKS ::
	"('room_read_markers table', to_regclass('room_read_markers') IS NOT NULL), " +
	"('direct_read_markers table', to_regclass('direct_read_markers') IS NOT NULL), " +
	"('room_read_markers columns', (SELECT count(*) = 4 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'room_read_markers' " +
	"AND column_name IN ('user_id', 'room_id', 'last_read_message_id', 'updated_at'))), " +
	"('direct_read_markers columns', (SELECT count(*) = 4 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'direct_read_markers' " +
	"AND column_name IN ('user_id', 'peer_user_id', 'last_read_message_id', 'updated_at'))), " +
	"('room read markers primary key', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('room_read_markers') AND contype = 'p')), " +
	"('direct read markers primary key', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('direct_read_markers') AND contype = 'p')), " +
	"('room read markers cascade', (SELECT count(*) = 2 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('room_read_markers') AND contype = 'f' " +
	"AND confdeltype = 'c')), " +
	"('direct read markers cascade', (SELECT count(*) = 2 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('direct_read_markers') AND contype = 'f' " +
	"AND confdeltype = 'c')), " +
	"('direct read markers self check', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('direct_read_markers') AND contype = 'c' " +
	"AND pg_get_constraintdef(oid) LIKE '%user_id <> peer_user_id%')), " +
	"('room read markers room index', " +
	"to_regclass('room_read_markers_by_room_id') IS NOT NULL), " +
	"('direct read markers peer index', " +
	"to_regclass('direct_read_markers_by_peer_user_id') IS NOT NULL), " +
	"('chat messages created_at index', " +
	"to_regclass('chat_messages_by_room_id_and_created_at') IS NOT NULL)"

// Migration 3 (protocol 14): admin actions and room types.
//
// - users.nickname_locked: an admin renamed the account and locked the name, so a sign-in keeps
//   it whatever the client asks for.
// - users.banned_at, users.ban_reason: a banned account cannot sign in; banned_at is NULL for
//   every account that is not banned.
// - rooms.room_type: common.RoomType as a number, only Chat (1), Voice (2), and ChatAndVoice
//   (3). Every existing room becomes ChatAndVoice, which is what rooms did before.
//
// Columns are added with defaults, so every existing row keeps its data and gets the default.
// Never edit it; append a migration instead.
DATABASE_MIGRATION_3_ADMIN_SQL ::
	"ALTER TABLE users ADD COLUMN nickname_locked BOOLEAN NOT NULL DEFAULT false; " +
	"ALTER TABLE users ADD COLUMN banned_at TIMESTAMPTZ NULL; " +
	"ALTER TABLE users ADD COLUMN ban_reason VARCHAR(256) NOT NULL DEFAULT ''; " +
	"ALTER TABLE rooms ADD COLUMN room_type SMALLINT NOT NULL DEFAULT 3 " +
	"CONSTRAINT rooms_room_type_check CHECK (room_type IN (1, 2, 3));"

// What migration 3 adds, for DATABASE_SCHEMA_VALIDATION_SQL.
DATABASE_ADMIN_CHECKS ::
	"('users nickname_locked', EXISTS (SELECT 1 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'users' " +
	"AND column_name = 'nickname_locked' AND data_type = 'boolean' AND is_nullable = 'NO')), " +
	"('users banned_at', EXISTS (SELECT 1 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'users' " +
	"AND column_name = 'banned_at' AND data_type = 'timestamp with time zone' " +
	"AND is_nullable = 'YES')), " +
	"('users ban_reason', EXISTS (SELECT 1 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'users' " +
	"AND column_name = 'ban_reason' AND data_type = 'character varying' " +
	"AND character_maximum_length = 256 AND is_nullable = 'NO')), " +
	"('rooms room_type', EXISTS (SELECT 1 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'rooms' " +
	"AND column_name = 'room_type' AND data_type = 'smallint' AND is_nullable = 'NO')), " +
	"('rooms room type check', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('rooms') AND contype = 'c' " +
	"AND conname = 'rooms_room_type_check'))"

// Migration 4 (protocol 15): room access modes and history for new members.
//
// - rooms.access: common.RoomAccess as a number, Public (1), Member invite (2) or Admin invite
//   (3). Every existing room becomes Public, which is what rooms were before: every account a
//   member, new accounts joining.
// - rooms.history_visibility: common.RoomHistoryVisibility, From join (1) or Full (2), chosen
//   at creation and fixed afterwards. Existing rooms, and any row inserted without one (the
//   default room), get Full: Public rooms always read full history, so an existing room that
//   an admin later makes invite-only keeps showing its members what they could read before.
//
// Columns are added with defaults, so every existing row keeps its data. Never edit it; append
// a migration instead.
DATABASE_MIGRATION_4_ROOM_ACCESS_SQL ::
	"ALTER TABLE rooms ADD COLUMN access SMALLINT NOT NULL DEFAULT 1 " +
	"CONSTRAINT rooms_access_check CHECK (access IN (1, 2, 3)); " +
	"ALTER TABLE rooms ADD COLUMN history_visibility SMALLINT NOT NULL DEFAULT 2 " +
	"CONSTRAINT rooms_history_visibility_check CHECK (history_visibility IN (1, 2));"

// What migration 4 adds, for DATABASE_SCHEMA_VALIDATION_SQL.
DATABASE_ROOM_ACCESS_CHECKS ::
	"('rooms access', EXISTS (SELECT 1 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'rooms' " +
	"AND column_name = 'access' AND data_type = 'smallint' AND is_nullable = 'NO')), " +
	"('rooms history_visibility', EXISTS (SELECT 1 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'rooms' " +
	"AND column_name = 'history_visibility' AND data_type = 'smallint' " +
	"AND is_nullable = 'NO')), " +
	"('rooms access check', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('rooms') AND contype = 'c' " +
	"AND conname = 'rooms_access_check')), " +
	"('rooms history visibility check', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('rooms') AND contype = 'c' " +
	"AND conname = 'rooms_history_visibility_check'))"

// Migration 5 (protocol 16, e2ee-design.md 9.2): each account's published encryption key
// bundle (design 2.2, 3.1). One row per account; the identity key the bundle is signed by is
// users.public_key, so it is not stored twice.
//
// - encryption_public_key: the X25519 public key, 32 bytes.
// - created_at_unix: the bundle's createdAt (Unix seconds), part of the signed bytes.
// - signature: the identity key's Ed25519 signature over the bundle, 64 bytes.
// - updated_at: when the row last changed (a first publish or a replacement).
//
// A new table, so every existing row is untouched: accounts start without a bundle until their
// client publishes one. Never edit it; append a migration instead.
DATABASE_MIGRATION_5_USER_ENCRYPTION_KEYS_SQL ::
	"CREATE TABLE user_encryption_keys (" +
	"user_id BIGINT PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE, " +
	"encryption_public_key BYTEA NOT NULL, " +
	"created_at_unix BIGINT NOT NULL, " +
	"signature BYTEA NOT NULL, " +
	"updated_at TIMESTAMPTZ NOT NULL DEFAULT now(), " +
	"CONSTRAINT user_encryption_keys_key_size CHECK (octet_length(encryption_public_key) = 32), " +
	"CONSTRAINT user_encryption_keys_signature_size CHECK (octet_length(signature) = 64), " +
	"CONSTRAINT user_encryption_keys_created_at CHECK (created_at_unix >= 0));"

// What migration 5 adds, for DATABASE_SCHEMA_VALIDATION_SQL.
DATABASE_USER_ENCRYPTION_KEYS_CHECKS ::
	"('user_encryption_keys table', to_regclass('user_encryption_keys') IS NOT NULL), " +
	"('user_encryption_keys columns', (SELECT count(*) = 5 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'user_encryption_keys' " +
	"AND column_name IN ('user_id', 'encryption_public_key', 'created_at_unix', 'signature', " +
	"'updated_at'))), " +
	"('user encryption keys primary key', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('user_encryption_keys') AND contype = 'p')), " +
	"('user encryption keys cascade', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('user_encryption_keys') AND contype = 'f' " +
	"AND confdeltype = 'c')), " +
	"('user encryption keys size checks', (SELECT count(*) = 3 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('user_encryption_keys') AND contype = 'c' " +
	"AND conname IN ('user_encryption_keys_key_size', 'user_encryption_keys_signature_size', " +
	"'user_encryption_keys_created_at')))"

// Migration 6 (protocol 17, e2ee-design.md 4.5, 4.6, 9.2): encrypted direct messages and the
// signed plaintext fallback.
//
// - content may be empty: an encrypted message stores its envelope and an empty content. The
//   baseline's unnamed check on content's length is dropped (found by its definition, since
//   its name depends on how the table was created) and replaced by
//   direct_messages_content_or_envelope: exactly one of a 1..4000 character content or a
//   1..8192 byte envelope (common.SEALED_ENVELOPE_MAX_BYTES).
// - client_message_id: the sender's 16-byte ID for the message, bound into the envelope's AAD
//   or the fallback's signature. NULL for messages from before protocol 17; every message
//   stored since has one, and direct_messages_sender_client_message_id makes it unique per
//   sender, so a replayed message is refused.
// - envelope: the sealed envelope, byte for byte as the sender sent it.
// - signature: the sender's Ed25519 signature over a plaintext fallback message (64 bytes);
//   NULL for encrypted messages and for messages from before protocol 17.
//
// Every existing row is plaintext without an ID or a signature, which every new check
// accepts, so no row changes. Never edit it; append a migration instead.
DATABASE_MIGRATION_6_ENCRYPTED_DIRECT_MESSAGES_SQL ::
	"DO $$ DECLARE constraint_name text; BEGIN " +
	"FOR constraint_name IN SELECT conname FROM pg_constraint " +
	"WHERE conrelid = to_regclass('direct_messages') AND contype = 'c' " +
	"AND pg_get_constraintdef(oid) LIKE '%char_length(content)%' LOOP " +
	"EXECUTE format('ALTER TABLE direct_messages DROP CONSTRAINT %I', constraint_name); " +
	"END LOOP; END $$; " +
	"ALTER TABLE direct_messages ADD COLUMN client_message_id BYTEA NULL, " +
	"ADD COLUMN envelope BYTEA NULL, ADD COLUMN signature BYTEA NULL; " +
	"ALTER TABLE direct_messages ADD CONSTRAINT direct_messages_content_or_envelope CHECK (" +
	"(envelope IS NULL AND char_length(content) BETWEEN 1 AND 4000) OR " +
	"(envelope IS NOT NULL AND content = '' AND octet_length(envelope) BETWEEN 1 AND 8192)), " +
	"ADD CONSTRAINT direct_messages_envelope_size " +
	"CHECK (octet_length(envelope) <= 8192), " +
	"ADD CONSTRAINT direct_messages_client_message_id_size " +
	"CHECK (octet_length(client_message_id) = 16), " +
	"ADD CONSTRAINT direct_messages_signature_size CHECK (octet_length(signature) = 64), " +
	"ADD CONSTRAINT direct_messages_envelope_has_id " +
	"CHECK (envelope IS NULL OR client_message_id IS NOT NULL), " +
	"ADD CONSTRAINT direct_messages_signature_on_plaintext CHECK (signature IS NULL OR " +
	"(envelope IS NULL AND client_message_id IS NOT NULL)); " +
	"CREATE UNIQUE INDEX direct_messages_sender_client_message_id " +
	"ON direct_messages (sender_user_id, client_message_id) " +
	"WHERE client_message_id IS NOT NULL;"

// What migration 6 adds, for DATABASE_SCHEMA_VALIDATION_SQL.
DATABASE_ENCRYPTED_DIRECT_MESSAGES_CHECKS ::
	"('direct_messages e2ee columns', (SELECT count(*) = 3 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'direct_messages' " +
	"AND column_name IN ('client_message_id', 'envelope', 'signature') " +
	"AND data_type = 'bytea' AND is_nullable = 'YES')), " +
	"('direct messages e2ee checks', (SELECT count(*) = 6 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('direct_messages') AND contype = 'c' " +
	"AND conname IN ('direct_messages_content_or_envelope', 'direct_messages_envelope_size', " +
	"'direct_messages_client_message_id_size', 'direct_messages_signature_size', " +
	"'direct_messages_envelope_has_id', 'direct_messages_signature_on_plaintext'))), " +
	"('direct messages content length check dropped', NOT EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('direct_messages') AND contype = 'c' " +
	"AND conname <> 'direct_messages_content_or_envelope' " +
	"AND pg_get_constraintdef(oid) LIKE '%char_length(content)%')), " +
	"('direct messages client message id index', " +
	"to_regclass('direct_messages_sender_client_message_id') IS NOT NULL)"

// Migration 7 (protocol 18, e2ee-design.md 6.1, 6.2, 9.2): encrypted rooms and their signed
// member log.
//
// - rooms.encrypted: fixed at creation (an encrypted room is never Public, rooms_encrypted_access).
// - rooms.log_version: the version of the newest stored log entry, 0 before the room's Create
//   entry and for unencrypted rooms (rooms_log_version_check).
// - room_log_entries: each entry byte for byte (common/e2ee.odin's RoomLogEntry layout), one
//   row per version. The primary key (room_id, version) makes a second entry at a version
//   impossible, so concurrent appends cannot both win; the size check is
//   common.ROOM_LOG_ENTRY_MAX_BYTES (4208).
// - room_log_managers: the managers the log names after its newest entry, kept in the same
//   transaction as each entry so a manager who is not a member can fetch the log without the
//   server replaying it. It is derived data; the log is the source.
//
// Every existing room stays unencrypted with version 0, and both tables start empty. E4b adds
// room_key_envelopes and the sealed chat_messages columns in its own migration. Never edit it;
// append a migration instead.
DATABASE_MIGRATION_7_ENCRYPTED_ROOM_LOG_SQL ::
	"ALTER TABLE rooms ADD COLUMN encrypted BOOLEAN NOT NULL DEFAULT false, " +
	"ADD COLUMN log_version BIGINT NOT NULL DEFAULT 0; " +
	"ALTER TABLE rooms ADD CONSTRAINT rooms_encrypted_access " +
	"CHECK (NOT encrypted OR access IN (2, 3)), " +
	"ADD CONSTRAINT rooms_log_version_check " +
	"CHECK (log_version >= 0 AND (encrypted OR log_version = 0)); " +
	"CREATE TABLE room_log_entries (" +
	"room_id BIGINT NOT NULL REFERENCES rooms(id) ON DELETE CASCADE, " +
	"version BIGINT NOT NULL, " +
	"entry BYTEA NOT NULL, " +
	"created_at TIMESTAMPTZ NOT NULL DEFAULT now(), " +
	"PRIMARY KEY (room_id, version), " +
	"CONSTRAINT room_log_entries_version_check CHECK (version >= 1), " +
	"CONSTRAINT room_log_entries_entry_size " +
	"CHECK (octet_length(entry) BETWEEN 1 AND 4208)); " +
	"CREATE TABLE room_log_managers (" +
	"room_id BIGINT NOT NULL REFERENCES rooms(id) ON DELETE CASCADE, " +
	"user_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE, " +
	"PRIMARY KEY (room_id, user_id)); " +
	"CREATE INDEX room_log_managers_by_user_id ON room_log_managers (user_id, room_id);"

// What migration 7 adds, for DATABASE_SCHEMA_VALIDATION_SQL.
DATABASE_ENCRYPTED_ROOM_LOG_CHECKS ::
	"('rooms encrypted', EXISTS (SELECT 1 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'rooms' " +
	"AND column_name = 'encrypted' AND data_type = 'boolean' AND is_nullable = 'NO')), " +
	"('rooms log_version', EXISTS (SELECT 1 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'rooms' " +
	"AND column_name = 'log_version' AND data_type = 'bigint' AND is_nullable = 'NO')), " +
	"('rooms encryption checks', (SELECT count(*) = 2 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('rooms') AND contype = 'c' " +
	"AND conname IN ('rooms_encrypted_access', 'rooms_log_version_check'))), " +
	"('room_log_entries table', to_regclass('room_log_entries') IS NOT NULL), " +
	"('room_log_entries columns', (SELECT count(*) = 4 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'room_log_entries' " +
	"AND column_name IN ('room_id', 'version', 'entry', 'created_at'))), " +
	"('room log entries primary key', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('room_log_entries') AND contype = 'p')), " +
	"('room log entries checks', (SELECT count(*) = 2 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('room_log_entries') AND contype = 'c' " +
	"AND conname IN ('room_log_entries_version_check', 'room_log_entries_entry_size'))), " +
	"('room log entries cascade', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('room_log_entries') AND contype = 'f' " +
	"AND confdeltype = 'c')), " +
	"('room_log_managers table', to_regclass('room_log_managers') IS NOT NULL), " +
	"('room log managers primary key', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('room_log_managers') AND contype = 'p')), " +
	"('room log managers cascades', (SELECT count(*) = 2 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('room_log_managers') AND contype = 'f' " +
	"AND confdeltype = 'c')), " +
	"('room log managers index', to_regclass('room_log_managers_by_user_id') IS NOT NULL)"

// Migration 8 (protocol 19, e2ee-design.md 6.3-6.5, 9.2): sender chains in encrypted rooms.
//
// - chat_messages: content may be empty for a sealed message. client_message_id (16 bytes),
//   sealed (the SealedRoomMessage byte for byte, 1..8192 bytes) and the chain position the
//   server read from it (epoch, chain_id, chain_index), all NULL for plaintext messages.
//   chat_messages_content_or_sealed: exactly one of a 1..4000 character content or a sealed
//   message with content ''; chat_messages_sealed_fields: a sealed row has every one of the
//   other four. chat_messages_sender_client_message_id refuses a reused client message ID per
//   sender and chat_messages_sender_chain_index a reused chain index, so an index is never
//   stored twice (design 6.3).
// - room_key_envelopes: one SenderKey envelope per row, byte for byte, with the user IDs its
//   wraps name (recipient_user_ids, so a fetch returns only envelopes with a wrap for the
//   requester), indexed by (room_id, epoch) and by chain.
//
// The baseline's unnamed content check is dropped by its definition, as migration 6 did for
// direct_messages. Every existing row is plaintext, which the new checks accept, so no row
// changes. Never edit it; append a migration instead.
DATABASE_MIGRATION_8_ROOM_SENDER_CHAINS_SQL ::
	"DO $$ DECLARE constraint_name text; BEGIN " +
	"FOR constraint_name IN SELECT conname FROM pg_constraint " +
	"WHERE conrelid = to_regclass('chat_messages') AND contype = 'c' " +
	"AND pg_get_constraintdef(oid) LIKE '%char_length(content)%' LOOP " +
	"EXECUTE format('ALTER TABLE chat_messages DROP CONSTRAINT %I', constraint_name); " +
	"END LOOP; END $$; " +
	"ALTER TABLE chat_messages ADD COLUMN client_message_id BYTEA NULL, " +
	"ADD COLUMN sealed BYTEA NULL, ADD COLUMN epoch BIGINT NULL, " +
	"ADD COLUMN chain_id BYTEA NULL, ADD COLUMN chain_index INTEGER NULL; " +
	"ALTER TABLE chat_messages ADD CONSTRAINT chat_messages_content_or_sealed CHECK (" +
	"(sealed IS NULL AND char_length(content) BETWEEN 1 AND 4000) OR " +
	"(sealed IS NOT NULL AND content = '' AND octet_length(sealed) BETWEEN 1 AND 8192)), " +
	"ADD CONSTRAINT chat_messages_sealed_fields CHECK (" +
	"(sealed IS NULL AND client_message_id IS NULL AND epoch IS NULL AND chain_id IS NULL " +
	"AND chain_index IS NULL) OR (sealed IS NOT NULL AND client_message_id IS NOT NULL " +
	"AND epoch IS NOT NULL AND chain_id IS NOT NULL AND chain_index IS NOT NULL)), " +
	"ADD CONSTRAINT chat_messages_client_message_id_size " +
	"CHECK (octet_length(client_message_id) = 16), " +
	"ADD CONSTRAINT chat_messages_chain_id_size CHECK (octet_length(chain_id) = 16), " +
	"ADD CONSTRAINT chat_messages_chain_position_check " +
	"CHECK (epoch >= 1 AND chain_index BETWEEN 0 AND 999); " +
	"CREATE UNIQUE INDEX chat_messages_sender_client_message_id " +
	"ON chat_messages (sender_user_id, client_message_id) WHERE client_message_id IS NOT NULL; " +
	"CREATE UNIQUE INDEX chat_messages_sender_chain_index " +
	"ON chat_messages (sender_user_id, chain_id, chain_index) WHERE chain_id IS NOT NULL; " +
	"CREATE TABLE room_key_envelopes (" +
	"id BIGINT GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY, " +
	"room_id BIGINT NOT NULL REFERENCES rooms(id) ON DELETE CASCADE, " +
	"epoch BIGINT NOT NULL, " +
	"sender_user_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE, " +
	"chain_id BYTEA NOT NULL, " +
	"recipient_user_ids BIGINT[] NOT NULL, " +
	"envelope BYTEA NOT NULL, " +
	"created_at TIMESTAMPTZ NOT NULL DEFAULT now(), " +
	"CONSTRAINT room_key_envelopes_epoch_check CHECK (epoch >= 1), " +
	"CONSTRAINT room_key_envelopes_chain_id_size CHECK (octet_length(chain_id) = 16), " +
	"CONSTRAINT room_key_envelopes_recipients_check " +
	"CHECK (cardinality(recipient_user_ids) BETWEEN 1 AND 100), " +
	"CONSTRAINT room_key_envelopes_envelope_size " +
	"CHECK (octet_length(envelope) BETWEEN 1 AND 8192)); " +
	"CREATE INDEX room_key_envelopes_by_room_id_and_epoch " +
	"ON room_key_envelopes (room_id, epoch); " +
	"CREATE INDEX room_key_envelopes_by_chain " +
	"ON room_key_envelopes (room_id, sender_user_id, chain_id);"

// What migration 8 adds, for DATABASE_SCHEMA_VALIDATION_SQL.
DATABASE_ROOM_SENDER_CHAINS_CHECKS ::
	"('chat_messages e2ee columns', (SELECT count(*) = 5 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'chat_messages' " +
	"AND column_name IN ('client_message_id', 'sealed', 'epoch', 'chain_id', 'chain_index') " +
	"AND is_nullable = 'YES')), " +
	"('chat messages e2ee checks', (SELECT count(*) = 5 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('chat_messages') AND contype = 'c' " +
	"AND conname IN ('chat_messages_content_or_sealed', 'chat_messages_sealed_fields', " +
	"'chat_messages_client_message_id_size', 'chat_messages_chain_id_size', " +
	"'chat_messages_chain_position_check'))), " +
	"('chat messages content length check dropped', NOT EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('chat_messages') AND contype = 'c' " +
	"AND conname <> 'chat_messages_content_or_sealed' " +
	"AND pg_get_constraintdef(oid) LIKE '%char_length(content)%')), " +
	"('chat messages client message id index', " +
	"to_regclass('chat_messages_sender_client_message_id') IS NOT NULL), " +
	"('chat messages chain index index', " +
	"to_regclass('chat_messages_sender_chain_index') IS NOT NULL), " +
	"('room_key_envelopes table', to_regclass('room_key_envelopes') IS NOT NULL), " +
	"('room_key_envelopes columns', (SELECT count(*) = 8 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'room_key_envelopes' " +
	"AND column_name IN ('id', 'room_id', 'epoch', 'sender_user_id', 'chain_id', " +
	"'recipient_user_ids', 'envelope', 'created_at'))), " +
	"('room key envelopes checks', (SELECT count(*) = 4 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('room_key_envelopes') AND contype = 'c' " +
	"AND conname IN ('room_key_envelopes_epoch_check', 'room_key_envelopes_chain_id_size', " +
	"'room_key_envelopes_recipients_check', 'room_key_envelopes_envelope_size'))), " +
	"('room key envelopes cascades', (SELECT count(*) = 2 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('room_key_envelopes') AND contype = 'f' " +
	"AND confdeltype = 'c')), " +
	"('room key envelopes epoch index', " +
	"to_regclass('room_key_envelopes_by_room_id_and_epoch') IS NOT NULL), " +
	"('room key envelopes chain index', " +
	"to_regclass('room_key_envelopes_by_chain') IS NOT NULL)"

// Migration 9 (protocol 20, e2ee-design.md 6.6): Full history in encrypted rooms.
//
// - room_key_envelopes.forwarder_user_id: NULL for a SenderKey envelope (sealed by
//   sender_user_id, the chain's sender), and the forwarding account for a RoomKeyForward
//   envelope of sender_user_id's chain. room_key_envelopes_forward_check: a forwarder is a
//   positive ID other than the sender, and a forward has exactly one recipient.
//
// The column has no foreign key: migration 8's checks count the table's cascading keys (two),
// and the server never deletes accounts. A forward whose forwarder was deleted by hand stays
// valid, because clients verify it against the identity the room's member log names. Every
// existing row is a SenderKey envelope and keeps NULL. Never edit it; append a migration
// instead.
DATABASE_MIGRATION_9_ROOM_KEY_FORWARDS_SQL ::
	"ALTER TABLE room_key_envelopes ADD COLUMN forwarder_user_id BIGINT NULL; " +
	"ALTER TABLE room_key_envelopes ADD CONSTRAINT room_key_envelopes_forward_check " +
	"CHECK (forwarder_user_id IS NULL OR (forwarder_user_id >= 1 " +
	"AND forwarder_user_id <> sender_user_id AND cardinality(recipient_user_ids) = 1));"

// What migration 9 adds, for DATABASE_SCHEMA_VALIDATION_SQL.
DATABASE_ROOM_KEY_FORWARDS_CHECKS ::
	"('room_key_envelopes forwarder_user_id', EXISTS (SELECT 1 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'room_key_envelopes' " +
	"AND column_name = 'forwarder_user_id' AND data_type = 'bigint' AND is_nullable = 'YES')), " +
	"('room key envelopes forward check', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('room_key_envelopes') AND contype = 'c' " +
	"AND conname = 'room_key_envelopes_forward_check'))"

// Migration 10 (protocol 22, #82, #90): every message is signed by its sender.
//
// - Unsigned rows are deleted: every plaintext room message (none had a signature before
//   protocol 22) and every direct message from before protocol 17 (plaintext without a
//   signature). Clients never show a message without its sender's valid signature, so these
//   rows could never be read again; deleting them keeps the server's unread counts and
//   conversation list in step with what clients show. Read markers are message IDs and stay
//   valid.
// - chat_messages.signature: the sender's Ed25519 signature over a plaintext message
//   (signPlaintextRoomMessage, 64 bytes, chat_messages_signature_size); NULL for a sealed one,
//   which carries its own. chat_messages_sealed_fields is replaced under the same name: a
//   plaintext row has a client message ID and a signature and no chain fields, a sealed row a
//   client message ID, its chain fields and no signature column. The unique index on
//   (sender_user_id, client_message_id) now refuses a reused ID for plaintext too.
// - direct_messages_signed: a direct message is an envelope or carries a signature.
//
// Never edit it; append a migration instead.
DATABASE_MIGRATION_10_SIGNED_MESSAGES_SQL ::
	"DELETE FROM chat_messages WHERE sealed IS NULL; " +
	"DELETE FROM direct_messages WHERE envelope IS NULL AND signature IS NULL; " +
	"ALTER TABLE chat_messages ADD COLUMN signature BYTEA NULL; " +
	"ALTER TABLE chat_messages DROP CONSTRAINT chat_messages_sealed_fields; " +
	"ALTER TABLE chat_messages ADD CONSTRAINT chat_messages_sealed_fields CHECK (" +
	"(sealed IS NULL AND client_message_id IS NOT NULL AND signature IS NOT NULL " +
	"AND epoch IS NULL AND chain_id IS NULL AND chain_index IS NULL) OR " +
	"(sealed IS NOT NULL AND client_message_id IS NOT NULL AND signature IS NULL " +
	"AND epoch IS NOT NULL AND chain_id IS NOT NULL AND chain_index IS NOT NULL)), " +
	"ADD CONSTRAINT chat_messages_signature_size CHECK (octet_length(signature) = 64); " +
	"ALTER TABLE direct_messages ADD CONSTRAINT direct_messages_signed " +
	"CHECK (envelope IS NOT NULL OR signature IS NOT NULL);"

// What migration 10 adds, for DATABASE_SCHEMA_VALIDATION_SQL.
DATABASE_SIGNED_MESSAGES_CHECKS ::
	"('chat_messages signature', EXISTS (SELECT 1 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'chat_messages' " +
	"AND column_name = 'signature' AND data_type = 'bytea' AND is_nullable = 'YES')), " +
	"('chat messages signed fields', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('chat_messages') AND contype = 'c' " +
	"AND conname = 'chat_messages_sealed_fields' " +
	"AND pg_get_constraintdef(oid) LIKE '%signature IS NOT NULL%')), " +
	"('chat messages signature size', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('chat_messages') AND contype = 'c' " +
	"AND conname = 'chat_messages_signature_size')), " +
	"('direct messages signed', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('direct_messages') AND contype = 'c' " +
	"AND conname = 'direct_messages_signed'))"

// Migration 11 (protocol 23, #95): roles and server permissions.
//
// - server_roles.permissions: the role's common.ServerPermissions as a BIGINT mask (bit N is
//   ServerPermission N). Existing roles get none.
// - server_roles.builtin: true only for admin (server_roles_builtin_admin), at most one row
//   (server_roles_one_builtin). The built-in role cannot be renamed, deleted or reduced.
// - server_roles.position: display order only, ascending.
//
// The admin role is created when it is missing, so every database has it from now on, and gets
// every permission known today (511, ManageRooms .. RenameUsers); the server also treats it as
// holding every permission whatever the column says (database_roles.odin). Other existing roles
// keep their holders and are ordered by ID.
//
// Never edit it; append a migration instead.
DATABASE_MIGRATION_11_ROLES_SQL ::
	"ALTER TABLE server_roles ADD COLUMN permissions BIGINT NOT NULL DEFAULT 0, " +
	"ADD COLUMN builtin BOOLEAN NOT NULL DEFAULT false, " +
	"ADD COLUMN position INTEGER NOT NULL DEFAULT 0; " +
	"INSERT INTO server_roles (name) SELECT 'admin' " +
	"WHERE NOT EXISTS (SELECT 1 FROM server_roles WHERE name = 'admin'); " +
	"UPDATE server_roles SET builtin = true, permissions = 511, position = 0 " +
	"WHERE name = 'admin'; " +
	"UPDATE server_roles SET position = id WHERE NOT builtin; " +
	"ALTER TABLE server_roles ADD CONSTRAINT server_roles_builtin_admin " +
	"CHECK (NOT builtin OR name = 'admin'), " +
	"ADD CONSTRAINT server_roles_position_check CHECK (position >= 0); " +
	"CREATE UNIQUE INDEX server_roles_one_builtin ON server_roles (builtin) WHERE builtin;"

// What migration 11 adds, for DATABASE_SCHEMA_VALIDATION_SQL.
DATABASE_ROLES_CHECKS ::
	"('server_roles permissions', EXISTS (SELECT 1 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'server_roles' " +
	"AND column_name = 'permissions' AND data_type = 'bigint' AND is_nullable = 'NO')), " +
	"('server_roles builtin', EXISTS (SELECT 1 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'server_roles' " +
	"AND column_name = 'builtin' AND data_type = 'boolean' AND is_nullable = 'NO')), " +
	"('server_roles position', EXISTS (SELECT 1 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'server_roles' " +
	"AND column_name = 'position' AND data_type = 'integer' AND is_nullable = 'NO')), " +
	"('server roles builtin admin', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('server_roles') AND contype = 'c' " +
	"AND conname = 'server_roles_builtin_admin')), " +
	"('server roles position check', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('server_roles') AND contype = 'c' " +
	"AND conname = 'server_roles_position_check')), " +
	"('server roles one builtin', to_regclass('server_roles_one_builtin') IS NOT NULL)"

// Migration 12 (protocol 24, #96): room permissions and role rooms.
//
// - rooms.everyone_permissions: what every member may do, a common.RoomPermissions mask (bit N
//   is RoomPermission N). Existing rooms get Send + Speak (3), what everyone could do before.
// - room_role_permissions (room_id, role_id, permissions): allow-only grants to a role's
//   holders who are members, both keys cascading.
// - room_access_roles (room_id, role_id): a Role room's access roles, both keys cascading.
// - rooms_access_check now also allows 4 (Role), and rooms_encrypted_not_role keeps encrypted
//   rooms out of it. No existing room is a Role room, so no membership changes.
//
// Never edit it; append a migration instead.
DATABASE_MIGRATION_12_ROOM_PERMISSIONS_SQL ::
	"ALTER TABLE rooms ADD COLUMN everyone_permissions BIGINT NOT NULL DEFAULT 3; " +
	"ALTER TABLE rooms ADD CONSTRAINT rooms_everyone_permissions_check " +
	"CHECK (everyone_permissions >= 0); " +
	"ALTER TABLE rooms DROP CONSTRAINT rooms_access_check; " +
	"ALTER TABLE rooms ADD CONSTRAINT rooms_access_check CHECK (access IN (1, 2, 3, 4)), " +
	"ADD CONSTRAINT rooms_encrypted_not_role CHECK (NOT encrypted OR access <> 4); " +
	"CREATE TABLE room_role_permissions (" +
	"room_id BIGINT NOT NULL REFERENCES rooms(id) ON DELETE CASCADE, " +
	"role_id BIGINT NOT NULL REFERENCES server_roles(id) ON DELETE CASCADE, " +
	"permissions BIGINT NOT NULL, " +
	"CONSTRAINT room_role_permissions_check CHECK (permissions > 0), " +
	"PRIMARY KEY (room_id, role_id)); " +
	"CREATE INDEX room_role_permissions_by_role_id ON room_role_permissions (role_id); " +
	"CREATE TABLE room_access_roles (" +
	"room_id BIGINT NOT NULL REFERENCES rooms(id) ON DELETE CASCADE, " +
	"role_id BIGINT NOT NULL REFERENCES server_roles(id) ON DELETE CASCADE, " +
	"PRIMARY KEY (room_id, role_id)); " +
	"CREATE INDEX room_access_roles_by_role_id ON room_access_roles (role_id);"

// What migration 12 adds, for DATABASE_SCHEMA_VALIDATION_SQL.
DATABASE_ROOM_PERMISSIONS_CHECKS ::
	"('rooms everyone_permissions', EXISTS (SELECT 1 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'rooms' " +
	"AND column_name = 'everyone_permissions' AND data_type = 'bigint' " +
	"AND is_nullable = 'NO')), " +
	"('rooms everyone permissions check', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('rooms') AND contype = 'c' " +
	"AND conname = 'rooms_everyone_permissions_check')), " +
	"('rooms access check allows role', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('rooms') AND contype = 'c' " +
	"AND conname = 'rooms_access_check' AND pg_get_constraintdef(oid) LIKE '%4%')), " +
	"('rooms encrypted not role', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('rooms') AND contype = 'c' " +
	"AND conname = 'rooms_encrypted_not_role')), " +
	"('room_role_permissions table', to_regclass('room_role_permissions') IS NOT NULL), " +
	"('room_role_permissions columns', (SELECT count(*) = 3 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'room_role_permissions' " +
	"AND column_name IN ('room_id', 'role_id', 'permissions'))), " +
	"('room role permissions primary key', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('room_role_permissions') AND contype = 'p')), " +
	"('room role permissions cascades', (SELECT count(*) = 2 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('room_role_permissions') AND contype = 'f' " +
	"AND confdeltype = 'c')), " +
	"('room role permissions role index', " +
	"to_regclass('room_role_permissions_by_role_id') IS NOT NULL), " +
	"('room_access_roles table', to_regclass('room_access_roles') IS NOT NULL), " +
	"('room_access_roles columns', (SELECT count(*) = 2 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'room_access_roles' " +
	"AND column_name IN ('room_id', 'role_id'))), " +
	"('room access roles primary key', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('room_access_roles') AND contype = 'p')), " +
	"('room access roles cascades', (SELECT count(*) = 2 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('room_access_roles') AND contype = 'f' " +
	"AND confdeltype = 'c')), " +
	"('room access roles role index', to_regclass('room_access_roles_by_role_id') IS NOT NULL)"

// Migration 13 (protocol 25, #43 G1, plan D7-D14): registration. server_settings is one row
// (id 1) holding the registration mode, migrated as Open (1) so an upgrade changes nothing.
// invites keeps only sha256 of each code (32 bytes, unique), its creator (NULL for an
// operator's code), note, expiry, use limit and count, revocation, the room a restricted code
// joins and whether approval is skipped; invite_roles the roles a code grants.
// registration_requests holds one sign-up request per identity key (status 1 pending, 2
// approved, 3 declined) with the requested name, the reason (1..500 characters) and the code.
// users gains restricted (every existing account stays unrestricted) and invite_id, the code
// an account came in through, for auditing.
DATABASE_MIGRATION_13_REGISTRATION_SQL ::
	"CREATE TABLE server_settings (" +
	"id SMALLINT PRIMARY KEY DEFAULT 1, " +
	"registration_mode SMALLINT NOT NULL DEFAULT 1, " +
	"CONSTRAINT server_settings_one_row CHECK (id = 1), " +
	"CONSTRAINT server_settings_registration_mode_check " +
	"CHECK (registration_mode IN (1, 2, 3))); " +
	"INSERT INTO server_settings (id, registration_mode) VALUES (1, 1); " +
	"CREATE TABLE invites (" +
	"id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY, " +
	"code_hash BYTEA NOT NULL, " +
	"created_by_user_id BIGINT NULL REFERENCES users(id) ON DELETE SET NULL, " +
	"note VARCHAR(200) NOT NULL DEFAULT '', " +
	"created_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP, " +
	"expires_at TIMESTAMPTZ NULL, " +
	"max_uses INTEGER NULL, " +
	"uses INTEGER NOT NULL DEFAULT 0, " +
	"revoked_at TIMESTAMPTZ NULL, " +
	"room_id BIGINT NULL REFERENCES rooms(id) ON DELETE SET NULL, " +
	"restricted BOOLEAN NOT NULL DEFAULT false, " +
	"skip_approval BOOLEAN NOT NULL DEFAULT false, " +
	"CONSTRAINT invites_code_hash_unique UNIQUE (code_hash), " +
	"CONSTRAINT invites_code_hash_size CHECK (octet_length(code_hash) = 32), " +
	"CONSTRAINT invites_uses_check CHECK (uses >= 0 AND (max_uses IS NULL OR " +
	"(max_uses > 0 AND uses <= max_uses))), " +
	"CONSTRAINT invites_room_restricted CHECK (restricted OR room_id IS NULL)); " +
	"CREATE INDEX invites_by_created_by_user_id ON invites (created_by_user_id); " +
	"CREATE INDEX invites_by_room_id ON invites (room_id); " +
	"CREATE TABLE invite_roles (" +
	"invite_id BIGINT NOT NULL REFERENCES invites(id) ON DELETE CASCADE, " +
	"role_id BIGINT NOT NULL REFERENCES server_roles(id) ON DELETE CASCADE, " +
	"PRIMARY KEY (invite_id, role_id)); " +
	"CREATE INDEX invite_roles_by_role_id ON invite_roles (role_id); " +
	"CREATE TABLE registration_requests (" +
	"id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY, " +
	"public_key BYTEA NOT NULL, " +
	"nickname VARCHAR(32) NOT NULL, " +
	"reason VARCHAR(500) NOT NULL, " +
	"invite_id BIGINT NOT NULL REFERENCES invites(id) ON DELETE CASCADE, " +
	"status SMALLINT NOT NULL DEFAULT 1, " +
	"decided_by_user_id BIGINT NULL REFERENCES users(id) ON DELETE SET NULL, " +
	"decision_reason VARCHAR(500) NOT NULL DEFAULT '', " +
	"created_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP, " +
	"decided_at TIMESTAMPTZ NULL, " +
	"CONSTRAINT registration_requests_public_key_unique UNIQUE (public_key), " +
	"CONSTRAINT registration_requests_public_key_size CHECK (octet_length(public_key) = 32), " +
	"CONSTRAINT registration_requests_status_check CHECK (status IN (1, 2, 3)), " +
	"CONSTRAINT registration_requests_reason_check " +
	"CHECK (char_length(reason) BETWEEN 1 AND 500)); " +
	"CREATE INDEX registration_requests_by_status ON registration_requests (status, id); " +
	"CREATE INDEX registration_requests_by_invite_id ON registration_requests (invite_id); " +
	"ALTER TABLE users ADD COLUMN restricted BOOLEAN NOT NULL DEFAULT false, " +
	"ADD COLUMN invite_id BIGINT NULL REFERENCES invites(id) ON DELETE SET NULL;"

// What migration 13 adds, for DATABASE_SCHEMA_VALIDATION_SQL.
DATABASE_REGISTRATION_CHECKS ::
	"('server_settings table', to_regclass('server_settings') IS NOT NULL), " +
	"('server_settings one row', (SELECT count(*) = 1 FROM server_settings)), " +
	"('server settings registration mode check', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('server_settings') AND contype = 'c' " +
	"AND conname = 'server_settings_registration_mode_check')), " +
	"('invites table', to_regclass('invites') IS NOT NULL), " +
	"('invites columns', (SELECT count(*) = 12 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'invites' AND column_name IN " +
	"('id', 'code_hash', 'created_by_user_id', 'note', 'created_at', 'expires_at', " +
	"'max_uses', 'uses', 'revoked_at', 'room_id', 'restricted', 'skip_approval'))), " +
	"('invites code hash unique', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('invites') AND contype = 'u' " +
	"AND conname = 'invites_code_hash_unique')), " +
	"('invites code hash size', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('invites') AND contype = 'c' " +
	"AND conname = 'invites_code_hash_size')), " +
	"('invites uses check', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('invites') AND contype = 'c' " +
	"AND conname = 'invites_uses_check')), " +
	"('invite_roles table', to_regclass('invite_roles') IS NOT NULL), " +
	"('invite roles cascades', (SELECT count(*) = 2 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('invite_roles') AND contype = 'f' " +
	"AND confdeltype = 'c')), " +
	"('registration_requests table', to_regclass('registration_requests') IS NOT NULL), " +
	"('registration requests public key unique', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('registration_requests') AND contype = 'u' " +
	"AND conname = 'registration_requests_public_key_unique')), " +
	"('registration requests status check', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('registration_requests') AND contype = 'c' " +
	"AND conname = 'registration_requests_status_check')), " +
	"('registration requests status index', " +
	"to_regclass('registration_requests_by_status') IS NOT NULL), " +
	"('users restricted', EXISTS (SELECT 1 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'users' " +
	"AND column_name = 'restricted' AND data_type = 'boolean' AND is_nullable = 'NO')), " +
	"('users invite_id', EXISTS (SELECT 1 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'users' " +
	"AND column_name = 'invite_id' AND data_type = 'bigint' AND is_nullable = 'YES'))"

// Migration 14 (attachments, protocol 26, attachments plan F1): one row per uploaded blob. The
// file itself is in HAYCHAT_ATTACHMENT_DIR under a name made from blob_id (16 random bytes the
// server chose). owner_user_id uploaded it to a room (room_id) or a direct conversation with
// peer_user_id; state is 0 Uploading, 1 Ready, 2 Bound, 3 Removed; size is declared at begin and
// exact at finish; sha256 is set at finish. A blob is bound to at most one message
// (chat_message_id or direct_message_id, F2), and the link turns NULL when the message goes, so
// the sweeper can delete the blob. removed_* record a tombstone (a cancelled or mismatched
// upload, or an admin's removal in F3).
DATABASE_MIGRATION_14_ATTACHMENTS_SQL ::
	"CREATE TABLE attachments (" +
	"id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY, " +
	"blob_id BYTEA NOT NULL, " +
	"owner_user_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE, " +
	"room_id BIGINT NULL REFERENCES rooms(id) ON DELETE SET NULL, " +
	"peer_user_id BIGINT NULL REFERENCES users(id) ON DELETE SET NULL, " +
	"encrypted BOOLEAN NOT NULL, " +
	"state SMALLINT NOT NULL DEFAULT 0, " +
	"size BIGINT NOT NULL, " +
	"received BIGINT NOT NULL DEFAULT 0, " +
	"sha256 BYTEA NULL, " +
	"chat_message_id BIGINT NULL REFERENCES chat_messages(id) ON DELETE SET NULL, " +
	"direct_message_id BIGINT NULL REFERENCES direct_messages(id) ON DELETE SET NULL, " +
	"created_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP, " +
	"last_chunk_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP, " +
	"completed_at TIMESTAMPTZ NULL, " +
	"bound_at TIMESTAMPTZ NULL, " +
	"removed_by_user_id BIGINT NULL REFERENCES users(id) ON DELETE SET NULL, " +
	"removed_at TIMESTAMPTZ NULL, " +
	"CONSTRAINT attachments_blob_id_unique UNIQUE (blob_id), " +
	"CONSTRAINT attachments_blob_id_size CHECK (octet_length(blob_id) = 16), " +
	"CONSTRAINT attachments_state_check CHECK (state IN (0, 1, 2, 3)), " +
	"CONSTRAINT attachments_size_check CHECK (size > 0 AND received >= 0 AND received <= size), " +
	"CONSTRAINT attachments_sha256_size CHECK (sha256 IS NULL OR octet_length(sha256) = 32), " +
	"CONSTRAINT attachments_one_conversation CHECK (room_id IS NULL OR peer_user_id IS NULL), " +
	"CONSTRAINT attachments_one_message " +
	"CHECK (chat_message_id IS NULL OR direct_message_id IS NULL)); " +
	"CREATE INDEX attachments_by_owner_and_state ON attachments (owner_user_id, state); " +
	"CREATE INDEX attachments_by_chat_message_id ON attachments (chat_message_id); " +
	"CREATE INDEX attachments_by_direct_message_id ON attachments (direct_message_id); " +
	"CREATE INDEX attachments_by_state_and_last_chunk_at " +
	"ON attachments (state, last_chunk_at);"

// What migration 14 adds, for DATABASE_SCHEMA_VALIDATION_SQL.
DATABASE_ATTACHMENTS_CHECKS ::
	"('attachments table', to_regclass('attachments') IS NOT NULL), " +
	"('attachments columns', (SELECT count(*) = 18 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'attachments' AND column_name IN " +
	"('id', 'blob_id', 'owner_user_id', 'room_id', 'peer_user_id', 'encrypted', 'state', " +
	"'size', 'received', 'sha256', 'chat_message_id', 'direct_message_id', 'created_at', " +
	"'last_chunk_at', 'completed_at', 'bound_at', 'removed_by_user_id', 'removed_at'))), " +
	"('attachments blob id unique', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('attachments') AND contype = 'u' " +
	"AND conname = 'attachments_blob_id_unique')), " +
	"('attachments checks', (SELECT count(*) = 6 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('attachments') AND contype = 'c' AND conname IN " +
	"('attachments_blob_id_size', 'attachments_state_check', 'attachments_size_check', " +
	"'attachments_sha256_size', 'attachments_one_conversation', " +
	"'attachments_one_message'))), " +
	"('attachments message links set null', (SELECT count(*) = 2 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('attachments') AND contype = 'f' AND confdeltype = 'n' " +
	"AND confrelid IN (to_regclass('chat_messages'), to_regclass('direct_messages')))), " +
	"('attachments owner cascades', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('attachments') AND contype = 'f' AND confdeltype = 'c' " +
	"AND confrelid = to_regclass('users'))), " +
	"('attachments owner index', to_regclass('attachments_by_owner_and_state') IS NOT NULL), " +
	"('attachments chat message index', " +
	"to_regclass('attachments_by_chat_message_id') IS NOT NULL), " +
	"('attachments direct message index', " +
	"to_regclass('attachments_by_direct_message_id') IS NOT NULL), " +
	"('attachments sweep index', " +
	"to_regclass('attachments_by_state_and_last_chunk_at') IS NOT NULL)"

// Migration 15 (attachments on messages, protocol 27, attachments plan F2: D14-D16, D20).
//
// - chat_messages.attachment_count and direct_messages.attachment_count: how many blobs the
//   message carries (0..4), set by the insert that binds them. chat_messages_content_or_sealed
//   and direct_messages_content_or_envelope are replaced under the same names: a plaintext
//   message's content is 1..4000 characters, or empty when it has attachments (D15).
// - attachments.position (0..3, the blob's place in its message's list), name and media_type
//   (a plaintext message's file name, 1..255 bytes, and media type, 1..100 bytes, which its v2
//   signature covers; NULL for a sealed message's blob, whose name is inside the seal). Set by
//   the binding insert; a tombstone keeps them, so the message's signature still verifies.
// - rooms.everyone_permissions gains AttachFiles (16) in every existing room, and its default
//   becomes 19 (common.ROOM_PERMISSIONS_DEFAULT), so nothing changes until a manager takes the
//   bit away.
//
// Every existing message has content and no attachments, which the new checks accept. Never
// edit it; append a migration instead.
DATABASE_MIGRATION_15_ATTACHMENTS_ON_MESSAGES_SQL ::
	"ALTER TABLE chat_messages ADD COLUMN attachment_count SMALLINT NOT NULL DEFAULT 0, " +
	"ADD CONSTRAINT chat_messages_attachment_count_check " +
	"CHECK (attachment_count BETWEEN 0 AND 4), " +
	"DROP CONSTRAINT chat_messages_content_or_sealed, " +
	"ADD CONSTRAINT chat_messages_content_or_sealed CHECK (" +
	"(sealed IS NULL AND (char_length(content) BETWEEN 1 AND 4000 OR " +
	"(content = '' AND attachment_count > 0))) OR " +
	"(sealed IS NOT NULL AND content = '' AND octet_length(sealed) BETWEEN 1 AND 8192)); " +
	"ALTER TABLE direct_messages ADD COLUMN attachment_count SMALLINT NOT NULL DEFAULT 0, " +
	"ADD CONSTRAINT direct_messages_attachment_count_check " +
	"CHECK (attachment_count BETWEEN 0 AND 4), " +
	"DROP CONSTRAINT direct_messages_content_or_envelope, " +
	"ADD CONSTRAINT direct_messages_content_or_envelope CHECK (" +
	"(envelope IS NULL AND (char_length(content) BETWEEN 1 AND 4000 OR " +
	"(content = '' AND attachment_count > 0))) OR " +
	"(envelope IS NOT NULL AND content = '' AND octet_length(envelope) BETWEEN 1 AND 8192)); " +
	"ALTER TABLE attachments ADD COLUMN position SMALLINT NULL, " +
	"ADD COLUMN name TEXT NULL, ADD COLUMN media_type TEXT NULL, " +
	"ADD CONSTRAINT attachments_position_check CHECK (position BETWEEN 0 AND 3), " +
	"ADD CONSTRAINT attachments_name_size CHECK (octet_length(name) BETWEEN 1 AND 255), " +
	"ADD CONSTRAINT attachments_media_type_size " +
	"CHECK (octet_length(media_type) BETWEEN 1 AND 100); " +
	"UPDATE rooms SET everyone_permissions = everyone_permissions | 16; " +
	"ALTER TABLE rooms ALTER COLUMN everyone_permissions SET DEFAULT 19;"

// What migration 15 adds, for DATABASE_SCHEMA_VALIDATION_SQL. Its default check accepts 115 too
// since migration 19 moved the default on (protocol 36): every migration's checks run against the
// newest schema. Only this check changed; the migration's SQL did not.
DATABASE_ATTACHMENTS_ON_MESSAGES_CHECKS ::
	"('message attachment counts', (SELECT count(*) = 2 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name IN ('chat_messages', " +
	"'direct_messages') AND column_name = 'attachment_count' AND data_type = 'smallint' " +
	"AND is_nullable = 'NO')), " +
	"('message attachment count checks', (SELECT count(*) = 2 FROM pg_constraint " +
	"WHERE contype = 'c' AND ((conrelid = to_regclass('chat_messages') " +
	"AND conname = 'chat_messages_attachment_count_check') " +
	"OR (conrelid = to_regclass('direct_messages') " +
	"AND conname = 'direct_messages_attachment_count_check')))), " +
	"('message content allows attachments', (SELECT count(*) = 2 FROM pg_constraint " +
	"WHERE contype = 'c' AND pg_get_constraintdef(oid) LIKE '%attachment_count > 0%' " +
	"AND ((conrelid = to_regclass('chat_messages') " +
	"AND conname = 'chat_messages_content_or_sealed') " +
	"OR (conrelid = to_regclass('direct_messages') " +
	"AND conname = 'direct_messages_content_or_envelope')))), " +
	"('attachments message columns', (SELECT count(*) = 3 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'attachments' " +
	"AND column_name IN ('position', 'name', 'media_type') AND is_nullable = 'YES')), " +
	"('attachments message checks', (SELECT count(*) = 3 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('attachments') AND contype = 'c' AND conname IN " +
	"('attachments_position_check', 'attachments_name_size', " +
	"'attachments_media_type_size'))), " +
	"('rooms everyone permissions default', EXISTS (SELECT 1 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'rooms' " +
	"AND column_name = 'everyone_permissions' AND column_default IN ('19', '115')))"

// Migration 16 (the attachment removal log, protocol 29, #138). attachment_removals keeps one
// row per removal: the blob, its owner, the removing admin (NULL for deploy/sql/
// remove-attachment.sql, or an admin account since deleted), the time and the reason, kept
// indefinitely (the volume is tiny). It is a log, so it has no foreign key to attachments: a
// row outlives the sweeper deleting a tombstone's row. room_id and the message links turn NULL
// when their row goes; direct (the file was for a direct conversation) and encrypted stay, so
// the client can still say where it was. name is a plaintext file's name; an encrypted file's
// name is inside its message's seal and never reaches the server.
//
// Backfill: one row per existing admin or SQL removal, with no reason (it was only logged).
// F1 also made tombstones of cancelled and mismatched uploads (DATABASE_ATTACHMENT_ABANDON_SQL,
// owner as removed_by_user_id); those were Uploading, which never sets completed_at, while a
// removal applies only to a Ready or Bound blob, which DATABASE_ATTACHMENT_FINISH_SQL gave
// completed_at. So completed_at IS NOT NULL tells them apart, also for an admin removing its own
// file. Never edit it; append a migration instead.
DATABASE_MIGRATION_16_ATTACHMENT_REMOVALS_SQL ::
	"CREATE TABLE attachment_removals (" +
	"id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY, " +
	"blob_id BYTEA NOT NULL, " +
	"owner_user_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE, " +
	"removed_by_user_id BIGINT NULL REFERENCES users(id) ON DELETE SET NULL, " +
	"removed_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP, " +
	"reason TEXT NULL, " +
	"room_id BIGINT NULL REFERENCES rooms(id) ON DELETE SET NULL, " +
	"direct BOOLEAN NOT NULL DEFAULT false, " +
	"encrypted BOOLEAN NOT NULL DEFAULT false, " +
	"chat_message_id BIGINT NULL REFERENCES chat_messages(id) ON DELETE SET NULL, " +
	"direct_message_id BIGINT NULL REFERENCES direct_messages(id) ON DELETE SET NULL, " +
	"name TEXT NULL, " +
	"CONSTRAINT attachment_removals_blob_id_size CHECK (octet_length(blob_id) = 16), " +
	"CONSTRAINT attachment_removals_reason_size " +
	"CHECK (octet_length(reason) BETWEEN 1 AND 500), " +
	"CONSTRAINT attachment_removals_name_size CHECK (octet_length(name) BETWEEN 1 AND 255), " +
	"CONSTRAINT attachment_removals_one_message " +
	"CHECK (chat_message_id IS NULL OR direct_message_id IS NULL)); " +
	"CREATE INDEX attachment_removals_by_blob_id ON attachment_removals (blob_id); " +
	"INSERT INTO attachment_removals (blob_id, owner_user_id, removed_by_user_id, removed_at, " +
	"room_id, direct, encrypted, chat_message_id, direct_message_id, name) " +
	"SELECT a.blob_id, a.owner_user_id, a.removed_by_user_id, a.removed_at, a.room_id, " +
	"(a.room_id IS NULL AND (a.peer_user_id IS NOT NULL OR a.direct_message_id IS NOT NULL)), " +
	"a.encrypted, a.chat_message_id, a.direct_message_id, " +
	"CASE WHEN a.encrypted THEN NULL ELSE a.name END FROM attachments a " +
	"WHERE a.state = 3 AND a.removed_at IS NOT NULL AND a.completed_at IS NOT NULL " +
	"ORDER BY a.removed_at, a.id;"

// What migration 16 adds, for DATABASE_SCHEMA_VALIDATION_SQL.
DATABASE_ATTACHMENT_REMOVALS_CHECKS ::
	"('attachment_removals table', to_regclass('attachment_removals') IS NOT NULL), " +
	"('attachment_removals columns', (SELECT count(*) = 12 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'attachment_removals' " +
	"AND column_name IN ('id', 'blob_id', 'owner_user_id', 'removed_by_user_id', " +
	"'removed_at', 'reason', 'room_id', 'direct', 'encrypted', 'chat_message_id', " +
	"'direct_message_id', 'name'))), " +
	"('attachment_removals checks', (SELECT count(*) = 4 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('attachment_removals') AND contype = 'c' AND conname IN " +
	"('attachment_removals_blob_id_size', 'attachment_removals_reason_size', " +
	"'attachment_removals_name_size', 'attachment_removals_one_message'))), " +
	"('attachment_removals links set null', (SELECT count(*) = 4 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('attachment_removals') AND contype = 'f' " +
	"AND confdeltype = 'n')), " +
	"('attachment_removals owner cascades', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('attachment_removals') AND contype = 'f' " +
	"AND confdeltype = 'c' AND confrelid = to_regclass('users'))), " +
	"('attachment_removals no attachments key', NOT EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('attachment_removals') AND contype = 'f' " +
	"AND confrelid = to_regclass('attachments'))), " +
	"('attachment_removals blob index', " +
	"to_regclass('attachment_removals_by_blob_id') IS NOT NULL)"

// Migration 17 (editing and deleting messages, protocol 30, #76,
// docs/plan/2026-11-19-message-edit-delete.md).
//
// - chat_messages and direct_messages: edit_count (0..MESSAGE_EDITS_MAX, D12), edited_at (the
//   latest edit's time), deleted_at, deleted_by_user_id (the account that deleted it: the author
//   or, for a room message, an admin; NULL once that account is gone) and delete_signature (the
//   author's signature, 64 bytes; NULL for an admin's delete, D6). *_deleted_fields: only a
//   tombstone has a deleter or a signature.
// - chat_messages_content_or_sealed, chat_messages_sealed_fields,
//   direct_messages_content_or_envelope and direct_messages_signed are replaced under the same
//   names so that a tombstone passes (D7): content '', no sealed bytes or envelope, no
//   signature, no attachments, and its client_message_id (and a sealed room message's epoch,
//   chain_id and chain_index) kept, so the unique indexes still refuse a reused ID or chain
//   index. Every other row is checked as before.
// - chat_message_edits and direct_message_edits: one row per edit, oldest first by id, cascading
//   with their message and sender. A plaintext edit has content (0..4000 characters; empty only
//   for a message with attachments, which the edit statement checks, D9) and a signature; a
//   sealed one its sealed bytes (a room's SealedRoomMessage with the chain position the server
//   read from it, or a direct message's envelope) and an empty content. (sender_user_id,
//   client_message_id) is unique, and so is a room edit's (sender_user_id, chain_id,
//   chain_index); the edit and post statements also check the other table, so an ID or chain
//   index is used once across messages and edits. A delete deletes the message's edits (D7).
//
// Every existing message has no edit and is not deleted, which every new check accepts. Never
// edit it; append a migration instead.
DATABASE_MIGRATION_17_MESSAGE_EDITS_SQL ::
	"ALTER TABLE chat_messages ADD COLUMN edit_count SMALLINT NOT NULL DEFAULT 0, " +
	"ADD COLUMN edited_at TIMESTAMPTZ NULL, ADD COLUMN deleted_at TIMESTAMPTZ NULL, " +
	"ADD COLUMN deleted_by_user_id BIGINT NULL REFERENCES users(id) ON DELETE SET NULL, " +
	"ADD COLUMN delete_signature BYTEA NULL, " +
	"ADD CONSTRAINT chat_messages_edit_count_check CHECK (edit_count BETWEEN 0 AND 100), " +
	"ADD CONSTRAINT chat_messages_delete_signature_size " +
	"CHECK (octet_length(delete_signature) = 64), " +
	"ADD CONSTRAINT chat_messages_deleted_fields CHECK (deleted_at IS NOT NULL OR " +
	"(deleted_by_user_id IS NULL AND delete_signature IS NULL)), " +
	"DROP CONSTRAINT chat_messages_content_or_sealed, " +
	"ADD CONSTRAINT chat_messages_content_or_sealed CHECK (" +
	"(deleted_at IS NOT NULL AND content = '' AND sealed IS NULL AND attachment_count = 0) OR " +
	"(deleted_at IS NULL AND ((sealed IS NULL AND (char_length(content) BETWEEN 1 AND 4000 OR " +
	"(content = '' AND attachment_count > 0))) OR " +
	"(sealed IS NOT NULL AND content = '' AND octet_length(sealed) BETWEEN 1 AND 8192)))), " +
	"DROP CONSTRAINT chat_messages_sealed_fields, " +
	"ADD CONSTRAINT chat_messages_sealed_fields CHECK (" +
	"(deleted_at IS NOT NULL AND sealed IS NULL AND signature IS NULL " +
	"AND client_message_id IS NOT NULL AND ((epoch IS NULL AND chain_id IS NULL " +
	"AND chain_index IS NULL) OR (epoch IS NOT NULL AND chain_id IS NOT NULL " +
	"AND chain_index IS NOT NULL))) OR (deleted_at IS NULL AND (" +
	"(sealed IS NULL AND client_message_id IS NOT NULL AND signature IS NOT NULL " +
	"AND epoch IS NULL AND chain_id IS NULL AND chain_index IS NULL) OR " +
	"(sealed IS NOT NULL AND client_message_id IS NOT NULL AND signature IS NULL " +
	"AND epoch IS NOT NULL AND chain_id IS NOT NULL AND chain_index IS NOT NULL)))); " +
	"ALTER TABLE direct_messages ADD COLUMN edit_count SMALLINT NOT NULL DEFAULT 0, " +
	"ADD COLUMN edited_at TIMESTAMPTZ NULL, ADD COLUMN deleted_at TIMESTAMPTZ NULL, " +
	"ADD COLUMN deleted_by_user_id BIGINT NULL REFERENCES users(id) ON DELETE SET NULL, " +
	"ADD COLUMN delete_signature BYTEA NULL, " +
	"ADD CONSTRAINT direct_messages_edit_count_check CHECK (edit_count BETWEEN 0 AND 100), " +
	"ADD CONSTRAINT direct_messages_delete_signature_size " +
	"CHECK (octet_length(delete_signature) = 64), " +
	"ADD CONSTRAINT direct_messages_deleted_fields CHECK (deleted_at IS NOT NULL OR " +
	"(deleted_by_user_id IS NULL AND delete_signature IS NULL)), " +
	"DROP CONSTRAINT direct_messages_content_or_envelope, " +
	"ADD CONSTRAINT direct_messages_content_or_envelope CHECK (" +
	"(deleted_at IS NOT NULL AND content = '' AND envelope IS NULL AND attachment_count = 0) " +
	"OR (deleted_at IS NULL AND ((envelope IS NULL AND (char_length(content) BETWEEN 1 AND " +
	"4000 OR (content = '' AND attachment_count > 0))) OR " +
	"(envelope IS NOT NULL AND content = '' AND octet_length(envelope) BETWEEN 1 AND 8192)))), " +
	"DROP CONSTRAINT direct_messages_signed, " +
	"ADD CONSTRAINT direct_messages_signed CHECK (envelope IS NOT NULL OR " +
	"signature IS NOT NULL OR (deleted_at IS NOT NULL AND client_message_id IS NOT NULL)); " +
	"CREATE TABLE chat_message_edits (" +
	"id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY, " +
	"message_id BIGINT NOT NULL REFERENCES chat_messages(id) ON DELETE CASCADE, " +
	"sender_user_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE, " +
	"client_message_id BYTEA NOT NULL, " +
	"content TEXT NOT NULL DEFAULT '', " +
	"sealed BYTEA NULL, " +
	"signature BYTEA NULL, " +
	"chain_id BYTEA NULL, " +
	"chain_index INTEGER NULL, " +
	"created_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP, " +
	"CONSTRAINT chat_message_edits_client_message_id_size " +
	"CHECK (octet_length(client_message_id) = 16), " +
	"CONSTRAINT chat_message_edits_content_or_sealed CHECK (" +
	"(sealed IS NULL AND signature IS NOT NULL AND octet_length(signature) = 64 " +
	"AND char_length(content) <= 4000 " +
	"AND chain_id IS NULL AND chain_index IS NULL) OR " +
	"(sealed IS NOT NULL AND signature IS NULL AND content = '' " +
	"AND octet_length(sealed) BETWEEN 1 AND 8192 AND octet_length(chain_id) = 16 " +
	"AND chain_index BETWEEN 0 AND 999))); " +
	"CREATE INDEX chat_message_edits_by_message_id ON chat_message_edits (message_id, id); " +
	"CREATE UNIQUE INDEX chat_message_edits_sender_client_message_id " +
	"ON chat_message_edits (sender_user_id, client_message_id); " +
	"CREATE UNIQUE INDEX chat_message_edits_sender_chain_index " +
	"ON chat_message_edits (sender_user_id, chain_id, chain_index) WHERE chain_id IS NOT NULL; " +
	"CREATE TABLE direct_message_edits (" +
	"id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY, " +
	"message_id BIGINT NOT NULL REFERENCES direct_messages(id) ON DELETE CASCADE, " +
	"sender_user_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE, " +
	"client_message_id BYTEA NOT NULL, " +
	"content TEXT NOT NULL DEFAULT '', " +
	"envelope BYTEA NULL, " +
	"signature BYTEA NULL, " +
	"created_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP, " +
	"CONSTRAINT direct_message_edits_client_message_id_size " +
	"CHECK (octet_length(client_message_id) = 16), " +
	"CONSTRAINT direct_message_edits_content_or_envelope CHECK (" +
	"(envelope IS NULL AND signature IS NOT NULL AND octet_length(signature) = 64 " +
	"AND char_length(content) <= 4000) OR " +
	"(envelope IS NOT NULL AND signature IS NULL AND content = '' " +
	"AND octet_length(envelope) BETWEEN 1 AND 8192))); " +
	"CREATE INDEX direct_message_edits_by_message_id ON direct_message_edits (message_id, id); " +
	"CREATE UNIQUE INDEX direct_message_edits_sender_client_message_id " +
	"ON direct_message_edits (sender_user_id, client_message_id);"

// What migration 17 adds, for DATABASE_SCHEMA_VALIDATION_SQL.
DATABASE_MESSAGE_EDITS_CHECKS ::
	"('message edit columns', (SELECT count(*) = 10 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name IN ('chat_messages', " +
	"'direct_messages') AND column_name IN ('edit_count', 'edited_at', 'deleted_at', " +
	"'deleted_by_user_id', 'delete_signature'))), " +
	"('message edit and tombstone checks', (SELECT count(*) = 6 FROM pg_constraint " +
	"WHERE contype = 'c' AND ((conrelid = to_regclass('chat_messages') AND conname IN " +
	"('chat_messages_edit_count_check', 'chat_messages_delete_signature_size', " +
	"'chat_messages_deleted_fields')) OR (conrelid = to_regclass('direct_messages') " +
	"AND conname IN ('direct_messages_edit_count_check', " +
	"'direct_messages_delete_signature_size', 'direct_messages_deleted_fields'))))), " +
	"('message checks allow tombstones', (SELECT count(*) = 4 FROM pg_constraint " +
	"WHERE contype = 'c' AND pg_get_constraintdef(oid) LIKE '%deleted_at IS NOT NULL%' " +
	"AND ((conrelid = to_regclass('chat_messages') AND conname IN " +
	"('chat_messages_content_or_sealed', 'chat_messages_sealed_fields')) " +
	"OR (conrelid = to_regclass('direct_messages') AND conname IN " +
	"('direct_messages_content_or_envelope', 'direct_messages_signed'))))), " +
	"('message deleters set null', (SELECT count(*) = 2 FROM pg_constraint " +
	"WHERE contype = 'f' AND confdeltype = 'n' AND confrelid = to_regclass('users') " +
	"AND conrelid IN (to_regclass('chat_messages'), to_regclass('direct_messages')))), " +
	"('chat_message_edits table', to_regclass('chat_message_edits') IS NOT NULL), " +
	"('chat_message_edits columns', (SELECT count(*) = 10 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'chat_message_edits' " +
	"AND column_name IN ('id', 'message_id', 'sender_user_id', 'client_message_id', " +
	"'content', 'sealed', 'signature', 'chain_id', 'chain_index', 'created_at'))), " +
	"('chat_message_edits checks', (SELECT count(*) = 2 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('chat_message_edits') AND contype = 'c' AND conname IN " +
	"('chat_message_edits_client_message_id_size', 'chat_message_edits_content_or_sealed'))), " +
	"('chat_message_edits cascades', (SELECT count(*) = 2 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('chat_message_edits') AND contype = 'f' " +
	"AND confdeltype = 'c')), " +
	"('chat message edits message index', " +
	"to_regclass('chat_message_edits_by_message_id') IS NOT NULL), " +
	"('chat message edits client message id index', " +
	"to_regclass('chat_message_edits_sender_client_message_id') IS NOT NULL), " +
	"('chat message edits chain index index', " +
	"to_regclass('chat_message_edits_sender_chain_index') IS NOT NULL), " +
	"('direct_message_edits table', to_regclass('direct_message_edits') IS NOT NULL), " +
	"('direct_message_edits columns', (SELECT count(*) = 8 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'direct_message_edits' " +
	"AND column_name IN ('id', 'message_id', 'sender_user_id', 'client_message_id', " +
	"'content', 'envelope', 'signature', 'created_at'))), " +
	"('direct_message_edits checks', (SELECT count(*) = 2 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('direct_message_edits') AND contype = 'c' AND conname IN " +
	"('direct_message_edits_client_message_id_size', " +
	"'direct_message_edits_content_or_envelope'))), " +
	"('direct_message_edits cascades', (SELECT count(*) = 2 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('direct_message_edits') AND contype = 'f' " +
	"AND confdeltype = 'c')), " +
	"('direct message edits message index', " +
	"to_regclass('direct_message_edits_by_message_id') IS NOT NULL), " +
	"('direct message edits client message id index', " +
	"to_regclass('direct_message_edits_sender_client_message_id') IS NOT NULL)"

// Migration 18 (database change notifications, #116, the mechanism #75 shares).
//
// - haychat_notify_row_id(): a trigger function that sends NOTIFY on the channel named by its
//   first trigger argument with the changed row's id as the payload. Channel names are
//   DATABASE_CHANGE_CHANNEL_* in database_notifications.odin.
// - users_restricted_notify: after an UPDATE that changes users.restricted, notify
//   'haychat_restricted' with the account's ID. PostgreSQL delivers it when the transaction
//   commits (never for a rolled-back one) and folds identical notifications of one transaction
//   into one. The server's database listener (database_notifications.odin) hands the IDs to the
//   router, which applies the change like ClientAdminSetRestricted, so an operator's
//   `UPDATE users SET restricted = ...` reaches connected sessions without a restart. The
//   router's own ClientAdminSetRestricted fires it too; the router finds its set already
//   current and sends nothing more.
//
// No row changes. Never edit it; append a migration instead.
DATABASE_MIGRATION_18_CHANGE_NOTIFICATIONS_SQL ::
	"CREATE FUNCTION haychat_notify_row_id() RETURNS trigger LANGUAGE plpgsql AS $$ " +
	"BEGIN PERFORM pg_notify(TG_ARGV[0], NEW.id::text); RETURN NULL; END $$; " +
	"CREATE TRIGGER users_restricted_notify AFTER UPDATE OF restricted ON users " +
	"FOR EACH ROW WHEN (OLD.restricted IS DISTINCT FROM NEW.restricted) " +
	"EXECUTE FUNCTION haychat_notify_row_id('haychat_restricted')"

// What migration 18 adds, for DATABASE_SCHEMA_VALIDATION_SQL.
DATABASE_CHANGE_NOTIFICATIONS_CHECKS ::
	"('haychat_notify_row_id function', " +
	"to_regprocedure('haychat_notify_row_id()') IS NOT NULL), " +
	"('users restricted notify trigger', EXISTS (SELECT 1 FROM pg_trigger " +
	"WHERE tgrelid = to_regclass('users') AND tgname = 'users_restricted_notify' " +
	"AND NOT tgisinternal AND tgenabled <> 'D' " +
	"AND tgfoid = to_regprocedure('haychat_notify_row_id()')))"

// Migration 19 (video room permissions, protocol 36, video design V4 and V10).
//
// - rooms.everyone_permissions gains ShareCamera (32) and ShareScreen (64) in every existing
//   room, and its default becomes 115 (common.ROOM_PERMISSIONS_DEFAULT), so every member may
//   share until a manager takes a bit away, as migration 15 did for AttachFiles. Role grants
//   (room_role_permissions) are unchanged.
//
// Never edit it; append a migration instead.
DATABASE_MIGRATION_19_VIDEO_ROOM_PERMISSIONS_SQL ::
	"UPDATE rooms SET everyone_permissions = everyone_permissions | 96; " +
	"ALTER TABLE rooms ALTER COLUMN everyone_permissions SET DEFAULT 115;"

// What migration 19 changes, for DATABASE_SCHEMA_VALIDATION_SQL.
DATABASE_VIDEO_ROOM_PERMISSIONS_CHECKS ::
	"('rooms everyone permissions video default', EXISTS (SELECT 1 " +
	"FROM information_schema.columns WHERE table_schema = current_schema() " +
	"AND table_name = 'rooms' AND column_name = 'everyone_permissions' " +
	"AND column_default = '115'))"

// Migration 20 (video settings, protocol 36, video design 4.1, V4, V12, V20).
//
// - server_settings gains the admin's video settings with V12's defaults: camera and screen
//   sharing on, 10 streams per room, 32 per server, 100000 kbps of video egress in total, and
//   per kind the bitrate, width, height and frame rate caps (camera 1500 kbps at 1280x720 and 30
//   fps, screen 3000 kbps at 1920x1080 and 30 fps). CHECK constraints bound them: streams
//   0..1000 (0 means none may start), total 0..10000000 kbps (0 means no limit), a stream's
//   bitrate 100..50000 kbps, width 160..3840, height 120..2160, frame rate 1..60
//   (common.videoSettingsAreValid holds the same bounds).
//
// Never edit it; append a migration instead.
DATABASE_MIGRATION_20_VIDEO_SETTINGS_SQL ::
	"ALTER TABLE server_settings " +
	"ADD COLUMN video_camera_enabled BOOLEAN NOT NULL DEFAULT true, " +
	"ADD COLUMN video_screen_enabled BOOLEAN NOT NULL DEFAULT true, " +
	"ADD COLUMN video_max_streams_per_room INTEGER NOT NULL DEFAULT 10, " +
	"ADD COLUMN video_max_streams_per_server INTEGER NOT NULL DEFAULT 32, " +
	"ADD COLUMN video_max_total_kbps INTEGER NOT NULL DEFAULT 100000, " +
	"ADD COLUMN video_camera_max_kbps INTEGER NOT NULL DEFAULT 1500, " +
	"ADD COLUMN video_camera_max_width INTEGER NOT NULL DEFAULT 1280, " +
	"ADD COLUMN video_camera_max_height INTEGER NOT NULL DEFAULT 720, " +
	"ADD COLUMN video_camera_max_fps INTEGER NOT NULL DEFAULT 30, " +
	"ADD COLUMN video_screen_max_kbps INTEGER NOT NULL DEFAULT 3000, " +
	"ADD COLUMN video_screen_max_width INTEGER NOT NULL DEFAULT 1920, " +
	"ADD COLUMN video_screen_max_height INTEGER NOT NULL DEFAULT 1080, " +
	"ADD COLUMN video_screen_max_fps INTEGER NOT NULL DEFAULT 30, " +
	"ADD CONSTRAINT server_settings_video_streams_check " +
	"CHECK (video_max_streams_per_room BETWEEN 0 AND 1000 " +
	"AND video_max_streams_per_server BETWEEN 0 AND 1000), " +
	"ADD CONSTRAINT server_settings_video_total_kbps_check " +
	"CHECK (video_max_total_kbps BETWEEN 0 AND 10000000), " +
	"ADD CONSTRAINT server_settings_video_camera_check " +
	"CHECK (video_camera_max_kbps BETWEEN 100 AND 50000 " +
	"AND video_camera_max_width BETWEEN 160 AND 3840 " +
	"AND video_camera_max_height BETWEEN 120 AND 2160 " +
	"AND video_camera_max_fps BETWEEN 1 AND 60), " +
	"ADD CONSTRAINT server_settings_video_screen_check " +
	"CHECK (video_screen_max_kbps BETWEEN 100 AND 50000 " +
	"AND video_screen_max_width BETWEEN 160 AND 3840 " +
	"AND video_screen_max_height BETWEEN 120 AND 2160 " +
	"AND video_screen_max_fps BETWEEN 1 AND 60);"

// What migration 20 adds, for DATABASE_SCHEMA_VALIDATION_SQL.
DATABASE_VIDEO_SETTINGS_CHECKS ::
	"('server settings video columns', (SELECT count(*) = 13 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'server_settings' " +
	"AND is_nullable = 'NO' AND column_name IN ('video_camera_enabled', " +
	"'video_screen_enabled', 'video_max_streams_per_room', 'video_max_streams_per_server', " +
	"'video_max_total_kbps', 'video_camera_max_kbps', 'video_camera_max_width', " +
	"'video_camera_max_height', 'video_camera_max_fps', 'video_screen_max_kbps', " +
	"'video_screen_max_width', 'video_screen_max_height', 'video_screen_max_fps'))), " +
	"('server settings video checks', (SELECT count(*) = 4 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('server_settings') AND contype = 'c' AND conname IN " +
	"('server_settings_video_streams_check', 'server_settings_video_total_kbps_check', " +
	"'server_settings_video_camera_check', 'server_settings_video_screen_check')))"

// Migration 21 (encryption key bundle v2, protocol 39, #246, post-quantum design 4.3).
//
// - user_encryption_keys gains kem_algorithm SMALLINT NULL and kem_public_key BYTEA NULL: the
//   bundle's ML-KEM algorithm (1, ML-KEM-768) and its public key (1184 bytes for algorithm 1).
//   user_encryption_keys_kem_check holds both or neither, the algorithm known and the key its
//   size (the NOT NULL tests matter: a check that comes out NULL, as `NULL = 1` does, passes).
//   Existing rows keep NULL in both: they are version 1 bundles, which the server reports as
//   no bundle until the account's client publishes a version 2 one.
//
// Never edit it; append a migration instead.
DATABASE_MIGRATION_21_ENCRYPTION_KEY_BUNDLE_V2_SQL ::
	"ALTER TABLE user_encryption_keys " +
	"ADD COLUMN kem_algorithm SMALLINT NULL, " +
	"ADD COLUMN kem_public_key BYTEA NULL, " +
	"ADD CONSTRAINT user_encryption_keys_kem_check " +
	"CHECK ((kem_algorithm IS NULL AND kem_public_key IS NULL) OR " +
	"(kem_algorithm IS NOT NULL AND kem_public_key IS NOT NULL AND " +
	"kem_algorithm = 1 AND octet_length(kem_public_key) = 1184));"

// What migration 21 adds, for DATABASE_SCHEMA_VALIDATION_SQL.
DATABASE_ENCRYPTION_KEY_BUNDLE_V2_CHECKS ::
	"('user encryption keys kem columns', (SELECT count(*) = 2 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'user_encryption_keys' " +
	"AND is_nullable = 'YES' AND ((column_name = 'kem_algorithm' AND data_type = 'smallint') " +
	"OR (column_name = 'kem_public_key' AND data_type = 'bytea')))), " +
	"('user encryption keys kem check', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('user_encryption_keys') AND contype = 'c' " +
	"AND conname = 'user_encryption_keys_kem_check'))"

// Migration 22 (envelope version 2, protocol 40, #247, post-quantum design 5.3, 6, PQ2).
//
// - room_key_envelope_wraps: one row per wrap of a version 2 room key envelope
//   (envelope_id, user_id, wrap), the 1144-byte hybrid wrap (common.ENVELOPE_V2_WRAP_SIZE) for
//   that recipient, stored in the statement that stores the envelope. room_key_envelopes.envelope
//   then holds only the signed core, and a fetch sends each recipient the core and its own wrap.
//   Rows go with their envelope (ON DELETE CASCADE) and with a recipient's rejection.
//   recipient_user_ids stays the list of recipients for every row. Version 1 rows (whole
//   envelopes) have no wraps rows.
// - The size checks rise for version 2: a direct message envelope or a sealed direct message
//   edit up to 16384 bytes (common.SEALED_DIRECT_MESSAGE_ENVELOPE_MAX_BYTES), a room key
//   envelope core up to 12288 (SEALED_ENVELOPE_CORE_MAX_BYTES). The checks keep their names;
//   the content-or-envelope checks are migration 17's with the new bound.
//
// Every existing row is a version 1 envelope of at most 8192 bytes, which the new checks
// accept. Never edit it; append a migration instead.
DATABASE_MIGRATION_22_ENVELOPE_V2_SQL ::
	"ALTER TABLE direct_messages DROP CONSTRAINT direct_messages_envelope_size, " +
	"ADD CONSTRAINT direct_messages_envelope_size " +
	"CHECK (octet_length(envelope) <= 16384), " +
	"DROP CONSTRAINT direct_messages_content_or_envelope, " +
	"ADD CONSTRAINT direct_messages_content_or_envelope CHECK (" +
	"(deleted_at IS NOT NULL AND content = '' AND envelope IS NULL AND attachment_count = 0) " +
	"OR (deleted_at IS NULL AND ((envelope IS NULL AND (char_length(content) BETWEEN 1 AND " +
	"4000 OR (content = '' AND attachment_count > 0))) OR " +
	"(envelope IS NOT NULL AND content = '' AND octet_length(envelope) BETWEEN 1 AND " +
	"16384)))); " +
	"ALTER TABLE direct_message_edits " +
	"DROP CONSTRAINT direct_message_edits_content_or_envelope, " +
	"ADD CONSTRAINT direct_message_edits_content_or_envelope CHECK (" +
	"(envelope IS NULL AND signature IS NOT NULL AND octet_length(signature) = 64 " +
	"AND char_length(content) <= 4000) OR " +
	"(envelope IS NOT NULL AND signature IS NULL AND content = '' " +
	"AND octet_length(envelope) BETWEEN 1 AND 16384)); " +
	"ALTER TABLE room_key_envelopes DROP CONSTRAINT room_key_envelopes_envelope_size, " +
	"ADD CONSTRAINT room_key_envelopes_envelope_size " +
	"CHECK (octet_length(envelope) BETWEEN 1 AND 12288); " +
	"CREATE TABLE room_key_envelope_wraps (" +
	"envelope_id BIGINT NOT NULL REFERENCES room_key_envelopes(id) ON DELETE CASCADE, " +
	"user_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE, " +
	"wrap BYTEA NOT NULL, " +
	"PRIMARY KEY (envelope_id, user_id), " +
	"CONSTRAINT room_key_envelope_wraps_wrap_size CHECK (octet_length(wrap) = 1144));"

// What migration 22 adds, for DATABASE_SCHEMA_VALIDATION_SQL: the wraps table and the raised
// bounds of the size checks it replaced.
DATABASE_ENVELOPE_V2_CHECKS ::
	"('room_key_envelope_wraps table', to_regclass('room_key_envelope_wraps') IS NOT NULL), " +
	"('room_key_envelope_wraps columns', (SELECT count(*) = 3 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'room_key_envelope_wraps' " +
	"AND is_nullable = 'NO' AND ((column_name IN ('envelope_id', 'user_id') " +
	"AND data_type = 'bigint') OR (column_name = 'wrap' AND data_type = 'bytea')))), " +
	"('room_key_envelope_wraps primary key', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('room_key_envelope_wraps') AND contype = 'p')), " +
	"('room_key_envelope_wraps wrap size', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('room_key_envelope_wraps') AND contype = 'c' " +
	"AND conname = 'room_key_envelope_wraps_wrap_size' " +
	"AND pg_get_constraintdef(oid) LIKE '%1144%')), " +
	"('envelope v2 size checks', (SELECT count(*) = 4 FROM pg_constraint " +
	"WHERE contype = 'c' AND ((conrelid = to_regclass('direct_messages') " +
	"AND conname IN ('direct_messages_envelope_size', 'direct_messages_content_or_envelope') " +
	"AND pg_get_constraintdef(oid) LIKE '%16384%') " +
	"OR (conrelid = to_regclass('direct_message_edits') " +
	"AND conname = 'direct_message_edits_content_or_envelope' " +
	"AND pg_get_constraintdef(oid) LIKE '%16384%') " +
	"OR (conrelid = to_regclass('room_key_envelopes') " +
	"AND conname = 'room_key_envelopes_envelope_size' " +
	"AND pg_get_constraintdef(oid) LIKE '%12288%'))))"

// Migration 23 (role changes made in the database, #75; the IDs of removed edits, #155).
//
// Change notifications (#75, the mechanism of migration 18; database_notifications.odin):
//
// - haychat_notify_row_change(): a trigger function for any row change. It sends NOTIFY on the
//   channel named by its first argument with the value of the column named by its second, of
//   the row as it was (UPDATE, DELETE) and as it is now (INSERT, UPDATE). PostgreSQL folds the
//   identical notifications of one transaction.
// - users_account_notify: 'haychat_accounts' with the account's ID when its nickname, name lock
//   or ban changes. A changed ban_reason alone tells nobody anything, so it does not notify.
// - user_server_roles_notify: 'haychat_accounts' with the account's ID when a role is given to
//   it or taken away, also by the cascade of a deleted role.
// - server_roles_notify: 'haychat_roles' with the role's ID when a role is made, changed or
//   deleted.
//
// Removed edits (#155): a deleted message's edits are deleted with it, but the client message
// IDs and chain indexes they used stay refused. They are kept in tables of their own rather
// than as wiped rows in the edit tables, so no edit history, edit count or 100-edit cap can
// ever count one, and nothing of the edit's content, time or order is kept.
//
// - chat_message_removed_edits: one row per removed room edit, with the sealed edit's chain
//   position. direct_message_removed_edits: the same for direct messages, which have no
//   chains. Both cascade with the message (a deleted room keeps nothing) and the sender.
//
// Edits of messages deleted before this migration are gone, so their IDs cannot be reserved.
//
// No row changes. Never edit it; append a migration instead.
DATABASE_MIGRATION_23_DATABASE_CHANGES_SQL ::
	"CREATE FUNCTION haychat_notify_row_change() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN " +
	"IF TG_OP <> 'INSERT' THEN " +
	"PERFORM pg_notify(TG_ARGV[0], to_jsonb(OLD) ->> TG_ARGV[1]); END IF; " +
	"IF TG_OP <> 'DELETE' THEN " +
	"PERFORM pg_notify(TG_ARGV[0], to_jsonb(NEW) ->> TG_ARGV[1]); END IF; " +
	"RETURN NULL; END $$; " +
	"CREATE TRIGGER users_account_notify " +
	"AFTER UPDATE OF nickname, nickname_locked, banned_at ON users " +
	"FOR EACH ROW WHEN (OLD.nickname IS DISTINCT FROM NEW.nickname " +
	"OR OLD.nickname_locked IS DISTINCT FROM NEW.nickname_locked " +
	"OR (OLD.banned_at IS NULL) IS DISTINCT FROM (NEW.banned_at IS NULL)) " +
	"EXECUTE FUNCTION haychat_notify_row_id('haychat_accounts'); " +
	"CREATE TRIGGER user_server_roles_notify " +
	"AFTER INSERT OR UPDATE OR DELETE ON user_server_roles " +
	"FOR EACH ROW EXECUTE FUNCTION haychat_notify_row_change('haychat_accounts', 'user_id'); " +
	"CREATE TRIGGER server_roles_notify AFTER INSERT OR UPDATE OR DELETE ON server_roles " +
	"FOR EACH ROW EXECUTE FUNCTION haychat_notify_row_change('haychat_roles', 'id'); " +
	"CREATE TABLE chat_message_removed_edits (" +
	"message_id BIGINT NOT NULL REFERENCES chat_messages(id) ON DELETE CASCADE, " +
	"sender_user_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE, " +
	"client_message_id BYTEA NOT NULL, " +
	"chain_id BYTEA NULL, " +
	"chain_index INTEGER NULL, " +
	"PRIMARY KEY (sender_user_id, client_message_id), " +
	"CONSTRAINT chat_message_removed_edits_client_message_id_size " +
	"CHECK (octet_length(client_message_id) = 16), " +
	"CONSTRAINT chat_message_removed_edits_chain_position CHECK (" +
	"(chain_id IS NULL AND chain_index IS NULL) OR " +
	"(chain_id IS NOT NULL AND chain_index IS NOT NULL AND octet_length(chain_id) = 16))); " +
	"CREATE INDEX chat_message_removed_edits_by_message_id " +
	"ON chat_message_removed_edits (message_id); " +
	"CREATE UNIQUE INDEX chat_message_removed_edits_sender_chain_index " +
	"ON chat_message_removed_edits (sender_user_id, chain_id, chain_index) " +
	"WHERE chain_id IS NOT NULL; " +
	"CREATE TABLE direct_message_removed_edits (" +
	"message_id BIGINT NOT NULL REFERENCES direct_messages(id) ON DELETE CASCADE, " +
	"sender_user_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE, " +
	"client_message_id BYTEA NOT NULL, " +
	"PRIMARY KEY (sender_user_id, client_message_id), " +
	"CONSTRAINT direct_message_removed_edits_client_message_id_size " +
	"CHECK (octet_length(client_message_id) = 16)); " +
	"CREATE INDEX direct_message_removed_edits_by_message_id " +
	"ON direct_message_removed_edits (message_id);"

// What migration 23 adds, for DATABASE_SCHEMA_VALIDATION_SQL.
DATABASE_DATABASE_CHANGES_CHECKS ::
	"('haychat_notify_row_change function', " +
	"to_regprocedure('haychat_notify_row_change()') IS NOT NULL), " +
	"('account and role notify triggers', (SELECT count(*) = 3 FROM pg_trigger " +
	"WHERE NOT tgisinternal AND tgenabled <> 'D' AND " +
	"((tgrelid = to_regclass('users') AND tgname = 'users_account_notify' " +
	"AND tgfoid = to_regprocedure('haychat_notify_row_id()')) " +
	"OR (tgfoid = to_regprocedure('haychat_notify_row_change()') " +
	"AND ((tgrelid = to_regclass('user_server_roles') AND tgname = 'user_server_roles_notify') " +
	"OR (tgrelid = to_regclass('server_roles') AND tgname = 'server_roles_notify')))))), " +
	"('chat_message_removed_edits columns', (SELECT count(*) = 5 " +
	"FROM information_schema.columns WHERE table_schema = current_schema() " +
	"AND table_name = 'chat_message_removed_edits' AND column_name IN ('message_id', " +
	"'sender_user_id', 'client_message_id', 'chain_id', 'chain_index'))), " +
	"('direct_message_removed_edits columns', (SELECT count(*) = 3 " +
	"FROM information_schema.columns WHERE table_schema = current_schema() " +
	"AND table_name = 'direct_message_removed_edits' AND column_name IN ('message_id', " +
	"'sender_user_id', 'client_message_id'))), " +
	"('removed edits primary keys', (SELECT count(*) = 2 FROM pg_constraint " +
	"WHERE contype = 'p' AND conrelid IN (to_regclass('chat_message_removed_edits'), " +
	"to_regclass('direct_message_removed_edits')))), " +
	"('removed edits checks', (SELECT count(*) = 3 FROM pg_constraint WHERE contype = 'c' " +
	"AND conrelid IN (to_regclass('chat_message_removed_edits'), " +
	"to_regclass('direct_message_removed_edits')) AND conname IN " +
	"('chat_message_removed_edits_client_message_id_size', " +
	"'chat_message_removed_edits_chain_position', " +
	"'direct_message_removed_edits_client_message_id_size'))), " +
	"('removed edits cascades', (SELECT count(*) = 4 FROM pg_constraint " +
	"WHERE contype = 'f' AND confdeltype = 'c' AND conrelid IN " +
	"(to_regclass('chat_message_removed_edits'), " +
	"to_regclass('direct_message_removed_edits')))), " +
	"('chat message removed edits message index', " +
	"to_regclass('chat_message_removed_edits_by_message_id') IS NOT NULL), " +
	"('chat message removed edits chain index index', " +
	"to_regclass('chat_message_removed_edits_sender_chain_index') IS NOT NULL), " +
	"('direct message removed edits message index', " +
	"to_regclass('direct_message_removed_edits_by_message_id') IS NOT NULL)"

// Migration 24 (attachment removal kinds, protocol 42, #153, #167).
//
// - attachments.removal_kind SMALLINT NOT NULL DEFAULT 0: why a Removed blob's file is gone
//   (common.AttachmentRemovalKind: 0 unknown, 1 admin, 2 operator, 3 missing from storage, 4 its
//   message was deleted), written by the statement that removes the blob.
//   attachments_removal_kind_check holds the range and allows a kind only on a Removed row.
//
// Backfill of the tombstones there are, only where the cause is certain (else 0, which clients
// show with the neutral text):
//
// - 4 when the row was removed in the transaction that deleted its message: both take that
//   transaction's CURRENT_TIMESTAMP, so removed_at equals the tombstone's deleted_at. A file
//   removed before its message was deleted has an earlier removed_at and keeps its own cause.
// - 3 when its removal log row has no remover and the reason only the server writes (#132).
// - 1 when its removal log row names the remover the attachment names. A message delete by an
//   admin logs that too, but is the first case while the message row exists; a bound blob whose
//   message row is gone (a deleted room) could be either and stays 0.
//
// A log row without a remover and with any other reason stays 0: deploy/sql/remove-attachment.sql
// leaves one, but so does an admin's removal once that admin's account is deleted (ON DELETE SET
// NULL). Uploads that were cancelled or did not match have no log row and stay 0 as well. Never
// edit it; append a migration instead.
DATABASE_MIGRATION_24_REMOVAL_KINDS_SQL ::
	"ALTER TABLE attachments ADD COLUMN removal_kind SMALLINT NOT NULL DEFAULT 0, " +
	"ADD CONSTRAINT attachments_removal_kind_check " +
	"CHECK (removal_kind BETWEEN 0 AND 4 AND (removal_kind = 0 OR state = 3)); " +
	"UPDATE attachments a SET removal_kind = CASE " +
	"WHEN EXISTS (SELECT 1 FROM chat_messages m WHERE m.id = a.chat_message_id " +
	"AND m.deleted_at = a.removed_at) OR EXISTS (SELECT 1 FROM direct_messages m " +
	"WHERE m.id = a.direct_message_id AND m.deleted_at = a.removed_at) THEN 4 " +
	"WHEN a.removed_by_user_id IS NULL AND EXISTS (SELECT 1 FROM attachment_removals r " +
	"WHERE r.blob_id = a.blob_id AND r.removed_at = a.removed_at " +
	"AND r.removed_by_user_id IS NULL AND r.reason = 'File missing from storage') THEN 3 " +
	"WHEN (a.bound_at IS NULL OR a.chat_message_id IS NOT NULL " +
	"OR a.direct_message_id IS NOT NULL) AND EXISTS (SELECT 1 FROM attachment_removals r " +
	"WHERE r.blob_id = a.blob_id AND r.removed_at = a.removed_at " +
	"AND r.removed_by_user_id = a.removed_by_user_id) THEN 1 " +
	"ELSE 0 END WHERE a.state = 3;"

// What migration 24 adds, for DATABASE_SCHEMA_VALIDATION_SQL.
DATABASE_REMOVAL_KINDS_CHECKS ::
	"('attachments removal_kind', EXISTS (SELECT 1 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'attachments' " +
	"AND column_name = 'removal_kind' AND data_type = 'smallint' AND is_nullable = 'NO' " +
	"AND column_default LIKE '%0%')), " +
	"('attachments removal_kind check', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('attachments') AND contype = 'c' " +
	"AND conname = 'attachments_removal_kind_check'))"

// Migration 25 (role hierarchy, protocol 47, #113).
//
// server_roles.position becomes the role's rank: the smaller, the higher.
//
// - The roles are numbered again in the order they were shown in (position, then ID): admin 0,
//   the others 1, 2, 3, ... server_roles_position_unique keeps two roles from sharing a rank,
//   and server_roles_position_admin keeps 0, and only 0, for admin, and the others within a
//   billion.
// - A role inserted without a position goes below every other
//   (haychat_next_role_position), so SQL that names no position still works.
// - ManageRoles, KickMembers, BanMembers and RenameMembers (bits 4, 6, 7 and 8, 464) were
//   reserved for admin until now and meant nothing in another role. A mask written in SQL may
//   have them all the same, so they are cleared: the upgrade gives nobody a power, and the
//   order matters only once an admin grants one of them.
//
// moderation_log: what was done to accounts and roles, by whom and why
// (common.ModerationLogEntry), written by the statement that makes the change. actor_user_id is
// NULL for a change made in SQL with a helper from deploy/sql. IDs and names are plain values
// without foreign keys, so that nothing deletes or empties an entry, and the log is kept for
// good, like attachment_removals.
//
// Never edit it; append a migration instead.
DATABASE_MIGRATION_25_ROLE_HIERARCHY_SQL ::
	"UPDATE server_roles r SET position = o.place, " +
	"permissions = CASE WHEN r.builtin THEN r.permissions " +
	"ELSE r.permissions & ~(464::bigint) END FROM (SELECT id, CASE WHEN builtin THEN 0 " +
	"ELSE row_number() OVER (PARTITION BY builtin ORDER BY position, id) END AS place " +
	"FROM server_roles) o WHERE o.id = r.id; " +
	"CREATE FUNCTION haychat_next_role_position() RETURNS INTEGER LANGUAGE plpgsql VOLATILE " +
	"AS $$ DECLARE lowest INTEGER; BEGIN " +
	"SELECT COALESCE(max(position), 0) INTO lowest FROM server_roles; " +
	"IF lowest >= 1000000000 THEN RAISE EXCEPTION 'There is no place below the lowest role, " +
	"whose position was written in SQL: give it a smaller one'; END IF; " +
	"RETURN lowest + 1; END $$; " +
	"ALTER TABLE server_roles ALTER COLUMN position SET DEFAULT haychat_next_role_position(), " +
	"ADD CONSTRAINT server_roles_position_unique UNIQUE (position), " +
	"ADD CONSTRAINT server_roles_position_admin " +
	"CHECK (builtin = (position = 0) AND position <= 1000000000); " +
	"CREATE TABLE moderation_log (" +
	"id BIGSERIAL PRIMARY KEY, " +
	"created_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP, " +
	"action SMALLINT NOT NULL, " +
	"actor_user_id BIGINT NULL, " +
	"actor_name TEXT NOT NULL DEFAULT '', " +
	"target_user_id BIGINT NULL, " +
	"target_name TEXT NOT NULL DEFAULT '', " +
	"role_id BIGINT NULL, " +
	"role_name TEXT NOT NULL DEFAULT '', " +
	"new_name TEXT NOT NULL DEFAULT '', " +
	"name_locked BOOLEAN NOT NULL DEFAULT false, " +
	"reason TEXT NOT NULL DEFAULT '', " +
	"permissions_before BIGINT NOT NULL DEFAULT 0, " +
	"permissions_after BIGINT NOT NULL DEFAULT 0, " +
	"roles_added TEXT NOT NULL DEFAULT '', " +
	"roles_removed TEXT NOT NULL DEFAULT '', " +
	"place_before INTEGER NOT NULL DEFAULT 0, " +
	"place_after INTEGER NOT NULL DEFAULT 0, " +
	"rooms_failed TEXT NOT NULL DEFAULT '', " +
	"CONSTRAINT moderation_log_action_check CHECK (action > 0), " +
	"CONSTRAINT moderation_log_subject_check " +
	"CHECK (target_user_id IS NOT NULL OR role_id IS NOT NULL)); " +
	"CREATE INDEX moderation_log_by_target ON moderation_log (target_user_id, id);"

// What migration 25 adds, for DATABASE_SCHEMA_VALIDATION_SQL.
DATABASE_ROLE_HIERARCHY_CHECKS ::
	"('server roles position unique', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('server_roles') AND contype = 'u' " +
	"AND conname = 'server_roles_position_unique')), " +
	"('server roles position admin', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('server_roles') AND contype = 'c' " +
	"AND conname = 'server_roles_position_admin')), " +
	"('server roles position default', EXISTS (SELECT 1 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'server_roles' " +
	"AND column_name = 'position' AND column_default LIKE '%haychat_next_role_position()%')), " +
	"('moderation_log columns', (SELECT count(*) = 19 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'moderation_log' " +
	"AND column_name IN ('id', 'created_at', 'action', 'actor_user_id', 'actor_name', " +
	"'target_user_id', 'target_name', 'role_id', 'role_name', 'new_name', 'name_locked', " +
	"'reason', 'permissions_before', 'permissions_after', 'roles_added', 'roles_removed', " +
	"'place_before', 'place_after', 'rooms_failed'))), " +
	"('moderation_log primary key', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('moderation_log') AND contype = 'p')), " +
	"('moderation_log checks', (SELECT count(*) = 2 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('moderation_log') AND contype = 'c' " +
	"AND conname IN ('moderation_log_action_check', 'moderation_log_subject_check'))), " +
	"('moderation_log target index', to_regclass('moderation_log_by_target') IS NOT NULL)"

// Migration 26 (message reports, protocol 48, #267).
//
// - message_reports: one row per report. It is a copy of the evidence, not a link to it: the
//   signed bytes of one version of a message (content and signature, or sealed with the message
//   key that opens it) outlive the message, which its sender may delete any time. A message key
//   lies here in the clear: whoever reads this table can read the messages reported in it, and
//   nothing else (docs/protocol.md, Message reports).
//
//   room_id and recipient_user_id (a direct message's; exactly one is set) are part of what the
//   sender signed, so they are plain numbers that a deleted room or account does not turn NULL.
//   The message links do: they only say whether the message still exists. message_at is the
//   message's time, for the From join cut of the handlers, version_at the reported version's.
//
//   A report goes with the account it is about (ON DELETE CASCADE): nobody is left to act on. The
//   reporter's and the closer's accounts leave it, without their names.
// - message_reports_one_open: one open report per reporter and version. A client message ID is
//   unique per sender among room messages and among direct messages, not across both.
// - message_report_files: the files of a reported original, as the message listed them. A blob's
//   bytes stay where they are; the download check (DATABASE_ATTACHMENT_DOWNLOAD_CHECK_SQL) lets
//   the report's handlers have them while they exist.
//
// Closed reports are deleted after 90 days (DATABASE_MESSAGE_REPORTS_SWEEP_SQL). Never edit it;
// append a migration instead.
DATABASE_MIGRATION_26_MESSAGE_REPORTS_SQL ::
	"CREATE TABLE message_reports (" +
	"id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY, " +
	"room_id BIGINT NULL, " +
	"sender_user_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE, " +
	"recipient_user_id BIGINT NULL, " +
	"chat_message_id BIGINT NULL REFERENCES chat_messages(id) ON DELETE SET NULL, " +
	"direct_message_id BIGINT NULL REFERENCES direct_messages(id) ON DELETE SET NULL, " +
	"original_client_message_id BYTEA NOT NULL, " +
	"client_message_id BYTEA NOT NULL, " +
	"message_at TIMESTAMPTZ NOT NULL, " +
	"version_at TIMESTAMPTZ NOT NULL, " +
	"content TEXT NOT NULL, " +
	"signature BYTEA NULL, " +
	"sealed BYTEA NULL, " +
	"message_key BYTEA NULL, " +
	"recipient_identity_key BYTEA NULL, " +
	"reporter_user_id BIGINT NULL REFERENCES users(id) ON DELETE SET NULL, " +
	"reason TEXT NOT NULL, " +
	"reported_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP, " +
	"closed_at TIMESTAMPTZ NULL, " +
	"closed_by_user_id BIGINT NULL REFERENCES users(id) ON DELETE SET NULL, " +
	"note TEXT NOT NULL DEFAULT '', " +
	"CONSTRAINT message_reports_one_conversation " +
	"CHECK ((room_id IS NULL) <> (recipient_user_id IS NULL)), " +
	"CONSTRAINT message_reports_one_message " +
	"CHECK (chat_message_id IS NULL OR direct_message_id IS NULL), " +
	"CONSTRAINT message_reports_client_message_id_size " +
	"CHECK (octet_length(original_client_message_id) = 16 " +
	"AND octet_length(client_message_id) = 16), " +
	"CONSTRAINT message_reports_evidence CHECK (" +
	"(sealed IS NULL AND message_key IS NULL AND signature IS NOT NULL " +
	"AND octet_length(signature) = 64 AND octet_length(content) <= 4000) OR " +
	"(sealed IS NOT NULL AND octet_length(sealed) BETWEEN 1 AND 12288 AND content = '' " +
	"AND signature IS NULL AND message_key IS NOT NULL AND octet_length(message_key) = 32)), " +
	"CONSTRAINT message_reports_text_size " +
	"CHECK (octet_length(reason) <= 500 AND octet_length(note) <= 500), " +
	"CONSTRAINT message_reports_closed " +
	"CHECK (closed_at IS NOT NULL OR (closed_by_user_id IS NULL AND note = ''))); " +
	"CREATE UNIQUE INDEX message_reports_one_open ON message_reports " +
	"(reporter_user_id, sender_user_id, (room_id IS NULL), client_message_id) " +
	"WHERE closed_at IS NULL; " +
	"CREATE INDEX message_reports_by_reporter ON message_reports " +
	"(reporter_user_id, reported_at); " +
	"CREATE INDEX message_reports_by_sender ON message_reports (sender_user_id); " +
	"CREATE INDEX message_reports_by_chat_message ON message_reports (chat_message_id) " +
	"WHERE chat_message_id IS NOT NULL; " +
	"CREATE INDEX message_reports_by_direct_message ON message_reports (direct_message_id) " +
	"WHERE direct_message_id IS NOT NULL; " +
	"CREATE TABLE message_report_files (" +
	"report_id BIGINT NOT NULL REFERENCES message_reports(id) ON DELETE CASCADE, " +
	"position SMALLINT NOT NULL, " +
	"blob_id BYTEA NOT NULL, " +
	"size BIGINT NOT NULL, " +
	"sha256 BYTEA NULL, " +
	"name TEXT NULL, " +
	"media_type TEXT NULL, " +
	"PRIMARY KEY (report_id, position), " +
	"CONSTRAINT message_report_files_blob_id_size CHECK (octet_length(blob_id) = 16)); " +
	"CREATE INDEX message_report_files_by_blob ON message_report_files (blob_id);"

// What migration 26 adds, for DATABASE_SCHEMA_VALIDATION_SQL.
DATABASE_MESSAGE_REPORTS_CHECKS ::
	"('message_reports columns', (SELECT count(*) = 21 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'message_reports' " +
	"AND column_name IN ('id', 'room_id', 'sender_user_id', 'recipient_user_id', " +
	"'chat_message_id', 'direct_message_id', 'original_client_message_id', " +
	"'client_message_id', 'message_at', 'version_at', 'content', 'signature', 'sealed', " +
	"'message_key', 'recipient_identity_key', 'reporter_user_id', 'reason', 'reported_at', " +
	"'closed_at', 'closed_by_user_id', 'note'))), " +
	"('message_reports checks', (SELECT count(*) = 6 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('message_reports') AND contype = 'c' AND conname IN " +
	"('message_reports_one_conversation', 'message_reports_one_message', " +
	"'message_reports_client_message_id_size', 'message_reports_evidence', " +
	"'message_reports_text_size', 'message_reports_closed'))), " +
	"('message_reports sender cascades', (SELECT count(*) = 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('message_reports') AND contype = 'f' " +
	"AND confdeltype = 'c')), " +
	"('message_reports links set null', (SELECT count(*) = 4 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('message_reports') AND contype = 'f' " +
	"AND confdeltype = 'n')), " +
	"('message_reports one open index', EXISTS (SELECT 1 FROM pg_index " +
	"WHERE indexrelid = to_regclass('message_reports_one_open') AND indisunique)), " +
	"('message_reports indexes', to_regclass('message_reports_by_reporter') IS NOT NULL " +
	"AND to_regclass('message_reports_by_sender') IS NOT NULL " +
	"AND to_regclass('message_reports_by_chat_message') IS NOT NULL " +
	"AND to_regclass('message_reports_by_direct_message') IS NOT NULL), " +
	"('message_report_files columns', (SELECT count(*) = 7 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'message_report_files' " +
	"AND column_name IN ('report_id', 'position', 'blob_id', 'size', 'sha256', 'name', " +
	"'media_type'))), " +
	"('message_report_files cascades', (SELECT count(*) = 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('message_report_files') AND contype = 'f' " +
	"AND confdeltype = 'c')), " +
	"('message_report_files blob index', " +
	"to_regclass('message_report_files_by_blob') IS NOT NULL)"

// Migration 27 (named encryption keys and envelope version 3, protocol 49, #85, forward secrecy
// design 7.1).
//
// - user_encryption_keys.key_id: the name of the stored key (common.encryptionKeyID), computed by
//   the database, so nothing has to keep it up to date. NULL for a version 1 bundle, which has no
//   ML-KEM key and to which nothing can be sealed.
// - room_key_envelopes.wrap_hashes: a version 3 envelope's leaf hashes, 32 bytes per wrap, from
//   which a fetch computes a wrap's path to the root in the core. NULL for older envelopes.
// - room_key_envelope_wraps.position (where the wrap is in the envelope) and key_id (the key the
//   wrap names, computed from its bytes 8..16): NULL for a version 2 wrap, which names none. The
//   size check allows version 3's 1152 bytes next to version 2's 1144.
//
// Stored envelopes and wraps stay as they are. Never edit it; append a migration instead.
DATABASE_MIGRATION_27_NAMED_KEYS_SQL ::
	"ALTER TABLE user_encryption_keys ADD COLUMN key_id BYTEA GENERATED ALWAYS AS (substring(" +
	"sha256('haychat-e2ee-key-id-v1'::bytea || encryption_public_key || sha256(kem_public_key)) " +
	"FROM 1 FOR 8)) STORED; " +
	"ALTER TABLE room_key_envelopes ADD COLUMN wrap_hashes BYTEA, " +
	"ADD CONSTRAINT room_key_envelopes_wrap_hashes_size " +
	"CHECK (octet_length(wrap_hashes) > 0 AND octet_length(wrap_hashes) % 32 = 0); " +
	"ALTER TABLE room_key_envelope_wraps ADD COLUMN position SMALLINT, " +
	"ADD COLUMN key_id BYTEA GENERATED ALWAYS AS (CASE WHEN octet_length(wrap) = 1152 " +
	"THEN substring(wrap FROM 9 FOR 8) END) STORED, " +
	"DROP CONSTRAINT room_key_envelope_wraps_wrap_size, " +
	"ADD CONSTRAINT room_key_envelope_wraps_wrap_size " +
	"CHECK (octet_length(wrap) IN (1144, 1152)), " +
	"ADD CONSTRAINT room_key_envelope_wraps_position " +
	"CHECK ((position IS NOT NULL) = (octet_length(wrap) = 1152) AND position >= 0);"

// What migration 27 adds, for DATABASE_SCHEMA_VALIDATION_SQL.
DATABASE_NAMED_KEYS_CHECKS ::
	"('named key columns', (SELECT count(*) = 2 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND column_name = 'key_id' " +
	"AND data_type = 'bytea' AND is_generated = 'ALWAYS' " +
	"AND table_name IN ('user_encryption_keys', 'room_key_envelope_wraps'))), " +
	"('envelope v3 columns', (SELECT count(*) = 2 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND is_nullable = 'YES' " +
	"AND ((table_name = 'room_key_envelopes' AND column_name = 'wrap_hashes' " +
	"AND data_type = 'bytea') OR (table_name = 'room_key_envelope_wraps' " +
	"AND column_name = 'position' AND data_type = 'smallint')))), " +
	"('envelope v3 checks', (SELECT count(*) = 3 FROM pg_constraint WHERE contype = 'c' " +
	"AND ((conrelid = to_regclass('room_key_envelopes') " +
	"AND conname = 'room_key_envelopes_wrap_hashes_size') " +
	"OR (conrelid = to_regclass('room_key_envelope_wraps') " +
	"AND conname IN ('room_key_envelope_wraps_wrap_size', 'room_key_envelope_wraps_position') " +
	"AND pg_get_constraintdef(oid) LIKE '%1152%'))))"

// Migration 28, several devices per account (#86, protocol 50,
// docs/plan/2026-12-24-multi-device.md, section 6.3):
//
// - user_devices: the merged result of an account's device lists (common/device_list.odin), for
//   the server's own statements. added_at 0 is the first device of an account without a list, its
//   account key; removed_at 0 is an active device. Both are a list's u64 values, which BIGINT
//   could not hold. device_tag is the key's (common.deviceTag); two devices of an account can have
//   one tag, of which only the first counts, so it is not unique. sign_in_given is the last
//   sign-in number the server gave the device and sign_in_confirmed the last one it confirmed
//   (common.SignInDevice). last_seen_on is a day without a time: the user's own device list shows
//   it, and more would be a log of who uses which computer when.
// - user_device_lists: the signed lists themselves, the truth. newest marks those that no other
//   one contains.
// - A trigger gives every new account its first device, and every keyless one that gets a key. A
//   key of another size than 32 bytes, with which nobody can sign in, counts as none. An account
//   whose key is changed in SQL starts again with that key and no lists; its key bundle stays, as
//   before, for the clients to refuse.
// - user_encryption_keys: one bundle per device in place of one per account. bundle_version is
//   common.KEY_BUNDLE_VERSION_ACCOUNT (2, from before) or _DEVICE (3), and device_lists the names
//   the signature covers (16 bytes each). No two devices of an account have the same key. A bundle
//   of an account without a key, which nobody can check, goes.
DATABASE_MIGRATION_28_DEVICES_SQL ::
	"CREATE TABLE user_devices (" +
	"id BIGINT GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY, " +
	"user_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE, " +
	"device_key BYTEA NOT NULL, " +
	"device_tag BYTEA NOT NULL, " +
	"added_at NUMERIC(20, 0) NOT NULL DEFAULT 0, " +
	"removed_at NUMERIC(20, 0) NOT NULL DEFAULT 0, " +
	"last_seen_on DATE NULL, " +
	"sign_in_given BIGINT NOT NULL DEFAULT 0, " +
	"sign_in_confirmed BIGINT NOT NULL DEFAULT 0, " +
	"CONSTRAINT user_devices_key UNIQUE (user_id, device_key), " +
	"CONSTRAINT user_devices_key_size CHECK (octet_length(device_key) = 32), " +
	"CONSTRAINT user_devices_tag " +
	"CHECK (device_tag = substring(sha256(device_key) FROM 1 FOR 8)), " +
	"CONSTRAINT user_devices_times CHECK (added_at >= 0 AND removed_at >= 0), " +
	"CONSTRAINT user_devices_sign_in CHECK (sign_in_given >= 0 AND sign_in_confirmed >= 0)); " +
	"CREATE TABLE user_device_lists (" +
	"user_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE, " +
	"list_hash BYTEA NOT NULL, " +
	"list BYTEA NOT NULL, " +
	"newest BOOLEAN NOT NULL, " +
	"stored_at TIMESTAMPTZ NOT NULL DEFAULT now(), " +
	"PRIMARY KEY (user_id, list_hash), " +
	"CONSTRAINT user_device_lists_hash_size CHECK (octet_length(list_hash) = 32), " +
	"CONSTRAINT user_device_lists_size CHECK (octet_length(list) BETWEEN 155 AND 3179)); " +
	"INSERT INTO user_devices (user_id, device_key, device_tag) " +
	"SELECT id, public_key, substring(sha256(public_key) FROM 1 FOR 8) FROM users " +
	"WHERE octet_length(public_key) = 32 ORDER BY id; " +
	"CREATE FUNCTION haychat_first_device() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN " +
	"IF TG_OP = 'UPDATE' THEN " +
	"IF NEW.public_key IS NOT DISTINCT FROM OLD.public_key THEN RETURN NULL; END IF; " +
	"DELETE FROM user_device_lists WHERE user_id = NEW.id; " +
	"DELETE FROM user_devices WHERE user_id = NEW.id " +
	"AND (octet_length(NEW.public_key) IS DISTINCT FROM 32 " +
	"OR device_key <> OLD.public_key); " +
	"UPDATE user_devices SET device_key = NEW.public_key, " +
	"device_tag = substring(sha256(NEW.public_key) FROM 1 FOR 8), added_at = 0, removed_at = 0, " +
	"last_seen_on = NULL, sign_in_given = 0, sign_in_confirmed = 0 WHERE user_id = NEW.id; " +
	"IF FOUND THEN RETURN NULL; END IF; END IF; " +
	"IF octet_length(NEW.public_key) = 32 THEN " +
	"INSERT INTO user_devices (user_id, device_key, device_tag) " +
	"VALUES (NEW.id, NEW.public_key, substring(sha256(NEW.public_key) FROM 1 FOR 8)); END IF; " +
	"RETURN NULL; END $$; " +
	"CREATE TRIGGER users_first_device AFTER INSERT OR UPDATE OF public_key ON users " +
	"FOR EACH ROW EXECUTE FUNCTION haychat_first_device(); " +
	"ALTER TABLE user_encryption_keys " +
	"ADD COLUMN device_id BIGINT NULL REFERENCES user_devices(id) ON DELETE CASCADE, " +
	"ADD COLUMN bundle_version SMALLINT NOT NULL DEFAULT 2, " +
	"ADD COLUMN device_lists BYTEA NOT NULL DEFAULT ''::bytea, " +
	"ADD CONSTRAINT user_encryption_keys_bundle_version CHECK (bundle_version IN (2, 3)), " +
	"ADD CONSTRAINT user_encryption_keys_device_lists CHECK (" +
	"octet_length(device_lists) <= 64 AND octet_length(device_lists) % 16 = 0); " +
	"UPDATE user_encryption_keys k SET device_id = d.id FROM user_devices d " +
	"WHERE d.user_id = k.user_id; " +
	"DELETE FROM user_encryption_keys WHERE device_id IS NULL; " +
	"ALTER TABLE user_encryption_keys ALTER COLUMN device_id SET NOT NULL, " +
	"DROP CONSTRAINT user_encryption_keys_pkey, " +
	"ADD PRIMARY KEY (device_id); " +
	"CREATE UNIQUE INDEX user_encryption_keys_by_key " +
	"ON user_encryption_keys (user_id, encryption_public_key);"

DATABASE_DEVICES_CHECKS ::
	"('user_devices columns', (SELECT count(*) = 9 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'user_devices' " +
	"AND column_name IN ('id', 'user_id', 'device_key', 'device_tag', 'added_at', 'removed_at', " +
	"'last_seen_on', 'sign_in_given', 'sign_in_confirmed'))), " +
	"('user devices constraints', (SELECT count(*) = 5 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('user_devices') AND conname IN ('user_devices_key', " +
	"'user_devices_key_size', 'user_devices_tag', 'user_devices_times', " +
	"'user_devices_sign_in'))), " +
	"('user_device_lists columns', (SELECT count(*) = 5 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'user_device_lists' " +
	"AND column_name IN ('user_id', 'list_hash', 'list', 'newest', 'stored_at'))), " +
	"('user device lists constraints', (SELECT count(*) = 3 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('user_device_lists') AND (contype = 'p' OR conname IN " +
	"('user_device_lists_hash_size', 'user_device_lists_size')))), " +
	"('user devices cascades', (SELECT count(*) = 3 FROM pg_constraint " +
	"WHERE contype = 'f' AND confdeltype = 'c' AND ((conrelid IN (to_regclass('user_devices'), " +
	"to_regclass('user_device_lists')) AND confrelid = to_regclass('users')) " +
	"OR (conrelid = to_regclass('user_encryption_keys') " +
	"AND confrelid = to_regclass('user_devices'))))), " +
	"('first device trigger', EXISTS (SELECT 1 FROM pg_trigger " +
	"WHERE tgrelid = to_regclass('users') AND tgname = 'users_first_device' " +
	"AND tgenabled <> 'D' AND tgfoid = to_regprocedure('haychat_first_device()'))), " +
	"('user encryption keys device columns', (SELECT count(*) = 3 " +
	"FROM information_schema.columns WHERE table_schema = current_schema() " +
	"AND table_name = 'user_encryption_keys' AND is_nullable = 'NO' " +
	"AND column_name IN ('device_id', 'bundle_version', 'device_lists'))), " +
	"('user encryption keys device checks', (SELECT count(*) = 2 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('user_encryption_keys') AND contype = 'c' " +
	"AND conname IN ('user_encryption_keys_bundle_version', " +
	"'user_encryption_keys_device_lists'))), " +
	"('user encryption keys key index', " +
	"to_regclass('user_encryption_keys_by_key') IS NOT NULL)"

// Migration 29 (the moderation log by person, protocol 51, #303): the index for what one account
// did, next to moderation_log_by_target for what was done to one.
//
// And the indexes that the removal log lacked: its two message columns are ON DELETE SET NULL, so
// deleting a room read the whole log once for every message. Every other column that references a
// message has its index (testMessageReferencesAreIndexedAgainstPostgreSQL). Most rows name no
// message of one kind, and a delete never looks for those. Never edit it; append a migration
// instead.
DATABASE_MIGRATION_29_MODERATION_BY_ACTOR_SQL ::
	"CREATE INDEX moderation_log_by_actor ON moderation_log (actor_user_id, id); " +
	"CREATE INDEX attachment_removals_by_chat_message ON attachment_removals " +
	"(chat_message_id) WHERE chat_message_id IS NOT NULL; " +
	"CREATE INDEX attachment_removals_by_direct_message ON attachment_removals " +
	"(direct_message_id) WHERE direct_message_id IS NOT NULL;"

// What migration 29 adds, for DATABASE_SCHEMA_VALIDATION_SQL.
DATABASE_MODERATION_BY_ACTOR_CHECKS ::
	"('moderation_log actor index', to_regclass('moderation_log_by_actor') IS NOT NULL), " +
	"('attachment_removals message indexes', " +
	"to_regclass('attachment_removals_by_chat_message') IS NOT NULL " +
	"AND to_regclass('attachment_removals_by_direct_message') IS NOT NULL)"

// Migration 30 (a picture's size, protocol 52, #142): width and height of a plaintext message's
// file, as its sender stated and signed them (v3 labels), 0 and 0 for a file without a size, which
// every file from before has. They are on attachments and, since a report keeps its own copy of
// what the reported signature covers, on message_report_files. An encrypted file's size is inside
// the seal, so its row can hold none. Never edit it; append a migration instead.
DATABASE_MIGRATION_30_PICTURE_SIZE_SQL ::
	"ALTER TABLE attachments ADD COLUMN width INTEGER NOT NULL DEFAULT 0, " +
	"ADD COLUMN height INTEGER NOT NULL DEFAULT 0, " +
	"ADD CONSTRAINT attachments_picture_size CHECK ((width = 0 AND height = 0) " +
	"OR (NOT encrypted AND width BETWEEN 1 AND 65535 AND height BETWEEN 1 AND 65535)); " +
	"ALTER TABLE message_report_files ADD COLUMN width INTEGER NOT NULL DEFAULT 0, " +
	"ADD COLUMN height INTEGER NOT NULL DEFAULT 0, " +
	"ADD CONSTRAINT message_report_files_picture_size CHECK ((width = 0 AND height = 0) " +
	"OR (width BETWEEN 1 AND 65535 AND height BETWEEN 1 AND 65535));"

// What migration 30 adds, for DATABASE_SCHEMA_VALIDATION_SQL.
DATABASE_PICTURE_SIZE_CHECKS ::
	"('picture size columns', (SELECT count(*) = 4 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND column_name IN ('width', 'height') " +
	"AND table_name IN ('attachments', 'message_report_files') AND data_type = 'integer' " +
	"AND is_nullable = 'NO' AND column_default = '0')), " +
	"('picture size checks', (SELECT count(*) = 2 FROM pg_constraint WHERE contype = 'c' " +
	"AND ((conrelid = to_regclass('attachments') AND conname = 'attachments_picture_size') " +
	"OR (conrelid = to_regclass('message_report_files') " +
	"AND conname = 'message_report_files_picture_size'))))"

// The advisory lock that orders change numbers (migration 31), and the same number as the
// migration's functions name it: who takes a change number holds it until their transaction
// ends, and who asks for the newest number waits for them. Never change it: the functions that a
// database already has use it.
DATABASE_MESSAGE_CHANGE_LOCK_KEY :: i64(0x4861_7943_6861_7403)
DATABASE_MESSAGE_CHANGE_LOCK_KEY_SQL :: "5215583173892731907"

// Migration 31, change numbers and sync marks (#85, protocol 53,
// docs/plan/2026-12-24-forward-secrecy.md, section 6):
//
// - Every message and every edit has a change_id from one sequence, and a message that is deleted
//   gets a new one, so "what changed since I was here" is one number. A trigger gives the new one,
//   so an operator's UPDATE does too. haychat_next_message_change() takes an advisory lock for the
//   rest of the transaction before it takes the number: numbers become visible in their order,
//   and nobody can see 12 while 11 is still to come. haychat_newest_message_change() waits for
//   that lock and says up to which number everything can be seen by a statement that starts after
//   it. The server asks for it in a statement of its own, before the one that reads.
// - The rows from before are numbered by their time over all four tables, but within a table never
//   against the order of their IDs, also when the clock went back once, and an edit never before
//   its message. This writes every message once: deploy/README.md (Upgrading) says how long to
//   expect.
// - chat_message_edits.room_id and direct_message_edits.recipient_user_id repeat their message's
//   (which never changes and takes the edit with it), for the indexes. The indexes of direct
//   messages hold only what a sync hands out: encrypted messages, their edits, and tombstones.
// - room_members.joined_change_id is a number below everything that a member of an encrypted From
//   join room may see, so that nobody has to read the older messages to find out that there is
//   nothing newer; 0 in every other room. A trigger sets it, planned anew each time: a plan that
//   does not know joined_at reads the whole room. joined_at stays the rule itself.
// - room_sync_marks and direct_sync_marks: "everything up to change_id that this device will ever
//   read is on its disk". They belong to a device and go with it, and with its key when an account
//   gets a new one. envelope_id is for room keys (F3). Nothing reads them yet (F5).
// - server_settings.history_id: 16 random bytes that name this database's history. After a
//   restore from a backup the operator makes a new one (deploy/sql/new-history-id.sql), because
//   the numbers after the backup are given a second time.
//
// Never edit it; append a migration instead.
DATABASE_MIGRATION_31_MESSAGE_SYNC_SQL ::
	DATABASE_MIGRATION_31_CHANGE_NUMBERS_SQL + DATABASE_MIGRATION_31_SYNC_MARKS_SQL

// Migration 31's first part: the numbers. In two because the compiler takes no longer sum.
DATABASE_MIGRATION_31_CHANGE_NUMBERS_SQL ::
	"CREATE SEQUENCE message_changes AS BIGINT; " +
	"CREATE FUNCTION haychat_next_message_change() RETURNS BIGINT LANGUAGE plpgsql AS $$ BEGIN " +
	"PERFORM pg_advisory_xact_lock(" + DATABASE_MESSAGE_CHANGE_LOCK_KEY_SQL + "); " +
	"RETURN nextval('message_changes'); END $$; " +
	"CREATE FUNCTION haychat_newest_message_change() RETURNS BIGINT LANGUAGE plpgsql AS $$ " +
	"BEGIN PERFORM pg_advisory_xact_lock_shared(" + DATABASE_MESSAGE_CHANGE_LOCK_KEY_SQL + "); " +
	"RETURN (SELECT CASE WHEN is_called THEN last_value ELSE 0 END FROM message_changes); " +
	"END $$; " +
	"ALTER TABLE chat_messages ADD COLUMN change_id BIGINT NULL; " +
	"ALTER TABLE chat_message_edits ADD COLUMN change_id BIGINT NULL, " +
	"ADD COLUMN room_id BIGINT NULL; " +
	"ALTER TABLE direct_messages ADD COLUMN change_id BIGINT NULL; " +
	"ALTER TABLE direct_message_edits ADD COLUMN change_id BIGINT NULL, " +
	"ADD COLUMN recipient_user_id BIGINT NULL; " +
	"WITH chats AS (SELECT id, room_id, max(created_at) OVER (ORDER BY id) AS at " +
	"FROM chat_messages), " +
	"directs AS (SELECT id, recipient_user_id, max(created_at) OVER (ORDER BY id) AS at " +
	"FROM direct_messages), " +
	"items AS (SELECT 1 AS kind, id, NULL::bigint AS place, at FROM chats " +
	"UNION ALL SELECT 2, id, NULL, at FROM directs " +
	"UNION ALL SELECT 3, e.id, c.room_id, GREATEST(c.at, max(e.created_at) OVER (ORDER BY e.id)) " +
	"FROM chat_message_edits e JOIN chats c ON c.id = e.message_id " +
	"UNION ALL SELECT 4, e.id, d.recipient_user_id, " +
	"GREATEST(d.at, max(e.created_at) OVER (ORDER BY e.id)) " +
	"FROM direct_message_edits e JOIN directs d ON d.id = e.message_id), " +
	"numbered AS MATERIALIZED (SELECT kind, id, place, " +
	"row_number() OVER (ORDER BY at, kind, id) AS number FROM items), " +
	"chat_numbers AS (UPDATE chat_messages m SET change_id = n.number " +
	"FROM numbered n WHERE n.kind = 1 AND n.id = m.id), " +
	"direct_numbers AS (UPDATE direct_messages m SET change_id = n.number " +
	"FROM numbered n WHERE n.kind = 2 AND n.id = m.id), " +
	"chat_edit_numbers AS (UPDATE chat_message_edits e SET change_id = n.number, " +
	"room_id = n.place FROM numbered n WHERE n.kind = 3 AND n.id = e.id), " +
	"direct_edit_numbers AS (UPDATE direct_message_edits e SET change_id = n.number, " +
	"recipient_user_id = n.place FROM numbered n WHERE n.kind = 4 AND n.id = e.id) " +
	"SELECT setval('message_changes', max(number)) FROM numbered HAVING count(*) > 0; " +
	"ALTER TABLE chat_messages ALTER COLUMN change_id SET NOT NULL, " +
	"ALTER COLUMN change_id SET DEFAULT haychat_next_message_change(); " +
	"ALTER TABLE chat_message_edits ALTER COLUMN change_id SET NOT NULL, " +
	"ALTER COLUMN change_id SET DEFAULT haychat_next_message_change(), " +
	"ALTER COLUMN room_id SET NOT NULL; " +
	"ALTER TABLE direct_messages ALTER COLUMN change_id SET NOT NULL, " +
	"ALTER COLUMN change_id SET DEFAULT haychat_next_message_change(); " +
	"ALTER TABLE direct_message_edits ALTER COLUMN change_id SET NOT NULL, " +
	"ALTER COLUMN change_id SET DEFAULT haychat_next_message_change(), " +
	"ALTER COLUMN recipient_user_id SET NOT NULL; " +
	"CREATE INDEX chat_messages_by_room_id_and_change ON chat_messages (room_id, change_id); " +
	"CREATE INDEX chat_message_edits_by_room_id_and_change " +
	"ON chat_message_edits (room_id, change_id); " +
	"CREATE INDEX direct_messages_by_pair_and_change " +
	"ON direct_messages (sender_user_id, recipient_user_id, change_id) " +
	"WHERE envelope IS NOT NULL OR deleted_at IS NOT NULL; " +
	"CREATE INDEX direct_message_edits_by_pair_and_change " +
	"ON direct_message_edits (sender_user_id, recipient_user_id, change_id) " +
	"WHERE envelope IS NOT NULL; " +
	"CREATE FUNCTION haychat_message_changed() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN " +
	"NEW.change_id := haychat_next_message_change(); RETURN NEW; END $$; " +
	"CREATE TRIGGER chat_messages_changed BEFORE UPDATE ON chat_messages FOR EACH ROW " +
	"WHEN (OLD.deleted_at IS DISTINCT FROM NEW.deleted_at OR NEW.edit_count < OLD.edit_count) " +
	"EXECUTE FUNCTION haychat_message_changed(); " +
	"CREATE TRIGGER direct_messages_changed BEFORE UPDATE ON direct_messages FOR EACH ROW " +
	"WHEN (OLD.deleted_at IS DISTINCT FROM NEW.deleted_at OR NEW.edit_count < OLD.edit_count) " +
	"EXECUTE FUNCTION haychat_message_changed(); "

// Migration 31's second part: where a member's history begins, the marks and the history's name.
DATABASE_MIGRATION_31_SYNC_MARKS_SQL ::
	"ALTER TABLE room_members ADD COLUMN joined_change_id BIGINT NOT NULL DEFAULT 0; " +
	"UPDATE room_members rm SET joined_change_id = f.first - 1 FROM (" +
	"SELECT room_id, user_id, COALESCE(min(change_id) OVER (PARTITION BY room_id " +
	"ORDER BY at DESC, user_id NULLS LAST ROWS UNBOUNDED PRECEDING), " +
	"(SELECT haychat_newest_message_change()) + 1) AS first " +
	"FROM (SELECT m.room_id, m.user_id, m.joined_at AS at, NULL::bigint AS change_id " +
	"FROM room_members m JOIN rooms r ON r.id = m.room_id " +
	"WHERE r.encrypted AND r.history_visibility = 1 " +
	"UNION ALL SELECT c.room_id, NULL, c.created_at, c.change_id FROM chat_messages c " +
	"JOIN rooms r ON r.id = c.room_id WHERE r.encrypted AND r.history_visibility = 1) i) f " +
	"WHERE f.room_id = rm.room_id AND f.user_id = rm.user_id; " +
	"CREATE FUNCTION haychat_member_joined() RETURNS trigger LANGUAGE plpgsql " +
	"SET plan_cache_mode = force_custom_plan AS $$ BEGIN " +
	"IF EXISTS (SELECT 1 FROM rooms WHERE id = NEW.room_id AND encrypted " +
	"AND history_visibility = 1) THEN " +
	"NEW.joined_change_id := haychat_newest_message_change(); " +
	"NEW.joined_change_id := LEAST(NEW.joined_change_id, (SELECT min(change_id) - 1 " +
	"FROM chat_messages WHERE room_id = NEW.room_id AND created_at > NEW.joined_at)); " +
	"END IF; RETURN NEW; END $$; " +
	"CREATE TRIGGER room_members_joined BEFORE INSERT OR UPDATE OF joined_at ON room_members " +
	"FOR EACH ROW EXECUTE FUNCTION haychat_member_joined(); " +
	"CREATE TABLE room_sync_marks (" +
	"device_id BIGINT NOT NULL REFERENCES user_devices(id) ON DELETE CASCADE, " +
	"room_id BIGINT NOT NULL REFERENCES rooms(id) ON DELETE CASCADE, " +
	"change_id BIGINT NOT NULL, " +
	"envelope_id BIGINT NOT NULL DEFAULT 0, " +
	"updated_at TIMESTAMPTZ NOT NULL DEFAULT now(), " +
	"PRIMARY KEY (device_id, room_id), " +
	"CONSTRAINT room_sync_marks_numbers CHECK (change_id >= 0 AND envelope_id >= 0)); " +
	"CREATE INDEX room_sync_marks_by_room_id ON room_sync_marks (room_id); " +
	"CREATE TABLE direct_sync_marks (" +
	"device_id BIGINT NOT NULL REFERENCES user_devices(id) ON DELETE CASCADE, " +
	"peer_user_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE, " +
	"change_id BIGINT NOT NULL, " +
	"updated_at TIMESTAMPTZ NOT NULL DEFAULT now(), " +
	"PRIMARY KEY (device_id, peer_user_id), " +
	"CONSTRAINT direct_sync_marks_numbers CHECK (change_id >= 0)); " +
	"CREATE INDEX direct_sync_marks_by_peer_user_id ON direct_sync_marks (peer_user_id); " +
	"CREATE FUNCTION haychat_device_marks() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN " +
	"DELETE FROM room_sync_marks WHERE device_id = NEW.id; " +
	"DELETE FROM direct_sync_marks WHERE device_id = NEW.id; RETURN NULL; END $$; " +
	"CREATE TRIGGER user_devices_marks AFTER UPDATE OF device_key, removed_at ON user_devices " +
	"FOR EACH ROW WHEN (OLD.device_key IS DISTINCT FROM NEW.device_key OR NEW.removed_at <> 0) " +
	"EXECUTE FUNCTION haychat_device_marks(); " +
	"ALTER TABLE server_settings ADD COLUMN history_id BYTEA NOT NULL " +
	"DEFAULT uuid_send(gen_random_uuid()), ADD CONSTRAINT server_settings_history_id " +
	"CHECK (octet_length(history_id) = 16);"

// What migration 31 adds, for DATABASE_SCHEMA_VALIDATION_SQL.
DATABASE_MESSAGE_SYNC_CHECKS ::
	"('message_changes sequence', EXISTS (SELECT 1 FROM pg_class " +
	"WHERE oid = to_regclass('message_changes') AND relkind = 'S')), " +
	"('message change functions', to_regprocedure('haychat_next_message_change()') IS NOT NULL " +
	"AND to_regprocedure('haychat_newest_message_change()') IS NOT NULL), " +
	"('message change columns', (SELECT count(*) = 4 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND column_name = 'change_id' " +
	"AND data_type = 'bigint' AND is_nullable = 'NO' " +
	"AND column_default LIKE '%haychat_next_message_change()' AND table_name IN " +
	"('chat_messages', 'chat_message_edits', 'direct_messages', 'direct_message_edits'))), " +
	"('message edit places', (SELECT count(*) = 2 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND data_type = 'bigint' AND is_nullable = 'NO' " +
	"AND ((table_name = 'chat_message_edits' AND column_name = 'room_id') " +
	"OR (table_name = 'direct_message_edits' AND column_name = 'recipient_user_id')))), " +
	"('message change indexes', " +
	"to_regclass('chat_messages_by_room_id_and_change') IS NOT NULL " +
	"AND to_regclass('chat_message_edits_by_room_id_and_change') IS NOT NULL " +
	"AND to_regclass('direct_messages_by_pair_and_change') IS NOT NULL " +
	"AND to_regclass('direct_message_edits_by_pair_and_change') IS NOT NULL), " +
	"('message change triggers', (SELECT count(*) = 2 FROM pg_trigger WHERE tgenabled <> 'D' " +
	"AND tgfoid = to_regprocedure('haychat_message_changed()') " +
	"AND ((tgrelid = to_regclass('chat_messages') AND tgname = 'chat_messages_changed') " +
	"OR (tgrelid = to_regclass('direct_messages') AND tgname = 'direct_messages_changed')))), " +
	"('room members joined change', EXISTS (SELECT 1 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'room_members' " +
	"AND column_name = 'joined_change_id' AND is_nullable = 'NO') " +
	"AND EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = to_regclass('room_members') " +
	"AND tgname = 'room_members_joined' AND tgenabled <> 'D' " +
	"AND tgfoid = to_regprocedure('haychat_member_joined()'))), " +
	"('sync mark columns', (SELECT count(*) = 9 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND is_nullable = 'NO' " +
	"AND ((table_name = 'room_sync_marks' AND column_name IN ('device_id', 'room_id', " +
	"'change_id', 'envelope_id', 'updated_at')) OR (table_name = 'direct_sync_marks' " +
	"AND column_name IN ('device_id', 'peer_user_id', 'change_id', 'updated_at'))))), " +
	"('sync mark constraints', (SELECT count(*) = 4 FROM pg_constraint " +
	"WHERE conrelid IN (to_regclass('room_sync_marks'), to_regclass('direct_sync_marks')) " +
	"AND (contype = 'p' OR conname IN ('room_sync_marks_numbers', " +
	"'direct_sync_marks_numbers')))), " +
	"('sync mark cascades', (SELECT count(*) = 4 FROM pg_constraint " +
	"WHERE conrelid IN (to_regclass('room_sync_marks'), to_regclass('direct_sync_marks')) " +
	"AND contype = 'f' AND confdeltype = 'c')), " +
	"('sync mark indexes', to_regclass('room_sync_marks_by_room_id') IS NOT NULL " +
	"AND to_regclass('direct_sync_marks_by_peer_user_id') IS NOT NULL), " +
	"('device marks trigger', EXISTS (SELECT 1 FROM pg_trigger " +
	"WHERE tgrelid = to_regclass('user_devices') AND tgname = 'user_devices_marks' " +
	"AND tgenabled <> 'D' AND tgfoid = to_regprocedure('haychat_device_marks()'))), " +
	"('server history id', EXISTS (SELECT 1 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'server_settings' " +
	"AND column_name = 'history_id' AND data_type = 'bytea' AND is_nullable = 'NO') " +
	"AND EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = to_regclass('server_settings') " +
	"AND conname = 'server_settings_history_id'))"

// Migration 32 (short display names): a name may have two characters, as many Chinese, Japanese
// and Korean ones do, where migration 1 asked for three (common.NICKNAME_MIN_CHARACTERS). Its
// check has no name of its own, only the one PostgreSQL gave it, which a restore or an operator
// may have changed, so the old check is found by what it says. Every stored name has three
// characters or more and stays as it is. Never edit it; append a migration instead.
DATABASE_MIGRATION_32_SHORT_NAMES_SQL ::
	"DO $$ DECLARE constraint_name text; BEGIN " +
	"FOR constraint_name IN SELECT conname FROM pg_constraint " +
	"WHERE conrelid = to_regclass('users') AND contype = 'c' " +
	"AND pg_get_constraintdef(oid) LIKE '%char_length((nickname)::text) >= 3)%' LOOP " +
	"EXECUTE format('ALTER TABLE users DROP CONSTRAINT %I', constraint_name); " +
	"END LOOP; END $$; " +
	"ALTER TABLE users ADD CONSTRAINT users_nickname_length " +
	"CHECK (char_length(nickname) BETWEEN 2 AND 32);"

// What migration 32 changes, for DATABASE_SCHEMA_VALIDATION_SQL: the new check is there, and none
// that still asks for three characters.
DATABASE_SHORT_NAMES_CHECKS ::
	"('users nickname length', (SELECT count(*) FILTER (WHERE conname = 'users_nickname_length' " +
	"AND pg_get_constraintdef(oid) LIKE '%char_length((nickname)::text) >= 2)%') = 1 " +
	"AND count(*) FILTER (WHERE pg_get_constraintdef(oid) " +
	"LIKE '%char_length((nickname)::text) >= 3)%') = 0 " +
	"FROM pg_constraint WHERE conrelid = to_regclass('users') AND contype = 'c'))"

// Migration 33 (files kept for a report, #316; server/database_held_files.odin): until when the
// file of a deleted message stays for the reports that list it, NULL for every other file and for
// all from before, which were deleted with their message. held on the removal log marks the removal
// of such a file, which its owner must not learn of. Never edit it; append a migration instead.
DATABASE_MIGRATION_33_HELD_FILES_SQL ::
	"ALTER TABLE attachments ADD COLUMN held_until TIMESTAMPTZ NULL, " +
	"ADD CONSTRAINT attachments_held_removed CHECK (held_until IS NULL OR state = 3); " +
	"CREATE INDEX attachments_by_held_until ON attachments (held_until) " +
	"WHERE held_until IS NOT NULL; " +
	"ALTER TABLE attachment_removals ADD COLUMN held BOOLEAN NOT NULL DEFAULT false;"

// What migration 33 adds, for DATABASE_SCHEMA_VALIDATION_SQL.
DATABASE_HELD_FILES_CHECKS ::
	"('attachments held_until', EXISTS (SELECT 1 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'attachments' " +
	"AND column_name = 'held_until' AND data_type = 'timestamp with time zone' " +
	"AND is_nullable = 'YES')), " +
	"('attachments held check', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('attachments') AND contype = 'c' " +
	"AND conname = 'attachments_held_removed')), " +
	"('attachments held index', to_regclass('attachments_by_held_until') IS NOT NULL), " +
	"('attachment_removals held', EXISTS (SELECT 1 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'attachment_removals' " +
	"AND column_name = 'held' AND data_type = 'boolean' AND is_nullable = 'NO' " +
	"AND column_default = 'false'))"

// Migration 34, messages by device (#86 package MD3, protocol 54,
// docs/plan/2026-12-24-multi-device.md, sections 5.4 and 7.2):
//
// - signer on every message and edit, delete_signer on every tombstone, and signer on a report's
//   evidence: who signed (common.MessageSigner: the device's tag and the names of the lists it
//   knew). NULL for everything from before, which the account key signed, and for what has no
//   signature.
// - direct_message_wraps and direct_message_edit_wraps: one row for each device that an encrypted
//   direct message, or an edit of one, was sealed for. The message keeps the core alone in
//   envelope, and in wrap_hashes the leaf hashes of all the wraps (32 bytes each), from which a
//   page computes a wrap's path to the root in the core. NULL there means an envelope from before,
//   in one piece; such messages stay as they are.
// - signer_tag on every tombstone, also of an edit that went with its message: the tag of the
//   device that had signed the original, empty for one that the account key signed without a
//   signer. Nobody is sent it. A report of a deleted message is held to it
//   (database_message_reports.odin). NULL on a tombstone from before, which means the account key
//   too: nothing had a signer then.
//
// device_id is no foreign key on purpose: it would cost a lookup for each wrap of each message, and
// there is nothing to clean up. A device's row goes only with its account, whose messages go too,
// or when the account's key is changed in SQL, and then nobody asks for its wraps again. A device
// that is removed keeps its wraps: it had them before, and its messages stay the account's.
//
// Never edit it; append a migration instead.
DATABASE_MIGRATION_34_MESSAGE_DEVICES_SQL ::
	"ALTER TABLE chat_messages ADD COLUMN signer BYTEA NULL, " +
	"ADD COLUMN delete_signer BYTEA NULL, " +
	"ADD CONSTRAINT chat_messages_signers CHECK (" +
	"octet_length(signer) BETWEEN 8 AND 72 AND octet_length(signer) % 16 = 8 " +
	"AND octet_length(delete_signer) BETWEEN 8 AND 72 " +
	"AND octet_length(delete_signer) % 16 = 8), " +
	"ADD COLUMN signer_tag BYTEA NULL, " +
	"ADD CONSTRAINT chat_messages_signer_tag CHECK (signer_tag IS NULL OR " +
	"(deleted_at IS NOT NULL AND octet_length(signer_tag) IN (0, 8))); " +
	"ALTER TABLE chat_message_removed_edits ADD COLUMN signer_tag BYTEA NULL, " +
	"ADD CONSTRAINT chat_message_removed_edits_signer_tag " +
	"CHECK (octet_length(signer_tag) IN (0, 8)); " +
	"ALTER TABLE direct_message_removed_edits ADD COLUMN signer_tag BYTEA NULL, " +
	"ADD CONSTRAINT direct_message_removed_edits_signer_tag " +
	"CHECK (octet_length(signer_tag) IN (0, 8)); " +
	"ALTER TABLE chat_message_edits ADD COLUMN signer BYTEA NULL, " +
	"ADD CONSTRAINT chat_message_edits_signer CHECK (" +
	"octet_length(signer) BETWEEN 8 AND 72 AND octet_length(signer) % 16 = 8); " +
	"ALTER TABLE direct_messages ADD COLUMN signer BYTEA NULL, " +
	"ADD COLUMN delete_signer BYTEA NULL, ADD COLUMN wrap_hashes BYTEA NULL, " +
	"ADD CONSTRAINT direct_messages_signers CHECK (" +
	"octet_length(signer) BETWEEN 8 AND 72 AND octet_length(signer) % 16 = 8 " +
	"AND octet_length(delete_signer) BETWEEN 8 AND 72 " +
	"AND octet_length(delete_signer) % 16 = 8), " +
	"ADD CONSTRAINT direct_messages_wrap_hashes CHECK (wrap_hashes IS NULL OR " +
	"(envelope IS NOT NULL AND octet_length(wrap_hashes) BETWEEN 64 AND 3200 " +
	"AND octet_length(wrap_hashes) % 32 = 0)), " +
	"ADD COLUMN signer_tag BYTEA NULL, " +
	"ADD CONSTRAINT direct_messages_signer_tag CHECK (signer_tag IS NULL OR " +
	"(deleted_at IS NOT NULL AND octet_length(signer_tag) IN (0, 8))); " +
	"ALTER TABLE direct_message_edits ADD COLUMN signer BYTEA NULL, " +
	"ADD COLUMN wrap_hashes BYTEA NULL, " +
	"ADD CONSTRAINT direct_message_edits_signer CHECK (" +
	"octet_length(signer) BETWEEN 8 AND 72 AND octet_length(signer) % 16 = 8), " +
	"ADD CONSTRAINT direct_message_edits_wrap_hashes CHECK (wrap_hashes IS NULL OR " +
	"(envelope IS NOT NULL AND octet_length(wrap_hashes) BETWEEN 64 AND 3200 " +
	"AND octet_length(wrap_hashes) % 32 = 0)); " +
	"ALTER TABLE message_reports ADD COLUMN signer BYTEA NULL, " +
	"ADD CONSTRAINT message_reports_signer CHECK (" +
	"octet_length(signer) BETWEEN 8 AND 72 AND octet_length(signer) % 16 = 8); " +
	"CREATE TABLE direct_message_wraps (" +
	"message_id BIGINT NOT NULL REFERENCES direct_messages(id) ON DELETE CASCADE, " +
	"device_id BIGINT NOT NULL, " +
	"position SMALLINT NOT NULL, " +
	"wrap BYTEA NOT NULL, " +
	"PRIMARY KEY (message_id, device_id), " +
	"CONSTRAINT direct_message_wraps_position CHECK (position >= 0), " +
	"CONSTRAINT direct_message_wraps_size CHECK (octet_length(wrap) = 1152)); " +
	"CREATE TABLE direct_message_edit_wraps (" +
	"edit_id BIGINT NOT NULL REFERENCES direct_message_edits(id) ON DELETE CASCADE, " +
	"device_id BIGINT NOT NULL, " +
	"position SMALLINT NOT NULL, " +
	"wrap BYTEA NOT NULL, " +
	"PRIMARY KEY (edit_id, device_id), " +
	"CONSTRAINT direct_message_edit_wraps_position CHECK (position >= 0), " +
	"CONSTRAINT direct_message_edit_wraps_size CHECK (octet_length(wrap) = 1152));"

// What migration 34 adds, for DATABASE_SCHEMA_VALIDATION_SQL.
DATABASE_MESSAGE_DEVICES_CHECKS ::
	"('message signer columns', (SELECT count(*) = 13 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND data_type = 'bytea' AND is_nullable = 'YES' " +
	"AND ((column_name = 'signer_tag' AND table_name IN ('chat_messages', 'direct_messages', " +
	"'chat_message_removed_edits', 'direct_message_removed_edits')) " +
	"OR (column_name = 'signer' AND table_name IN ('chat_messages', 'chat_message_edits', " +
	"'direct_messages', 'direct_message_edits', 'message_reports')) " +
	"OR (column_name = 'delete_signer' AND table_name IN ('chat_messages', 'direct_messages')) " +
	"OR (column_name = 'wrap_hashes' " +
	"AND table_name IN ('direct_messages', 'direct_message_edits'))))), " +
	"('message signer checks', (SELECT count(*) = 11 FROM pg_constraint WHERE contype = 'c' " +
	"AND ((conrelid = to_regclass('chat_messages') " +
	"AND conname IN ('chat_messages_signers', 'chat_messages_signer_tag')) " +
	"OR (conrelid = to_regclass('chat_message_removed_edits') " +
	"AND conname = 'chat_message_removed_edits_signer_tag') " +
	"OR (conrelid = to_regclass('direct_message_removed_edits') " +
	"AND conname = 'direct_message_removed_edits_signer_tag') " +
	"OR (conrelid = to_regclass('chat_message_edits') AND conname = 'chat_message_edits_signer') " +
	"OR (conrelid = to_regclass('direct_messages') AND conname IN ('direct_messages_signers', " +
	"'direct_messages_signer_tag', 'direct_messages_wrap_hashes')) " +
	"OR (conrelid = to_regclass('direct_message_edits') AND conname IN " +
	"('direct_message_edits_signer', 'direct_message_edits_wrap_hashes')) " +
	"OR (conrelid = to_regclass('message_reports') AND conname = 'message_reports_signer')))), " +
	"('direct message wraps columns', (SELECT count(*) = 8 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND is_nullable = 'NO' " +
	"AND ((table_name = 'direct_message_wraps' " +
	"AND column_name IN ('message_id', 'device_id', 'position', 'wrap')) " +
	"OR (table_name = 'direct_message_edit_wraps' " +
	"AND column_name IN ('edit_id', 'device_id', 'position', 'wrap'))))), " +
	"('direct message wraps constraints', (SELECT count(*) = 8 FROM pg_constraint " +
	"WHERE conrelid IN (to_regclass('direct_message_wraps'), " +
	"to_regclass('direct_message_edit_wraps')) AND (contype IN ('p', 'c') " +
	"OR (contype = 'f' AND confdeltype = 'c'))))"

// Migration 35, rooms by device (#86 package MD4, protocol 55,
// docs/plan/2026-12-24-multi-device.md, sections 8.1, 8.2 and 18.2):
//
// - room_log_entries: an entry of format 2 has up to 7537 bytes
//   (common.ROOM_LOG_DEVICE_ENTRY_MAX_BYTES).
// - room_log_lists: the device lists that a room's member log names. A log can be read only with
//   them, so every room keeps its own copies: user_device_lists loses an account's when its key is
//   changed in SQL. version is that of the entry that first named the list. A row without a list
//   says that the server has compared the list with the log as it was at that version, and that it
//   said nothing new. Then it says nothing new to a longer log either, and nobody has to look
//   again until the log is truncated below that version.
// - room_log_devices: which device may write in a room, and from when until when
//   (common.RoomLogDeviceSpan), so that the statements that store a message or a key can ask. An
//   account without a row has its account key as its only device. Derived data, like
//   room_log_managers: the log is the source.
// - room_key_envelopes.log_hash (the log's entry at that epoch), device_key (whose chain it is) and
//   signer (who signed it, common.MessageSigner): all three NULL for an envelope from before, which
//   the account key signed for a chain of its own.
// - room_key_envelope_wraps: an account can have several wraps, one for each key, so the key's name
//   is part of the primary key. It is empty instead of NULL for a wrap from before protocol 49.
//
// Never edit it; append a migration instead.
DATABASE_MIGRATION_35_ROOM_DEVICES_SQL ::
	"ALTER TABLE room_log_entries DROP CONSTRAINT room_log_entries_entry_size, " +
	"ADD CONSTRAINT room_log_entries_entry_size " +
	"CHECK (octet_length(entry) BETWEEN 1 AND 7537); " +
	"CREATE TABLE room_log_lists (" +
	"room_id BIGINT NOT NULL REFERENCES rooms(id) ON DELETE CASCADE, " +
	"list_hash BYTEA NOT NULL, " +
	"list BYTEA NULL, " +
	"version BIGINT NOT NULL, " +
	"PRIMARY KEY (room_id, list_hash), " +
	"CONSTRAINT room_log_lists_hash_size CHECK (octet_length(list_hash) = 32), " +
	"CONSTRAINT room_log_lists_size CHECK (octet_length(list) BETWEEN 155 AND 3179), " +
	"CONSTRAINT room_log_lists_version CHECK (version >= 1)); " +
	"CREATE TABLE room_log_devices (" +
	"room_id BIGINT NOT NULL REFERENCES rooms(id) ON DELETE CASCADE, " +
	"user_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE, " +
	"device_key BYTEA NOT NULL, " +
	"from_version BIGINT NOT NULL, " +
	"until_version BIGINT NULL, " +
	"PRIMARY KEY (room_id, user_id, device_key, from_version), " +
	"CONSTRAINT room_log_devices_key_size CHECK (octet_length(device_key) = 32), " +
	"CONSTRAINT room_log_devices_versions " +
	"CHECK (from_version >= 0 AND until_version > from_version)); " +
	"ALTER TABLE room_key_envelopes ADD COLUMN log_hash BYTEA NULL, " +
	"ADD COLUMN device_key BYTEA NULL, ADD COLUMN signer BYTEA NULL, " +
	"ADD CONSTRAINT room_key_envelopes_device CHECK (" +
	"(log_hash IS NULL AND device_key IS NULL AND signer IS NULL) OR " +
	"(log_hash IS NOT NULL AND octet_length(log_hash) = 32 " +
	"AND device_key IS NOT NULL AND octet_length(device_key) = 32 " +
	"AND signer IS NOT NULL AND octet_length(signer) BETWEEN 8 AND 72 " +
	"AND octet_length(signer) % 16 = 8)); " +
	"ALTER TABLE room_key_envelope_wraps ALTER COLUMN key_id SET EXPRESSION AS " +
	"(CASE WHEN octet_length(wrap) = 1152 THEN substring(wrap FROM 9 FOR 8) ELSE ''::bytea END); " +
	"ALTER TABLE room_key_envelope_wraps ALTER COLUMN key_id SET NOT NULL, " +
	"DROP CONSTRAINT room_key_envelope_wraps_pkey, " +
	"ADD PRIMARY KEY (envelope_id, user_id, key_id);"

// What migration 35 adds, for DATABASE_SCHEMA_VALIDATION_SQL.
DATABASE_ROOM_DEVICES_CHECKS ::
	"('room log entry size', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('room_log_entries') " +
	"AND conname = 'room_log_entries_entry_size' " +
	"AND pg_get_constraintdef(oid) LIKE '%7537%')), " +
	"('room_log_lists columns', (SELECT count(*) = 4 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'room_log_lists' " +
	"AND ((is_nullable = 'NO' AND column_name IN ('room_id', 'list_hash', 'version')) " +
	"OR (is_nullable = 'YES' AND column_name = 'list')))), " +
	"('room_log_devices columns', (SELECT count(*) = 5 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'room_log_devices' " +
	"AND ((is_nullable = 'NO' AND column_name IN ('room_id', 'user_id', 'device_key', " +
	"'from_version')) OR (is_nullable = 'YES' AND column_name = 'until_version')))), " +
	"('room log device constraints', (SELECT count(*) = 10 FROM pg_constraint " +
	"WHERE conrelid IN (to_regclass('room_log_lists'), to_regclass('room_log_devices')) " +
	"AND (contype IN ('p', 'c') OR (contype = 'f' AND confdeltype = 'c')))), " +
	"('room key envelope device columns', (SELECT count(*) = 3 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'room_key_envelopes' " +
	"AND data_type = 'bytea' AND is_nullable = 'YES' " +
	"AND column_name IN ('log_hash', 'device_key', 'signer'))), " +
	"('room key envelope device check', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('room_key_envelopes') " +
	"AND conname = 'room_key_envelopes_device')), " +
	"('room key envelope wraps by key', (SELECT count(*) = 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('room_key_envelope_wraps') AND contype = 'p' " +
	"AND cardinality(conkey) = 3))"

// Migration 36, attachment storage at scale (#134, #148):
//
// - attachments.file_deleted_at: when the hourly pass knew that a Removed blob's file is gone
//   (DATABASE_ATTACHMENT_FILES_DELETED_SQL). NULL for every other row, and for a tombstone the
//   pass still has to visit, which it finds through attachments_files_to_delete. Tombstones from
//   before stay NULL: nobody recorded that their files went, so the first passes visit each once
//   more. A file held for a report is there, so it has no such time.
// - attachments_live_by_owner has the sizes of all that is not Removed, so that the capacity check
//   and an admin's storage use add them up from the index alone.
// - attachment_removals_by_removed_at finds the removal log rows that are past their days.
//
// Never edit it; append a migration instead.
DATABASE_MIGRATION_36_ATTACHMENT_SCALE_SQL ::
	"ALTER TABLE attachments ADD COLUMN file_deleted_at TIMESTAMPTZ NULL, " +
	"ADD CONSTRAINT attachments_file_deleted CHECK (file_deleted_at IS NULL OR " +
	"(state = 3 AND held_until IS NULL)); " +
	"CREATE INDEX attachments_files_to_delete ON attachments (id) " +
	"WHERE state = 3 AND file_deleted_at IS NULL; " +
	"CREATE INDEX attachments_live_by_owner ON attachments (owner_user_id) INCLUDE (size) " +
	"WHERE state <> 3; " +
	"CREATE INDEX attachment_removals_by_removed_at ON attachment_removals (removed_at);"

// What migration 36 adds, for DATABASE_SCHEMA_VALIDATION_SQL.
DATABASE_ATTACHMENT_SCALE_CHECKS ::
	"('attachments file_deleted_at', EXISTS (SELECT 1 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'attachments' " +
	"AND column_name = 'file_deleted_at' AND data_type = 'timestamp with time zone' " +
	"AND is_nullable = 'YES')), " +
	"('attachments file deleted check', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('attachments') AND contype = 'c' " +
	"AND conname = 'attachments_file_deleted')), " +
	"('attachments files to delete index', " +
	"to_regclass('attachments_files_to_delete') IS NOT NULL), " +
	"('attachments live index', to_regclass('attachments_live_by_owner') IS NOT NULL), " +
	"('attachment_removals time index', " +
	"to_regclass('attachment_removals_by_removed_at') IS NOT NULL)"

// Migration 37, where a new member's changes begin (#420). haychat_member_joined of migration 31
// took the smallest number of the messages after joined_at. An edit's number is larger than its
// message's until the message gets a new one for another edit that it lost: then the edits it still
// has lie below, and a member who was written after that never heard of them. The function now
// looks at the edits of those messages too, one look into chat_message_edits_by_message_id each.
//
// Rows from before are put right, only downwards: a number that is too low costs reading, one that
// is too high hides something. An edit is only missing in one if its message's number is larger
// today, since messages never get a smaller one, so nothing else is read for the members. Migration
// 31 itself filled its rows correctly: no message had been given a second number yet.
//
// Never edit it; append a migration instead.
DATABASE_MIGRATION_37_JOINED_CHANGE_SQL ::
	"CREATE OR REPLACE FUNCTION haychat_member_joined() RETURNS trigger LANGUAGE plpgsql " +
	"SET plan_cache_mode = force_custom_plan AS $$ BEGIN " +
	"IF EXISTS (SELECT 1 FROM rooms WHERE id = NEW.room_id AND encrypted " +
	"AND history_visibility = 1) THEN " +
	"NEW.joined_change_id := haychat_newest_message_change(); " +
	"NEW.joined_change_id := LEAST(NEW.joined_change_id, (SELECT min(LEAST(m.change_id, " +
	"(SELECT min(e.change_id) FROM chat_message_edits e WHERE e.message_id = m.id))) - 1 " +
	"FROM chat_messages m WHERE m.room_id = NEW.room_id AND m.created_at > NEW.joined_at)); " +
	"END IF; RETURN NEW; END $$; " +
	"WITH edits AS MATERIALIZED (SELECT m.room_id, m.created_at AS at, e.change_id " +
	"FROM chat_message_edits e JOIN chat_messages m ON m.id = e.message_id " +
	"WHERE e.change_id < m.change_id) " +
	"UPDATE room_members rm SET joined_change_id = f.first - 1 FROM (" +
	"SELECT room_id, user_id, min(change_id) OVER (PARTITION BY room_id " +
	"ORDER BY at DESC, user_id NULLS LAST ROWS UNBOUNDED PRECEDING) AS first " +
	"FROM (SELECT room_id, user_id, joined_at AS at, NULL::bigint AS change_id " +
	"FROM room_members WHERE joined_change_id > 0 AND room_id IN (SELECT room_id FROM edits) " +
	"UNION ALL SELECT room_id, NULL, at, change_id FROM edits) i) f " +
	"WHERE f.room_id = rm.room_id AND f.user_id = rm.user_id AND f.first <= rm.joined_change_id;"

// What migration 37 changes, for DATABASE_SCHEMA_VALIDATION_SQL.
DATABASE_JOINED_CHANGE_CHECKS ::
	"('room members joined change with edits', EXISTS (SELECT 1 FROM pg_proc " +
	"WHERE oid = to_regprocedure('haychat_member_joined()') " +
	"AND prosrc LIKE '%chat_message_edits%'))"

// Migration 38, messages between the computers of one account (#86 package MD6, protocol 59,
// docs/plan/2026-12-24-multi-device.md, sections 11.4 and 12.2):
//
// - own_device_messages: the signed core of each, with the leaf hashes of all its wraps (32 bytes
//   each) and who signed it (common.MessageSigner), like direct_messages. The account is the
//   sending device's.
// - own_device_message_wraps: one row for each device that has not confirmed the message yet. The
//   last one takes the message with it (DATABASE_OWN_DEVICES_CONFIRM_SQL).
// - user_devices.own_messages_missed: messages for this device were dropped for their age before
//   it came for them. Set until it says that it knows.
//
// Both tables go with their devices, which go with their account. A device that is removed keeps
// its row, so what is for it, or from it, is deleted with the list that says so
// (databaseDropRemovedOwnMessages).
//
// Never edit it; append a migration instead.
DATABASE_MIGRATION_38_OWN_DEVICE_MESSAGES_SQL ::
	"ALTER TABLE user_devices ADD COLUMN own_messages_missed BOOLEAN NOT NULL DEFAULT false; " +
	"CREATE TABLE own_device_messages (" +
	"id BIGINT GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY, " +
	"sender_device_id BIGINT NOT NULL REFERENCES user_devices(id) ON DELETE CASCADE, " +
	"signer BYTEA NOT NULL, " +
	"envelope BYTEA NOT NULL, " +
	"wrap_hashes BYTEA NOT NULL, " +
	"urgent BOOLEAN NOT NULL, " +
	"stored_at TIMESTAMPTZ NOT NULL DEFAULT now(), " +
	"CONSTRAINT own_device_messages_signer CHECK (" +
	"octet_length(signer) BETWEEN 8 AND 72 AND octet_length(signer) % 16 = 8), " +
	"CONSTRAINT own_device_messages_envelope CHECK (octet_length(envelope) BETWEEN 1 AND 12288), " +
	"CONSTRAINT own_device_messages_wrap_hashes CHECK (" +
	"octet_length(wrap_hashes) BETWEEN 32 AND 128 AND octet_length(wrap_hashes) % 32 = 0)); " +
	"CREATE INDEX own_device_messages_by_sender ON own_device_messages (sender_device_id); " +
	"CREATE INDEX own_device_messages_by_stored_at ON own_device_messages (stored_at); " +
	"CREATE TABLE own_device_message_wraps (" +
	"device_id BIGINT NOT NULL REFERENCES user_devices(id) ON DELETE CASCADE, " +
	"message_id BIGINT NOT NULL REFERENCES own_device_messages(id) ON DELETE CASCADE, " +
	"position SMALLINT NOT NULL, " +
	"wrap BYTEA NOT NULL, " +
	"PRIMARY KEY (device_id, message_id), " +
	"CONSTRAINT own_device_message_wraps_position CHECK (position BETWEEN 0 AND 3), " +
	"CONSTRAINT own_device_message_wraps_size CHECK (octet_length(wrap) = 1152)); " +
	"CREATE INDEX own_device_message_wraps_by_message ON own_device_message_wraps (message_id);"

// What migration 38 adds, for DATABASE_SCHEMA_VALIDATION_SQL.
DATABASE_OWN_DEVICE_MESSAGES_CHECKS ::
	"('user_devices own_messages_missed', EXISTS (SELECT 1 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'user_devices' " +
	"AND column_name = 'own_messages_missed' AND data_type = 'boolean' AND is_nullable = 'NO' " +
	"AND column_default = 'false')), " +
	"('own device messages columns', (SELECT count(*) = 11 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND is_nullable = 'NO' " +
	"AND ((table_name = 'own_device_messages' AND column_name IN ('id', 'sender_device_id', " +
	"'signer', 'envelope', 'wrap_hashes', 'urgent', 'stored_at')) " +
	"OR (table_name = 'own_device_message_wraps' " +
	"AND column_name IN ('device_id', 'message_id', 'position', 'wrap'))))), " +
	"('own device messages constraints', (SELECT count(*) = 10 FROM pg_constraint " +
	"WHERE conrelid IN (to_regclass('own_device_messages'), " +
	"to_regclass('own_device_message_wraps')) AND (contype IN ('p', 'c') " +
	"OR (contype = 'f' AND confdeltype = 'c')))), " +
	"('own device messages indexes', to_regclass('own_device_messages_by_sender') IS NOT NULL " +
	"AND to_regclass('own_device_messages_by_stored_at') IS NOT NULL " +
	"AND to_regclass('own_device_message_wraps_by_message') IS NOT NULL)"

// Migration 39, the sound of a shared screen (#226, protocol 61,
// docs/plan/2027-01-02-shared-sound.md 3):
//
// - server_settings gains whether it may be shared, and what one stream of it may send
//   (common.videoSettingsAreValid holds the same bounds).
//
// Never edit it; append a migration instead.
DATABASE_MIGRATION_39_SCREEN_SOUND_SQL ::
	"ALTER TABLE server_settings " +
	"ADD COLUMN video_screen_sound_enabled BOOLEAN NOT NULL DEFAULT true, " +
	"ADD COLUMN video_screen_sound_max_kbps INTEGER NOT NULL DEFAULT 128, " +
	"ADD CONSTRAINT server_settings_video_screen_sound_check " +
	"CHECK (video_screen_sound_max_kbps BETWEEN 64 AND 256);"

// What migration 39 adds, for DATABASE_SCHEMA_VALIDATION_SQL.
DATABASE_SCREEN_SOUND_CHECKS ::
	"('server settings screen sound columns', (SELECT count(*) = 2 " +
	"FROM information_schema.columns WHERE table_schema = current_schema() " +
	"AND table_name = 'server_settings' AND is_nullable = 'NO' " +
	"AND (column_name, data_type, column_default) IN (" +
	"('video_screen_sound_enabled', 'boolean', 'true'), " +
	"('video_screen_sound_max_kbps', 'integer', '128')))), " +
	"('server settings screen sound check', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('server_settings') AND contype = 'c' " +
	"AND conname = 'server_settings_video_screen_sound_check'))"

// Migration 40 (a new account in the place of an old one, protocol 62, #467):
//
// - users.created_at: when the account was made, so that an admin finds the new account of somebody
//   who tells them that they just made one. NULL for every account from before, whose day nobody
//   wrote down.
// - moderation_log.new_user_id, new_user_name and rooms_added: of a ReplaceAccount entry, the
//   account that took the target's place, its name until then, and how many rooms it got. The
//   index serves the log of that account, next to moderation_log_by_target.
//
// Never edit it; append a migration instead.
DATABASE_MIGRATION_40_REPLACED_ACCOUNTS_SQL ::
	"ALTER TABLE users ADD COLUMN created_at TIMESTAMPTZ NULL; " +
	"ALTER TABLE users ALTER COLUMN created_at SET DEFAULT CURRENT_TIMESTAMP; " +
	"ALTER TABLE moderation_log ADD COLUMN new_user_id BIGINT NULL, " +
	"ADD COLUMN new_user_name TEXT NOT NULL DEFAULT '', " +
	"ADD COLUMN rooms_added INTEGER NOT NULL DEFAULT 0; " +
	"CREATE INDEX moderation_log_by_new_user ON moderation_log (new_user_id, id) " +
	"WHERE new_user_id IS NOT NULL;"

// What migration 40 adds, for DATABASE_SCHEMA_VALIDATION_SQL.
DATABASE_REPLACED_ACCOUNTS_CHECKS ::
	"('users created_at', EXISTS (SELECT 1 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'users' " +
	"AND column_name = 'created_at' AND is_nullable = 'YES' " +
	"AND column_default = 'CURRENT_TIMESTAMP')), " +
	"('moderation_log new account', (SELECT count(*) = 3 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'moderation_log' " +
	"AND column_name IN ('new_user_id', 'new_user_name', 'rooms_added'))), " +
	"('moderation_log new account index', " +
	"to_regclass('moderation_log_by_new_user') IS NOT NULL)"

// The ordered, append-only migration list. Versions start at 1 and increase by one.
DATABASE_MIGRATIONS := [?]DatabaseMigration {
	{version = 1, name = "baseline", sql = DATABASE_MIGRATION_1_BASELINE_SQL},
	{
		version = 2,
		name = "read markers",
		sql = DATABASE_MIGRATION_2_READ_MARKERS_SQL,
		checks = DATABASE_READ_MARKERS_CHECKS,
	},
	{
		version = 3,
		name = "admin",
		sql = DATABASE_MIGRATION_3_ADMIN_SQL,
		checks = DATABASE_ADMIN_CHECKS,
	},
	{
		version = 4,
		name = "room access",
		sql = DATABASE_MIGRATION_4_ROOM_ACCESS_SQL,
		checks = DATABASE_ROOM_ACCESS_CHECKS,
	},
	{
		version = 5,
		name = "user encryption keys",
		sql = DATABASE_MIGRATION_5_USER_ENCRYPTION_KEYS_SQL,
		checks = DATABASE_USER_ENCRYPTION_KEYS_CHECKS,
	},
	{
		version = 6,
		name = "encrypted direct messages",
		sql = DATABASE_MIGRATION_6_ENCRYPTED_DIRECT_MESSAGES_SQL,
		checks = DATABASE_ENCRYPTED_DIRECT_MESSAGES_CHECKS,
	},
	{
		version = 7,
		name = "encrypted room log",
		sql = DATABASE_MIGRATION_7_ENCRYPTED_ROOM_LOG_SQL,
		checks = DATABASE_ENCRYPTED_ROOM_LOG_CHECKS,
	},
	{
		version = 8,
		name = "room sender chains",
		sql = DATABASE_MIGRATION_8_ROOM_SENDER_CHAINS_SQL,
		checks = DATABASE_ROOM_SENDER_CHAINS_CHECKS,
	},
	{
		version = 9,
		name = "room key forwards",
		sql = DATABASE_MIGRATION_9_ROOM_KEY_FORWARDS_SQL,
		checks = DATABASE_ROOM_KEY_FORWARDS_CHECKS,
	},
	{
		version = 10,
		name = "signed messages",
		sql = DATABASE_MIGRATION_10_SIGNED_MESSAGES_SQL,
		checks = DATABASE_SIGNED_MESSAGES_CHECKS,
	},
	{
		version = 11,
		name = "roles",
		sql = DATABASE_MIGRATION_11_ROLES_SQL,
		checks = DATABASE_ROLES_CHECKS,
	},
	{
		version = 12,
		name = "room permissions",
		sql = DATABASE_MIGRATION_12_ROOM_PERMISSIONS_SQL,
		checks = DATABASE_ROOM_PERMISSIONS_CHECKS,
	},
	{
		version = 13,
		name = "registration",
		sql = DATABASE_MIGRATION_13_REGISTRATION_SQL,
		checks = DATABASE_REGISTRATION_CHECKS,
	},
	{
		version = 14,
		name = "attachments",
		sql = DATABASE_MIGRATION_14_ATTACHMENTS_SQL,
		checks = DATABASE_ATTACHMENTS_CHECKS,
	},
	{
		version = 15,
		name = "attachments on messages",
		sql = DATABASE_MIGRATION_15_ATTACHMENTS_ON_MESSAGES_SQL,
		checks = DATABASE_ATTACHMENTS_ON_MESSAGES_CHECKS,
	},
	{
		version = 16,
		name = "attachment removals",
		sql = DATABASE_MIGRATION_16_ATTACHMENT_REMOVALS_SQL,
		checks = DATABASE_ATTACHMENT_REMOVALS_CHECKS,
	},
	{
		version = 17,
		name = "message edits",
		sql = DATABASE_MIGRATION_17_MESSAGE_EDITS_SQL,
		checks = DATABASE_MESSAGE_EDITS_CHECKS,
	},
	{
		version = 18,
		name = "change notifications",
		sql = DATABASE_MIGRATION_18_CHANGE_NOTIFICATIONS_SQL,
		checks = DATABASE_CHANGE_NOTIFICATIONS_CHECKS,
	},
	{
		version = 19,
		name = "video room permissions",
		sql = DATABASE_MIGRATION_19_VIDEO_ROOM_PERMISSIONS_SQL,
		checks = DATABASE_VIDEO_ROOM_PERMISSIONS_CHECKS,
	},
	{
		version = 20,
		name = "video settings",
		sql = DATABASE_MIGRATION_20_VIDEO_SETTINGS_SQL,
		checks = DATABASE_VIDEO_SETTINGS_CHECKS,
	},
	{
		version = 21,
		name = "encryption key bundle v2",
		sql = DATABASE_MIGRATION_21_ENCRYPTION_KEY_BUNDLE_V2_SQL,
		checks = DATABASE_ENCRYPTION_KEY_BUNDLE_V2_CHECKS,
	},
	{
		version = 22,
		name = "envelope v2",
		sql = DATABASE_MIGRATION_22_ENVELOPE_V2_SQL,
		checks = DATABASE_ENVELOPE_V2_CHECKS,
	},
	{
		version = 23,
		name = "database changes",
		sql = DATABASE_MIGRATION_23_DATABASE_CHANGES_SQL,
		checks = DATABASE_DATABASE_CHANGES_CHECKS,
	},
	{
		version = 24,
		name = "attachment removal kinds",
		sql = DATABASE_MIGRATION_24_REMOVAL_KINDS_SQL,
		checks = DATABASE_REMOVAL_KINDS_CHECKS,
	},
	{
		version = 25,
		name = "role hierarchy",
		sql = DATABASE_MIGRATION_25_ROLE_HIERARCHY_SQL,
		checks = DATABASE_ROLE_HIERARCHY_CHECKS,
	},
	{
		version = 26,
		name = "message reports",
		sql = DATABASE_MIGRATION_26_MESSAGE_REPORTS_SQL,
		checks = DATABASE_MESSAGE_REPORTS_CHECKS,
	},
	{
		version = 27,
		name = "named encryption keys",
		sql = DATABASE_MIGRATION_27_NAMED_KEYS_SQL,
		checks = DATABASE_NAMED_KEYS_CHECKS,
	},
	{
		version = 28,
		name = "devices",
		sql = DATABASE_MIGRATION_28_DEVICES_SQL,
		checks = DATABASE_DEVICES_CHECKS,
	},
	{
		version = 29,
		name = "moderation log by actor",
		sql = DATABASE_MIGRATION_29_MODERATION_BY_ACTOR_SQL,
		checks = DATABASE_MODERATION_BY_ACTOR_CHECKS,
	},
	{
		version = 30,
		name = "picture size",
		sql = DATABASE_MIGRATION_30_PICTURE_SIZE_SQL,
		checks = DATABASE_PICTURE_SIZE_CHECKS,
	},
	{
		version = 31,
		name = "message sync",
		sql = DATABASE_MIGRATION_31_MESSAGE_SYNC_SQL,
		checks = DATABASE_MESSAGE_SYNC_CHECKS,
	},
	{
		version = 32,
		name = "short display names",
		sql = DATABASE_MIGRATION_32_SHORT_NAMES_SQL,
		checks = DATABASE_SHORT_NAMES_CHECKS,
	},
	{
		version = 33,
		name = "held files",
		sql = DATABASE_MIGRATION_33_HELD_FILES_SQL,
		checks = DATABASE_HELD_FILES_CHECKS,
	},
	{
		version = 34,
		name = "messages by device",
		sql = DATABASE_MIGRATION_34_MESSAGE_DEVICES_SQL,
		checks = DATABASE_MESSAGE_DEVICES_CHECKS,
	},
	{
		version = 35,
		name = "rooms by device",
		sql = DATABASE_MIGRATION_35_ROOM_DEVICES_SQL,
		checks = DATABASE_ROOM_DEVICES_CHECKS,
	},
	{
		version = 36,
		name = "attachment storage at scale",
		sql = DATABASE_MIGRATION_36_ATTACHMENT_SCALE_SQL,
		checks = DATABASE_ATTACHMENT_SCALE_CHECKS,
	},
	{
		version = 37,
		name = "where a member's changes begin",
		sql = DATABASE_MIGRATION_37_JOINED_CHANGE_SQL,
		checks = DATABASE_JOINED_CHANGE_CHECKS,
	},
	{
		version = 38,
		name = "messages between a user's computers",
		sql = DATABASE_MIGRATION_38_OWN_DEVICE_MESSAGES_SQL,
		checks = DATABASE_OWN_DEVICE_MESSAGES_CHECKS,
	},
	{
		version = 39,
		name = "the sound of a shared screen",
		sql = DATABASE_MIGRATION_39_SCREEN_SOUND_SQL,
		checks = DATABASE_SCREEN_SOUND_CHECKS,
	},
	{
		version = 40,
		name = "replaced accounts",
		sql = DATABASE_MIGRATION_40_REPLACED_ACCOUNTS_SQL,
		checks = DATABASE_REPLACED_ACCOUNTS_CHECKS,
	},
}

DATABASE_SCHEMA_VALIDATION_PREFIX :: "WITH checks(name, valid) AS (VALUES "
DATABASE_SCHEMA_VALIDATION_SUFFIX ::
	") SELECT COALESCE(string_agg(name, ', ' ORDER BY name), '') FROM checks WHERE NOT valid;"

// The objects of the version 1 schema. Names resolve through search_path and columns are read
// from current_schema(), so validation works in any schema: production uses public, the SQL
// tests a schema of their own. Frozen with migration 1: adoption checks an unversioned
// database against exactly this.
DATABASE_BASELINE_SCHEMA_CHECKS ::
	"('users table', to_regclass('users') IS NOT NULL), " +
	"('server_roles table', to_regclass('server_roles') IS NOT NULL), " +
	"('user_server_roles table', to_regclass('user_server_roles') IS NOT NULL), " +
	"('rooms table', to_regclass('rooms') IS NOT NULL), " +
	"('room_members table', to_regclass('room_members') IS NOT NULL), " +
	"('chat_messages table', to_regclass('chat_messages') IS NOT NULL), " +
	"('direct_messages table', to_regclass('direct_messages') IS NOT NULL), " +
	"('users columns', (SELECT count(*) = 3 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'users' " +
	"AND column_name IN ('id', 'nickname', 'public_key'))), " +
	"('users identity id', EXISTS (SELECT 1 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'users' AND column_name = 'id' " +
	"AND data_type = 'bigint' AND is_nullable = 'NO' AND is_identity = 'YES')), " +
	"('users nickname', EXISTS (SELECT 1 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'users' " +
	"AND column_name = 'nickname' AND data_type = 'character varying' " +
	"AND character_maximum_length = 32 AND is_nullable = 'NO')), " +
	"('users public key', EXISTS (SELECT 1 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'users' " +
	"AND column_name = 'public_key' AND data_type = 'bytea' AND is_nullable = 'YES')), " +
	"('server_roles columns', (SELECT count(*) = 2 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'server_roles' " +
	"AND column_name IN ('id', 'name'))), " +
	"('rooms columns', (SELECT count(*) = 5 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'rooms' AND column_name IN " +
	"('id', 'name', 'description', 'created_by_user_id', 'created_at'))), " +
	"('rooms creator nullable', EXISTS (SELECT 1 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'rooms' " +
	"AND column_name = 'created_by_user_id' AND is_nullable = 'YES')), " +
	"('room_members columns', (SELECT count(*) = 3 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'room_members' AND column_name IN " +
	"('room_id', 'user_id', 'joined_at'))), " +
	"('chat_messages columns', (SELECT count(*) = 5 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'chat_messages' AND column_name IN " +
	"('id', 'room_id', 'sender_user_id', 'content', 'created_at'))), " +
	"('direct_messages columns', (SELECT count(*) = 5 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'direct_messages' " +
	"AND column_name IN ('id', 'sender_user_id', 'recipient_user_id', 'content', " +
	"'created_at'))), " +
	"('user_server_roles columns', (SELECT count(*) = 2 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'user_server_roles' " +
	"AND column_name IN ('user_id', 'role_id'))), " +
	"('users public key index', to_regclass('users_public_key_unique') IS NOT NULL), " +
	"('room members index', to_regclass('room_members_by_user_id') IS NOT NULL), " +
	"('chat messages index', to_regclass('chat_messages_by_room_id_and_id') IS NOT NULL), " +
	"('direct messages sender index', " +
	"to_regclass('direct_messages_by_sender_and_recipient') IS NOT NULL), " +
	"('direct messages recipient index', " +
	"to_regclass('direct_messages_by_recipient_and_sender') IS NOT NULL), " +
	"('users primary key', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('users') AND contype = 'p')), " +
	"('server roles primary key', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('server_roles') AND contype = 'p')), " +
	"('user server roles primary key', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('user_server_roles') AND contype = 'p')), " +
	"('rooms primary key', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('rooms') AND contype = 'p')), " +
	"('room members primary key', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('room_members') AND contype = 'p')), " +
	"('chat messages primary key', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('chat_messages') AND contype = 'p')), " +
	"('direct messages primary key', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('direct_messages') AND contype = 'p'))"

DATABASE_SCHEMA_MIGRATIONS_CHECKS ::
	"('schema_migrations table', to_regclass('schema_migrations') IS NOT NULL), " +
	"('schema_migrations columns', (SELECT count(*) = 3 FROM information_schema.columns " +
	"WHERE table_schema = current_schema() AND table_name = 'schema_migrations' " +
	"AND column_name IN ('version', 'name', 'applied_at'))), " +
	"('schema_migrations primary key', EXISTS (SELECT 1 FROM pg_constraint " +
	"WHERE conrelid = to_regclass('schema_migrations') AND contype = 'p'))"

// Adoption: an unversioned database must match the version 1 schema once migration 1 ran.
DATABASE_BASELINE_VALIDATION_SQL ::
	DATABASE_SCHEMA_VALIDATION_PREFIX +
	DATABASE_BASELINE_SCHEMA_CHECKS +
	DATABASE_SCHEMA_VALIDATION_SUFFIX

// The safety net after migrating: the newest schema plus the runner's bookkeeping. A
// migration that adds objects appends its checks here and sets the same constant as its
// `checks`; one that changes a baseline object replaces DATABASE_BASELINE_SCHEMA_CHECKS here
// with an edited copy (the frozen constant stays, for adoption).
// testDatabaseSchemaValidationMatchesTheMigrationList pins this to
// databaseSchemaValidationQuery(DATABASE_MIGRATIONS[:]), which is what the runner executes.
DATABASE_SCHEMA_VALIDATION_SQL ::
	DATABASE_SCHEMA_VALIDATION_PREFIX +
	DATABASE_BASELINE_SCHEMA_CHECKS +
	", " +
	DATABASE_SCHEMA_MIGRATIONS_CHECKS +
	", " +
	DATABASE_READ_MARKERS_CHECKS +
	", " +
	DATABASE_ADMIN_CHECKS +
	", " +
	DATABASE_ROOM_ACCESS_CHECKS +
	", " +
	DATABASE_USER_ENCRYPTION_KEYS_CHECKS +
	", " +
	DATABASE_ENCRYPTED_DIRECT_MESSAGES_CHECKS +
	", " +
	DATABASE_ENCRYPTED_ROOM_LOG_CHECKS +
	", " +
	DATABASE_ROOM_SENDER_CHAINS_CHECKS +
	", " +
	DATABASE_ROOM_KEY_FORWARDS_CHECKS +
	", " +
	DATABASE_SIGNED_MESSAGES_CHECKS +
	", " +
	DATABASE_ROLES_CHECKS +
	", " +
	DATABASE_ROOM_PERMISSIONS_CHECKS +
	", " +
	DATABASE_REGISTRATION_CHECKS +
	", " +
	DATABASE_ATTACHMENTS_CHECKS +
	", " +
	DATABASE_ATTACHMENTS_ON_MESSAGES_CHECKS +
	", " +
	DATABASE_ATTACHMENT_REMOVALS_CHECKS +
	", " +
	DATABASE_MESSAGE_EDITS_CHECKS +
	", " +
	DATABASE_CHANGE_NOTIFICATIONS_CHECKS +
	", " +
	DATABASE_VIDEO_ROOM_PERMISSIONS_CHECKS +
	", " +
	DATABASE_VIDEO_SETTINGS_CHECKS +
	", " +
	DATABASE_ENCRYPTION_KEY_BUNDLE_V2_CHECKS +
	", " +
	DATABASE_ENVELOPE_V2_CHECKS +
	", " +
	DATABASE_DATABASE_CHANGES_CHECKS +
	", " +
	DATABASE_REMOVAL_KINDS_CHECKS +
	", " +
	DATABASE_ROLE_HIERARCHY_CHECKS +
	", " +
	DATABASE_MESSAGE_REPORTS_CHECKS +
	", " +
	DATABASE_NAMED_KEYS_CHECKS +
	", " +
	DATABASE_DEVICES_CHECKS +
	", " +
	DATABASE_MODERATION_BY_ACTOR_CHECKS +
	", " +
	DATABASE_PICTURE_SIZE_CHECKS +
	", " +
	DATABASE_MESSAGE_SYNC_CHECKS +
	", " +
	DATABASE_SHORT_NAMES_CHECKS +
	", " +
	DATABASE_HELD_FILES_CHECKS +
	", " +
	DATABASE_MESSAGE_DEVICES_CHECKS +
	", " +
	DATABASE_ROOM_DEVICES_CHECKS +
	", " +
	DATABASE_ATTACHMENT_SCALE_CHECKS +
	", " +
	DATABASE_JOINED_CHANGE_CHECKS +
	", " +
	DATABASE_OWN_DEVICE_MESSAGES_CHECKS +
	", " +
	DATABASE_SCREEN_SOUND_CHECKS +
	", " +
	DATABASE_REPLACED_ACCOUNTS_CHECKS +
	DATABASE_SCHEMA_VALIDATION_SUFFIX

// The validation query for the schema migrations builds: the baseline, the runner's
// bookkeeping, and each later migration's checks. Allocated with allocator.
databaseSchemaValidationQuery :: proc(
	migrations: []DatabaseMigration,
	allocator := context.allocator,
) -> string {
	builder := strings.builder_make(allocator)
	strings.write_string(&builder, DATABASE_SCHEMA_VALIDATION_PREFIX)
	strings.write_string(&builder, DATABASE_BASELINE_SCHEMA_CHECKS)
	strings.write_string(&builder, ", ")
	strings.write_string(&builder, DATABASE_SCHEMA_MIGRATIONS_CHECKS)
	for migration in migrations {
		if len(migration.checks) > 0 {
			strings.write_string(&builder, ", ")
			strings.write_string(&builder, migration.checks)
		}
	}
	strings.write_string(&builder, DATABASE_SCHEMA_VALIDATION_SUFFIX)
	return strings.to_string(builder)
}

// Returns an empty string when the list is usable: versions 1, 2, 3, ... in order, with unique
// non-empty names and non-empty SQL. The caller frees a non-empty error.
databaseMigrationListError :: proc(migrations: []DatabaseMigration) -> string {
	if len(migrations) == 0 {
		return strings.clone("the database migration list is empty")
	}
	for migration, index in migrations {
		if migration.version != index + 1 {
			return fmt.aprintf(
				"database migration %d has version %d; versions start at 1 and increase by one",
				index + 1,
				migration.version,
			)
		}
		if len(migration.name) == 0 {
			return fmt.aprintf("database migration %d has no name", migration.version)
		}
		if len(strings.trim_space(migration.sql)) == 0 {
			return fmt.aprintf(
				"database migration %d (%s) has no SQL",
				migration.version,
				migration.name,
			)
		}
		for earlier in migrations[:index] {
			if earlier.name == migration.name {
				return fmt.aprintf(
					"database migrations %d and %d share the name %q",
					earlier.version,
					migration.version,
					migration.name,
				)
			}
		}
	}
	return ""
}

// Runs query, which returns one row with one text column naming the failed checks. Returns an
// empty string when every check passed. The caller frees a non-empty error.
databaseSchemaValidationError :: proc(conn: pg.Conn, query: string) -> string {
	queryCString, queryCStringErr := strings.clone_to_cstring(query)
	if queryCStringErr != nil {
		return strings.clone("could not allocate database schema validation query")
	}
	defer delete(queryCString)

	result := databaseExec(conn, queryCString)
	if result == nil {
		return databaseMigrationDetail("database schema validation failed", pg.error_message(conn))
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK || pg.n_tuples(result) != 1 {
		return databaseMigrationDetail(
			"database schema validation failed",
			pg.result_error_message(result),
		)
	}

	failed := databaseGetText(result, 0, 0)
	if len(failed) == 0 {
		return ""
	}
	defer delete(failed)
	return fmt.aprintf("these checks failed: %s", failed)
}

// Formats "operation: detail" from a PostgreSQL error message, which ends in a newline.
databaseMigrationDetail :: proc(operation: string, detail: cstring) -> string {
	text := strings.trim_space(string(detail))
	if len(text) == 0 {
		return strings.clone(operation)
	}
	return fmt.aprintf("%s: %s", operation, text)
}

// Takes ownership of detail and returns the full refusal: what failed, then the recovery hint.
databaseMigrationRefusal :: proc(detail: string) -> string {
	defer delete(detail)
	return fmt.aprintf("%s. %s", detail, DATABASE_MIGRATION_RECOVERY_HINT)
}

// Runs one statement string that returns no rows of interest. The caller frees a non-empty
// error, which is "operation: PostgreSQL error".
databaseMigrationExec :: proc(conn: pg.Conn, operation: string, query: string) -> string {
	queryCString, queryCStringErr := strings.clone_to_cstring(query)
	if queryCStringErr != nil {
		return fmt.aprintf("%s: could not allocate the query", operation)
	}
	defer delete(queryCString)

	result := databaseExec(conn, queryCString)
	if result == nil {
		return databaseMigrationDetail(operation, pg.error_message(conn))
	}
	defer pg.clear(result)
	status := pg.result_status(result)
	if status == .Fatal_Error || status == .Bad_Response {
		return databaseMigrationDetail(operation, pg.result_error_message(result))
	}
	return ""
}

databaseMigrationLock :: proc(conn: pg.Conn) -> string {
	key := fmt.caprintf("%d", DATABASE_MIGRATION_LOCK_KEY)
	defer delete(key)
	params := [1][^]byte{transmute([^]byte)key}
	result := databaseExecParams(conn, DATABASE_MIGRATION_LOCK_SQL, params[:])
	if result == nil {
		return databaseMigrationDetail(
			"could not lock the database schema",
			pg.error_message(conn),
		)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK {
		return databaseMigrationDetail(
			"could not lock the database schema",
			pg.result_error_message(result),
		)
	}
	return ""
}

databaseMigrationRecord :: proc(conn: pg.Conn, migration: DatabaseMigration) -> string {
	version := databaseIntParam(migration.version)
	defer delete(version)
	name, nameErr := strings.clone_to_cstring(migration.name)
	if nameErr != nil {
		return strings.clone("could not allocate a database migration name")
	}
	defer delete(name)
	params := [2][^]byte{transmute([^]byte)version, transmute([^]byte)name}
	result := databaseExecParams(conn, DATABASE_MIGRATION_RECORD_SQL, params[:])
	operation := fmt.tprintf(
		"could not record database migration %d (%s)",
		migration.version,
		migration.name,
	)
	if result == nil {
		return databaseMigrationDetail(operation, pg.error_message(conn))
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Command_OK {
		return databaseMigrationDetail(operation, pg.result_error_message(result))
	}
	return ""
}

// The recorded schema version and whether the current schema holds baseline tables.
DatabaseMigrationState :: struct {
	recordedVersion: int,
	recordedCount:   int,
	lowestVersion:   int,
	baselineTables:  int,
}

databaseMigrationReadState :: proc(conn: pg.Conn) -> (DatabaseMigrationState, string) {
	result := databaseExec(conn, DATABASE_MIGRATION_STATE_SQL)
	if result == nil {
		return {}, databaseMigrationDetail(
			"could not read the database schema version",
			pg.error_message(conn),
		)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK || pg.n_tuples(result) != 1 {
		return {}, databaseMigrationDetail(
			"could not read the database schema version",
			pg.result_error_message(result),
		)
	}
	state: DatabaseMigrationState
	versionOK, countOK, lowestOK, tablesOK: bool
	state.recordedVersion, versionOK = databaseGetInt(result, 0, 0)
	state.recordedCount, countOK = databaseGetInt(result, 0, 1)
	state.lowestVersion, lowestOK = databaseGetInt(result, 0, 2)
	state.baselineTables, tablesOK = databaseGetInt(result, 0, 3)
	if !versionOK || !countOK || !lowestOK || !tablesOK {
		return {}, strings.clone("could not read the database schema version: invalid row")
	}
	return state, ""
}

// Brings the schema to the newest migration in migrations, inside the caller's transaction.
// The caller rolls back on an error, which describes what failed and how to recover, and which
// the caller frees. Production passes DATABASE_MIGRATIONS[:]; tests pass lists of their own.
// With ipcEndpoint, each migration is logged and reported to main; without, nobody hears of them.
databaseApplyMigrations :: proc(
	conn: pg.Conn,
	migrations: []DatabaseMigration,
	ipcEndpoint: Maybe(IPC_Endpoint) = nil,
) -> (
	DatabaseMigrationOutcome,
	string,
) {
	if listErr := databaseMigrationListError(migrations); len(listErr) > 0 {
		return {}, listErr
	}
	newest := len(migrations)

	// CREATE ... IF NOT EXISTS reports every existing object as a NOTICE, which libpq prints to
	// stderr; a start that changes nothing should log nothing. LOCAL ends with the transaction.
	if quietErr := databaseMigrationExec(
		conn,
		"could not lower client_min_messages",
		"SET LOCAL client_min_messages TO warning",
	); len(quietErr) > 0 {
		return {}, databaseMigrationRefusal(quietErr)
	}
	if lockErr := databaseMigrationLock(conn); len(lockErr) > 0 {
		return {}, databaseMigrationRefusal(lockErr)
	}
	if createErr := databaseMigrationExec(
		conn,
		"could not create schema_migrations",
		DATABASE_SCHEMA_MIGRATIONS_CREATE_SQL,
	); len(createErr) > 0 {
		return {}, databaseMigrationRefusal(createErr)
	}
	state, stateErr := databaseMigrationReadState(conn)
	if len(stateErr) > 0 {
		return {}, databaseMigrationRefusal(stateErr)
	}

	if state.recordedVersion > newest {
		return {}, fmt.aprintf(
			"database schema version %d is newer than this server supports (%d); run a newer " +
			"server or restore the backup taken before the upgrade",
			state.recordedVersion,
			newest,
		)
	}
	// Versions are recorded one by one from 1, so anything but 1..max means someone edited
	// schema_migrations by hand and the runner cannot know which migrations really ran.
	if state.recordedCount != state.recordedVersion || state.lowestVersion != 1 {
		return {}, databaseMigrationRefusal(
			fmt.aprintf(
				"schema_migrations is inconsistent: it records %d versions up to %d, " +
				"expected exactly 1 to %d",
				state.recordedCount,
				state.recordedVersion,
				state.recordedVersion,
			),
		)
	}

	outcome := DatabaseMigrationOutcome {
		previousVersion = state.recordedVersion,
		version         = newest,
	}
	version := state.recordedVersion

	// HayChat tables without a recorded version: a database from before migrations. Migration
	// 1 is idempotent, so running it adds what an older schema lacks without touching rows; the
	// result must then be exactly the version 1 schema before the runner vouches for it.
	if version == 0 && state.baselineTables > 0 {
		baseline := migrations[0]
		started := databaseMigrationStarted(baseline, ipcEndpoint)
		if execErr := databaseMigrationExec(
			conn,
			fmt.tprintf(
				"the existing HayChat tables have no schema version, and migration 1 (%s) " +
				"could not adopt them",
				baseline.name,
			),
			baseline.sql,
		); len(execErr) > 0 {
			return {}, databaseMigrationRefusal(execErr)
		}
		if validationErr := databaseSchemaValidationError(
			conn,
			DATABASE_BASELINE_VALIDATION_SQL,
		); len(validationErr) > 0 {
			defer delete(validationErr)
			return {}, databaseMigrationRefusal(
				fmt.aprintf(
					"the existing HayChat tables have no schema version and do not match " +
					"schema version 1, so the server cannot adopt them (%s)",
					validationErr,
				),
			)
		}
		if recordErr := databaseMigrationRecord(conn, baseline); len(recordErr) > 0 {
			return {}, databaseMigrationRefusal(recordErr)
		}
		databaseMigrationApplied(baseline, started, ipcEndpoint)
		outcome.adopted = true
		version = 1
	}

	for migration in migrations[version:] {
		started := databaseMigrationStarted(migration, ipcEndpoint)
		if execErr := databaseMigrationExec(
			conn,
			fmt.tprintf("database migration %d (%s) failed", migration.version, migration.name),
			migration.sql,
		); len(execErr) > 0 {
			return {}, databaseMigrationRefusal(execErr)
		}
		if recordErr := databaseMigrationRecord(conn, migration); len(recordErr) > 0 {
			return {}, databaseMigrationRefusal(recordErr)
		}
		databaseMigrationApplied(migration, started, ipcEndpoint)
	}

	validationQuery := databaseSchemaValidationQuery(migrations)
	defer delete(validationQuery)
	if validationErr := databaseSchemaValidationError(
		conn,
		validationQuery,
	); len(validationErr) > 0 {
		defer delete(validationErr)
		return {}, databaseMigrationRefusal(
			fmt.aprintf(
				"the database schema at version %d is incompatible with this server (%s)",
				newest,
				validationErr,
			),
		)
	}
	return outcome, ""
}

// Why a PostgreSQL of this version (as in 170004) or a database in this encoding cannot be used,
// "" when it can. Display names are compared with normalize(), which knows only UTF8, in
// PostgreSQL 17's own lower case (DATABASE_NAME_KEY_OPEN_SQL, #304): elsewhere every sign-in would
// fail. The caller frees it.
databaseServerRefusal :: proc(version: i32, encoding: string) -> string {
	if version < DATABASE_POSTGRESQL_VERSION_MIN * 10_000 {
		return fmt.aprintf(
			"the database server is PostgreSQL %d, and HayChat needs PostgreSQL %d or newer",
			version / 10_000,
			DATABASE_POSTGRESQL_VERSION_MIN,
		)
	}
	if encoding == "UTF8" {
		return ""
	}
	return fmt.aprintf(
		"the database's encoding is %s, and HayChat needs UTF8: dump it, restore the dump into a " +
		"database made with CREATE DATABASE ... ENCODING 'UTF8' TEMPLATE template0, and use that",
		len(encoding) > 0 ? encoding : "unknown",
	)
}

// Startup: runs databaseApplyMigrations in a transaction of its own and commits only when the
// whole schema is ready, so a refused or failed start leaves the database as it found it.
// The caller frees a non-empty error. ipcEndpoint is databaseApplyMigrations'.
databaseMigrateSchema :: proc(
	conn: pg.Conn,
	migrations: []DatabaseMigration,
	ipcEndpoint: Maybe(IPC_Endpoint) = nil,
) -> (
	DatabaseMigrationOutcome,
	string,
) {
	encoding := string(pg.parameter_status(conn, "server_encoding"))
	if serverErr := databaseServerRefusal(pg.server_version(conn), encoding); len(serverErr) > 0 {
		return {}, serverErr
	}
	if beginErr := databaseMigrationExec(
		conn,
		"could not begin the database migration transaction",
		"BEGIN",
	); len(beginErr) > 0 {
		return {}, beginErr
	}
	outcome: DatabaseMigrationOutcome
	err := databaseMigrationExec(
		conn,
		"could not prepare the database migration transaction",
		DATABASE_MIGRATION_SESSION_SQL,
	)
	if len(err) == 0 {
		outcome, err = databaseApplyMigrations(conn, migrations, ipcEndpoint)
	}
	if len(err) > 0 {
		rollbackErr := databaseMigrationExec(conn, "rollback", "ROLLBACK")
		delete(rollbackErr)
		return {}, err
	}
	if commitErr := databaseMigrationExec(
		conn,
		"could not commit the database migrations",
		"COMMIT",
	); len(commitErr) > 0 {
		return {}, databaseMigrationRefusal(commitErr)
	}
	if endpoint, reported := ipcEndpoint.?; reported && outcome.previousVersion < outcome.version {
		IPC_Client_send(endpoint, DatabaseMigrationsCommitted{})
		databaseLogMigrationOutcome(outcome, migrations)
	}
	return outcome, ""
}

// Reports that migration begins, and returns when.
@(private = "file")
databaseMigrationStarted :: proc(
	migration: DatabaseMigration,
	ipcEndpoint: Maybe(IPC_Endpoint),
) -> time.Tick {
	if endpoint, reported := ipcEndpoint.?; reported {
		IPC_Client_send(
			endpoint,
			DatabaseMigrationStarted{version = migration.version, name = migration.name},
		)
		fmt.printfln(
			"[Database] Applying database migration %d (%s)",
			migration.version,
			migration.name,
		)
	}
	return time.tick_now()
}

@(private = "file")
databaseMigrationApplied :: proc(
	migration: DatabaseMigration,
	started: time.Tick,
	ipcEndpoint: Maybe(IPC_Endpoint),
) {
	if _, reported := ipcEndpoint.?; reported {
		fmt.printfln(
			"[Database] Applied database migration %d (%s) in %v",
			migration.version,
			migration.name,
			time.duration_round(time.tick_since(started), time.Millisecond),
		)
	}
}

// Logs what a databaseMigrateSchema that changed something has committed: until then a stop or an
// error undoes every migration the log already calls applied.
databaseLogMigrationOutcome :: proc(
	outcome: DatabaseMigrationOutcome,
	migrations: []DatabaseMigration,
) {
	if outcome.adopted {
		fmt.printfln(
			"[Database] Adopted the existing database schema as migration 1 (%s)",
			migrations[0].name,
		)
	}
	fmt.printfln("[Database] The database schema is at version %d", outcome.version)
}
