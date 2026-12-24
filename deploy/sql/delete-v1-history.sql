-- Deletes the encrypted history that was sealed before protocol 40 (#257): direct messages and
-- room keys in version 1 envelopes, which protect their keys with X25519 alone. Someone who
-- records them now could open them with a future quantum computer; envelopes since protocol 40
-- also need ML-KEM-768 (docs/protocol.md, Sealed envelope version 2). Nothing can seal old
-- history again, so an operator who does not want to keep it can only delete it:
--
--   psql -f delete-v1-history.sql                 counts what would go and changes nothing
--   psql -v confirm=1 -f delete-v1-history.sql    deletes it
--
-- THIS CANNOT BE UNDONE. Take a backup first if anyone may still want the messages, and mind
-- that every backup from before still holds them (deploy/README.md).
--
-- In one transaction it
--
-- - makes every direct message in a version 1 envelope a tombstone, without its edits,
-- - deletes every version 1 room key envelope, and makes every sealed room message whose key no
--   envelope left on the server can give anyone a tombstone, without its edits,
-- - deletes sealed edits of the same two kinds from messages that stay (their edit counts
--   follow, and readers see the version before),
-- - makes the files of the deleted messages Removed tombstones of the kind "message deleted"
--   (common.AttachmentRemovalKind), with a row in the removal log (Server settings, Removed
--   files) without an admin, as remove-attachment.sql does.
--
-- A tombstone is what deleting a message leaves: its ID, sender, time and client message ID, so
-- histories keep their order and nothing can be sent again under the same ID (the edits' IDs
-- stay reserved too, #155). Nobody signed these deletions, so clients show "Removed by the
-- server", not "Message deleted".
--
-- What stays: messages sealed since protocol 40 (their edits too, but an edit made since then
-- of a message that goes is deleted with it), plaintext messages, and old room messages whose
-- key was handed on in a newer envelope since (a member who joined a Full history room
-- later, or asked for the key again). Such an envelope may start in the middle of its
-- chain, which only its recipients can see, so a member may still find an older message that
-- cannot be decrypted. A room message written since protocol 40 for whose key there is no
-- envelope at all is not old history: it stays, and its readers can still ask its sender.
--
-- The server may keep running, but with confirm=1 it stalls until this is done: it has one
-- connection for all its queries, so once one of its writes waits for the tables locked here,
-- everything after it waits too, sign-ins and reading history included. Run it at a quiet time.
-- Counting locks nothing.
--
-- Clients see the tombstones on their next history fetch; one that already shows an edit deleted
-- here keeps showing it until it starts again. The server deletes the files in its hourly pass,
-- which covers the newest 1000 removed files: when more went, restart the server, which deletes
-- them all.

\set ON_ERROR_STOP on

\if :{?confirm}
\else
\set confirm ''
\endif

BEGIN;
-- The server waits for what this transaction locks. Should the session stall in the middle of it,
-- PostgreSQL ends it.
SET LOCAL idle_in_transaction_session_timeout = '60s';

SELECT set_config('haychat.confirm', :'confirm', true) = '1' AS confirmed;

-- The server's SQL tests run this block as it is (server/database_v1_history_test.odin), with
-- the setting above: keep it one DO block that reads only it.
DO $$
DECLARE
	confirmText TEXT := current_setting('haychat.confirm');
	protocol40At TIMESTAMPTZ;
	-- What the database holds of each envelope version, before and after. An envelope's first
	-- byte is its version (common/e2ee.odin).
	countSQL CONSTANT TEXT := $count$
		SELECT format('direct messages %s version 1 and %s newer, sealed direct message '
			'edits %s and %s, room key envelopes %s and %s; %s sealed room messages, %s sealed '
			'room message edits',
			(SELECT count(*) FROM direct_messages
				WHERE substring(envelope FROM 1 FOR 1) = '\x01'),
			(SELECT count(*) FROM direct_messages
				WHERE substring(envelope FROM 1 FOR 1) <> '\x01'),
			(SELECT count(*) FROM direct_message_edits
				WHERE substring(envelope FROM 1 FOR 1) = '\x01'),
			(SELECT count(*) FROM direct_message_edits
				WHERE substring(envelope FROM 1 FOR 1) <> '\x01'),
			(SELECT count(*) FROM room_key_envelopes
				WHERE substring(envelope FROM 1 FOR 1) = '\x01'),
			(SELECT count(*) FROM room_key_envelopes
				WHERE substring(envelope FROM 1 FOR 1) <> '\x01'),
			(SELECT count(*) FROM chat_messages WHERE sealed IS NOT NULL),
			(SELECT count(*) FROM chat_message_edits WHERE sealed IS NOT NULL))
	$count$;
	counts TEXT;
	foundEnvelopes BIGINT;
	foundDirect BIGINT;
	foundRoom BIGINT;
	foundDirectEdits BIGINT;
	foundRoomEdits BIGINT;
	foundFiles BIGINT;
BEGIN
	IF confirmText NOT IN ('', '0', '1') THEN
		RAISE EXCEPTION 'confirm must be 1 to delete, or left out to only count, not %',
			confirmText;
	END IF;
	-- Migration 22 came with protocol 40: every envelope stored before it is version 1, and
	-- the server has taken only newer ones since. Migration 23 brought the reserved edit IDs,
	-- migration 24 the removal kinds.
	SELECT applied_at INTO protocol40At FROM schema_migrations WHERE version = 22;
	IF NOT EXISTS (SELECT 1 FROM schema_migrations WHERE version = 24) THEN
		RAISE EXCEPTION 'this database is older than this helper (schema version 24): start '
			'the server of the same release on it first';
	END IF;
	IF confirmText = '1' THEN
		-- No edit, forward or upload lands between the reading and the changes. The first of the
		-- server's writes to wait here holds up every query behind it (see the top). Since
		-- protocol 53 the lock is also what a change number needs: a message that is stored at the
		-- same time waits, and then knows about these changes (server/database_message_sync.odin).
		LOCK TABLE chat_messages, direct_messages, chat_message_edits, direct_message_edits,
			room_key_envelopes, attachments IN SHARE ROW EXCLUSIVE MODE;
	END IF;

	EXECUTE countSQL INTO counts;
	RAISE NOTICE 'before: %', counts;

	-- The chains with a version 1 envelope, and whether a newer envelope has the key too.
	CREATE TEMP TABLE haychat_v1_chains ON COMMIT DROP AS
	SELECT room_id, sender_user_id, chain_id,
		bool_or(substring(envelope FROM 1 FOR 1) = '\x01') AS has_v1,
		bool_or(substring(envelope FROM 1 FOR 1) <> '\x01') AS has_newer
	FROM room_key_envelopes GROUP BY room_id, sender_user_id, chain_id;

	CREATE TEMP TABLE haychat_v1_messages ON COMMIT DROP AS
	SELECT 'direct' AS kind, dm.id FROM direct_messages dm
	WHERE substring(dm.envelope FROM 1 FOR 1) = '\x01'
	UNION ALL
	SELECT 'room', cm.id FROM chat_messages cm LEFT JOIN haychat_v1_chains c
		ON c.room_id = cm.room_id AND c.sender_user_id = cm.sender_user_id
		AND c.chain_id = cm.chain_id
	WHERE cm.sealed IS NOT NULL AND NOT COALESCE(c.has_newer, false)
	AND (COALESCE(c.has_v1, false) OR cm.created_at < protocol40At);

	-- Every edit of those messages, and the edits on other messages that are as old: an edit
	-- of a room message is sealed on a chain of its own time.
	CREATE TEMP TABLE haychat_v1_edits ON COMMIT DROP AS
	SELECT 'direct' AS kind, e.id, e.message_id FROM direct_message_edits e
	WHERE substring(e.envelope FROM 1 FOR 1) = '\x01'
	OR e.message_id IN (SELECT id FROM haychat_v1_messages WHERE kind = 'direct')
	UNION ALL
	SELECT 'room', e.id, e.message_id FROM chat_message_edits e
	JOIN chat_messages cm ON cm.id = e.message_id LEFT JOIN haychat_v1_chains c
		ON c.room_id = cm.room_id AND c.sender_user_id = e.sender_user_id
		AND c.chain_id = e.chain_id
	WHERE e.message_id IN (SELECT id FROM haychat_v1_messages WHERE kind = 'room')
	OR (e.sealed IS NOT NULL AND NOT COALESCE(c.has_newer, false)
		AND (COALESCE(c.has_v1, false) OR e.created_at < protocol40At));

	CREATE TEMP TABLE haychat_v1_files ON COMMIT DROP AS
	SELECT a.id FROM attachments a JOIN haychat_v1_messages m
		ON m.kind = 'direct' AND a.direct_message_id = m.id WHERE a.state <> 3
	UNION ALL
	SELECT a.id FROM attachments a JOIN haychat_v1_messages m
		ON m.kind = 'room' AND a.chat_message_id = m.id WHERE a.state <> 3;

	SELECT count(*) INTO foundEnvelopes FROM room_key_envelopes
	WHERE substring(envelope FROM 1 FOR 1) = '\x01';
	SELECT count(*) FILTER (WHERE kind = 'direct'), count(*) FILTER (WHERE kind = 'room')
	INTO foundDirect, foundRoom FROM haychat_v1_messages;
	SELECT count(*) FILTER (WHERE kind = 'direct'), count(*) FILTER (WHERE kind = 'room')
	INTO foundDirectEdits, foundRoomEdits FROM haychat_v1_edits;
	SELECT count(*) INTO foundFiles FROM haychat_v1_files;
	RAISE NOTICE '%: % direct messages, % direct message edits, % room key envelopes, % sealed '
		'room messages, % room message edits, % files',
		CASE WHEN confirmText = '1' THEN 'deleting' ELSE 'would delete' END, foundDirect,
		foundDirectEdits, foundEnvelopes, foundRoom, foundRoomEdits, foundFiles;

	IF confirmText = '1' THEN
		INSERT INTO direct_message_removed_edits (message_id, sender_user_id, client_message_id,
			signer_tag)
		SELECT e.message_id, e.sender_user_id, e.client_message_id,
			COALESCE(substring(e.signer FROM 1 FOR 8), '') FROM direct_message_edits e
		JOIN haychat_v1_edits g ON g.kind = 'direct' AND g.id = e.id ON CONFLICT DO NOTHING;
		INSERT INTO chat_message_removed_edits (message_id, sender_user_id, client_message_id,
			chain_id, chain_index, signer_tag)
		SELECT e.message_id, e.sender_user_id, e.client_message_id, e.chain_id, e.chain_index,
			COALESCE(substring(e.signer FROM 1 FOR 8), '')
		FROM chat_message_edits e
		JOIN haychat_v1_edits g ON g.kind = 'room' AND g.id = e.id ON CONFLICT DO NOTHING;
		DELETE FROM direct_message_edits e USING haychat_v1_edits g
		WHERE g.kind = 'direct' AND g.id = e.id;
		DELETE FROM chat_message_edits e USING haychat_v1_edits g
		WHERE g.kind = 'room' AND g.id = e.id;

		-- As the server's own delete leaves them, but with nobody named.
		DELETE FROM direct_message_wraps w USING haychat_v1_messages m
		WHERE m.kind = 'direct' AND m.id = w.message_id;
		UPDATE direct_messages dm SET content = '', envelope = NULL, wrap_hashes = NULL,
			signature = NULL, signer = NULL,
			signer_tag = COALESCE(substring(signer FROM 1 FOR 8), ''),
			attachment_count = 0, edit_count = 0,
			edited_at = NULL, deleted_at = now()
		FROM haychat_v1_messages m WHERE m.kind = 'direct' AND m.id = dm.id;
		UPDATE chat_messages cm SET content = '', sealed = NULL, signature = NULL,
			signer = NULL, signer_tag = COALESCE(substring(signer FROM 1 FOR 8), ''),
			attachment_count = 0, edit_count = 0, edited_at = NULL, deleted_at = now()
		FROM haychat_v1_messages m WHERE m.kind = 'room' AND m.id = cm.id;
		-- The messages that stay without some of their edits.
		UPDATE direct_messages dm SET
			edit_count = (SELECT count(*) FROM direct_message_edits e WHERE e.message_id = dm.id),
			edited_at = (SELECT max(e.created_at) FROM direct_message_edits e
				WHERE e.message_id = dm.id)
		WHERE dm.deleted_at IS NULL
		AND dm.id IN (SELECT message_id FROM haychat_v1_edits WHERE kind = 'direct');
		UPDATE chat_messages cm SET
			edit_count = (SELECT count(*) FROM chat_message_edits e WHERE e.message_id = cm.id),
			edited_at = (SELECT max(e.created_at) FROM chat_message_edits e
				WHERE e.message_id = cm.id)
		WHERE cm.deleted_at IS NULL
		AND cm.id IN (SELECT message_id FROM haychat_v1_edits WHERE kind = 'room');

		WITH removed AS (UPDATE attachments a SET state = 3, removed_at = now(),
			removal_kind = 4 -- MessageDeleted, as the server's own delete writes
			FROM haychat_v1_files f WHERE f.id = a.id RETURNING a.*)
		INSERT INTO attachment_removals (blob_id, owner_user_id, removed_by_user_id, removed_at,
			reason, room_id, direct, encrypted, chat_message_id, direct_message_id, name)
		SELECT blob_id, owner_user_id, NULL, removed_at, 'Message deleted', room_id,
			direct_message_id IS NOT NULL, encrypted, chat_message_id, direct_message_id,
			CASE WHEN encrypted THEN NULL ELSE name END FROM removed ORDER BY id;

		DELETE FROM room_key_envelopes WHERE substring(envelope FROM 1 FOR 1) = '\x01';

		EXECUTE countSQL INTO counts;
		RAISE NOTICE 'after: %', counts;
		IF foundFiles > 1000 THEN
			RAISE NOTICE 'restart the server to delete all % files; its hourly pass deletes '
				'only 1000', foundFiles;
		END IF;
	ELSE
		RAISE NOTICE 'nothing changed; add -v confirm=1 to delete, which cannot be undone';
	END IF;
	DROP TABLE haychat_v1_files, haychat_v1_edits, haychat_v1_messages, haychat_v1_chains;
END
$$;

COMMIT;
