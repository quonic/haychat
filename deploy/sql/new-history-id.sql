-- Gives this database's message history a new name (protocol 53, #85). Run it once after
-- restoring a backup, before the server starts on it:
--
--   psql -f new-history-id.sql
--
-- Every message, edit and delete has a number that only goes up, and each client remembers up to
-- which number it has fetched everything. A restored backup is older than what the clients have
-- seen, so the server gives the numbers after the backup a second time, to other messages. A
-- client that was away while that happened would take the new messages for the ones it has
-- fetched, and leave them out. With a new name every client starts to count from the beginning
-- and fetches its encrypted conversations once more. That costs some traffic and nothing else:
-- what clients keep on their own disks stays there.
--
-- Running it when it was not needed does no harm beyond that traffic. A new name is not needed
-- after an upgrade, or after a restore from a backup made before protocol 53: the server then
-- makes one itself. It may also be run while the server is running: clients that are connected
-- notice at their next question, the others when they sign in.

\set ON_ERROR_STOP on

BEGIN;

-- The server's SQL tests run this block as it is (server/database_message_sync_test.odin): keep
-- it one DO block.
DO $$
DECLARE
	newName BYTEA;
BEGIN
	IF NOT EXISTS (SELECT 1 FROM schema_migrations WHERE version = 31) THEN
		RAISE EXCEPTION 'this database is older than protocol 53 (schema version 31): start the '
			'server of this release on it, which names the history itself';
	END IF;
	UPDATE server_settings SET history_id = uuid_send(gen_random_uuid()) WHERE id = 1
	RETURNING history_id INTO newName;
	IF newName IS NULL THEN
		RAISE EXCEPTION 'server_settings has no row: start the server on this database first';
	END IF;
	RAISE NOTICE 'the history has a new name (%); clients fetch their encrypted conversations '
		'again', encode(newName, 'hex');
END
$$;

COMMIT;
