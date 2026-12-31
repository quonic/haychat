package server

import "../common"

// Files kept for a message report (#316, migration 33). Who deletes their own message while a
// report that lists its files is open must not take the evidence along, so the delete leaves the
// files on the disk and notes until when in attachments.held_until,
// common.MESSAGE_REPORT_FILES_KEPT_DAYS after the delete. An admin can also remove a file from
// their own message, and that leaves it on the disk in the same way. In everything else such a row
// is the Removed tombstone it always was: state 3, removal kind MessageDeleted or Admin, refused to
// its readers and its owner, reported to them as removed. Only these places look at held_until, and
// none of them may tell the sender, or anybody who does not handle the report:
//
// - a download through the report (DATABASE_ATTACHMENT_DOWNLOAD_CHECK_SQL) and its listing
//   (DATABASE_LIST_MESSAGE_REPORTS_SQL), by DATABASE_HANDLES_REPORT_SQL at that moment;
// - the capacity (DATABASE_ATTACHMENT_STORED_BYTES_SQL) and the total an admin sees of it,
//   which leaves out what is held of the asking admin's own;
// - Remove attachment by another admin, deploy/sql/remove-attachment.sql and a file found
//   missing, which end the hold and tell no reader;
// - the answer of a delete or a removal to the router, also when it was lost and is looked up
//   (database_unknown_outcomes.odin), so that the router leaves the files on the disk.
//
// A sender who is an admin sees more than others, and two traces are left to them, which are
// accepted: a gap in the IDs of the removal log (DATABASE_ATTACHMENT_REMOVALS_SQL), and the disk's
// free space beside a total without their files.
//
// Only the report of the original lists the files, because its sender signed them with that
// version. The report of an edit has none, so it keeps none: nobody could open them through it.
//
// held_until is set once, by the delete or the removal, whichever comes first, and never again: a
// report filed after the files went holds nothing. The hold ends when the last open report that
// lists the file is closed (in that statement), at held_until, or with the row, which goes with
// its room. An ended hold leaves held_until in the past, and the hourly pass deletes the file like
// that of every other tombstone (DATABASE_ATTACHMENT_TOMBSTONE_FILES_SQL) until it is known to be
// gone, which clears held_until: so an answer that was lost, or a change made in SQL, costs an hour
// and never leaves a file behind.

// How long the files stay at most, from the delete on.
DATABASE_REPORTED_FILES_KEPT_SQL :: "interval '30 days'"

// Whether the row a of attachments is held.
DATABASE_ATTACHMENT_HELD_SQL :: "COALESCE(a.held_until > now(), false)"

// The bytes that count toward the server's capacity: all that is on the disk or reserved, so also
// the held files. An owner's quota is another matter and goes by the state alone, at an upload as
// in the figure at sign-in and in an admin's list of accounts: whoever deletes a message with a
// full quota can upload again at once, reported or not. Only a server at its capacity does not get
// the space back, which says nothing about whose files it keeps.
//
// Two sums, because each has an index (attachments_live_by_owner, which holds the sizes too, and
// attachments_by_held_until) and one condition for both has none. No row is in both: only a Removed
// row has held_until (attachments_held_removed).
DATABASE_ATTACHMENT_STORED_BYTES_SQL ::
	"((SELECT COALESCE(sum(size), 0) FROM attachments WHERE state <> 3) + " +
	"(SELECT COALESCE(sum(size), 0) FROM attachments WHERE held_until > now()))"

// Whether a report that lists the row a (of attachments) is open. OPEN + a condition on the
// reports o that count ("true" for all) + CLOSE. The message has to be there still: a report
// outlives its room, and must not keep a file whose message went with the room.
DATABASE_ATTACHMENT_REPORT_OPEN_SQL ::
	"EXISTS (SELECT 1 FROM message_report_files lf JOIN message_reports o " +
	"ON o.id = lf.report_id WHERE lf.blob_id = a.blob_id AND o.closed_at IS NULL " +
	"AND (o.chat_message_id = a.chat_message_id OR o.direct_message_id = a.direct_message_id) AND "
DATABASE_ATTACHMENT_REPORT_CLOSE_SQL :: ")"

// attachments.held_until as a delete statement by $1 sets it on the files a of the message of
// target, which tombstone t (id, deleted_at) deletes: a date when $1 is the message's sender and
// a report that lists the file is open, else NULL. A moderator's delete of somebody else's message
// holds nothing, whether it answers a report or not.
DATABASE_ATTACHMENT_HOLD_ON_DELETE_SQL ::
	"CASE WHEN (SELECT sender_user_id FROM target) = $1::bigint AND " +
	DATABASE_ATTACHMENT_REPORT_OPEN_SQL + "true" + DATABASE_ATTACHMENT_REPORT_CLOSE_SQL +
	" THEN t.deleted_at + " + DATABASE_REPORTED_FILES_KEPT_SQL + " END"

// attachments.held_until as DATABASE_ATTACHMENT_TOMBSTONE_BODY_SQL sets it on the file a that
// remover (of actor) removes: a date when it is the remover's own and an open report lists it, as
// if they had deleted the message; now when it was held already (t.held), which ends that hold;
// else NULL. A file found missing has no remover, so there is nothing to hold.
DATABASE_ATTACHMENT_HOLD_ON_REMOVAL_SQL ::
	"CASE WHEN t.held THEN now() " +
	"WHEN a.owner_user_id = (SELECT remover FROM actor) AND " +
	DATABASE_ATTACHMENT_REPORT_OPEN_SQL + "true" + DATABASE_ATTACHMENT_REPORT_CLOSE_SQL +
	" THEN now() + " + DATABASE_REPORTED_FILES_KEPT_SQL + " END"

// The blobs of a delete that their files stay for (nil: all go).
databaseBlobIsHeld :: proc(
	held: []common.AttachmentBlobID,
	blobID: common.AttachmentBlobID,
) -> bool {
	for other in held {
		if other == blobID {
			return true
		}
	}
	return false
}
