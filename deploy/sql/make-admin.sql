-- Gives one existing account the server's admin role.
--
-- The server creates #general by itself on first start, so a fresh server needs no SQL to be
-- usable. An admin can create, rename, and delete rooms from the client ("+ New room" beside
-- the room list, "Edit room" in a room's header). Connect once with the client, using the
-- display name that should own the server, then run (see deploy/README.md):
--
--   psql -v owner=NICKNAME -f make-admin.sql
--
-- A running server hears of it (#75, migration 23) and tells the account's connected clients, so
-- the controls appear without reconnecting.
--
-- The change is in the moderation log (protocol 47, #113), as made by an operator: admins read it
-- in Server settings.
--
-- Safe to run again. It fails without changing anything when no account has that name.

\set ON_ERROR_STOP on

BEGIN;
-- The server waits for what this transaction locks. Should the session stall in the middle of it,
-- PostgreSQL ends it.
SET LOCAL idle_in_transaction_session_timeout = '60s';

SELECT set_config('haychat.owner', :'owner', true) AS owner;

DO $$
DECLARE
	ownerNickname TEXT := current_setting('haychat.owner');
	ownerID BIGINT;
	permissionsBefore BIGINT;
BEGIN
	SELECT id INTO ownerID FROM users WHERE nickname = ownerNickname;
	IF ownerID IS NULL THEN
		RAISE EXCEPTION 'no account is named %: connect once with that display name first',
			ownerNickname;
	END IF;

	SELECT COALESCE(bit_or(sr.permissions), 0) INTO permissionsBefore
	FROM user_server_roles usr JOIN server_roles sr ON sr.id = usr.role_id
	WHERE usr.user_id = ownerID;

	INSERT INTO server_roles (name) VALUES ('admin') ON CONFLICT (name) DO NOTHING;
	INSERT INTO user_server_roles (user_id, role_id)
	SELECT ownerID, id FROM server_roles WHERE name = 'admin'
	ON CONFLICT DO NOTHING;
	IF FOUND THEN
		-- Action 1 is GrantAdmin (common.ModerationAction), and -1 every permission.
		INSERT INTO moderation_log (action, target_user_id, target_name, permissions_before,
			permissions_after)
		VALUES (1, ownerID, ownerNickname, permissionsBefore, -1);
	END IF;

	RAISE NOTICE '% is an admin', ownerNickname;
END
$$;

COMMIT;
