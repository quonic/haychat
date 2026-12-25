package server

import "../common"
import "core:time"

// The database worker's connection in the router (#276; database_connection.odin has the worker).
//
// While there is none, every request is refused at once, by the worker, through the refusal it
// has anyway: the router keeps no queue and asks nothing again for a client. Sessions stay, and
// voice, video and running transfers go on, since none of them needs the database to go on.
// What the router asks for itself waits: the reads of changes made in the database, the video
// settings and the attachment sweeper.
//
// Once the connection is back the router first finds out what became of the messages, edits,
// deletes, file removals and registration modes whose answer was lost, and announces those that
// were stored (#329, router_unknown_outcomes.odin). Then it does what a start does for what it
// keeps in memory:
//
// - Restricted accounts, and the accounts and roles clients were last told of, are read again and
//   what differs is announced (router_database_changes.odin), so a ban or a role changed in the
//   meantime reaches its sessions. The registration mode is not kept: every sign-in reads it.
// - The video settings are read again and announced if they differ.
// - Every session gets fresh lists of its rooms, the accounts it sees and its direct
//   conversations. At most one request per outage was carried out without the router hearing of
//   it, and its announcement went to nobody: a room made or changed, a member added or removed, a
//   member log entry of an encrypted room (clients fetch the log once a room's version in the list
//   is above theirs). A client that signed in just before the outage got no
//   lists at all. The room list also corrects voice (MainRouterState_voiceFollowRoomList).
// - Which devices accounts have (#86): a device list may have been stored while its answer was
// lost.
//   Every account with a list from that time is announced as if it had just come: the sessions of
//   the devices it removed end, and whoever may see the account hears ServerUserDevicesChanged. The
//   encrypted rooms whose member log lacks a device get it (MainRouterState_repairDevices).
// - Every session gets its count of open message reports, and the pass that deletes old ones runs
//   again (router_message_reports.odin).
// - An attachment sweep or startup scan whose answer was lost may have deleted rows whose files
//   nobody deleted then: both run again. Uploads need nothing: a refused one is over for its
//   client, and its row and files go with the sweeper after an hour.
//
// Not healed, each only when it is the one request whose answer was lost and it was stored all the
// same. Whoever asked was told to check:
//
// - A page that is open keeps what it showed until it is opened again or the next change comes: a
//   room's members and permissions, an admin's list of every room, sign-up requests, invite codes.
// - A kick is in the moderation log, and the person is still connected. An approved applicant who
//   waits gets in when they next connect. An invite code that was made was never shown to anyone;
//   it is in the list and can be revoked. An encrypted room that was made has no member log and
//   no members; an admin can delete it. A member log an admin truncated has a lower version than
//   clients know, so they do not fetch it before their next append or message is refused.
// - An encryption key: its client publishes it again when it next connects, and until then
//   whoever seals to the old one is refused and fetches the new one (ServerSealRefused).

MainRouterState_databaseConnectionChanged :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	connected: bool,
) {
	state.databaseDisconnected = !connected
	if !connected {
		if state.databaseLostAt == {} {
			state.databaseLostAt = time.tick_now()
		}
		return
	}
	// First, so that the unread counts in the lists below include what readers hear of before.
	MainRouterState_askUnknownOutcomes(pm, state)
	// The next tick reads them: first the changes whose read failed, then everything.
	retry := &state.databaseChangesRetry
	retry.loadRestricted = true
	retry.loadAccounts = true
	retry.repairDevices = true
	retry.failures = 0
	retry.waiting = true
	retry.dueAt = time.tick_now()

	if !state.video.loadPending {
		MainRouterState_videoLoadSettings(pm, state)
	}

	// Only what an append announced after a join check was sent matters here (#77), and nothing is
	// in the database now. A version it is behind on comes with the room lists; one it is ahead
	// of, from a member log an admin truncated in the lost request, would never be corrected.
	clear(&state.roomLogHeads)
	for peerID, session in state.peerSessions {
		if !session.isAuthenticated {
			continue
		}
		userID := session.authenticatedUserID
		MainRouterState_enqueueChannelDatabaseRequest(
			pm,
			state,
			peerID,
			common.DatabaseRoomListRequest{userId = userID},
			PendingDBRequest{requestType = .ListRooms},
		)
		MainRouterState_enqueueChannelDatabaseRequest(
			pm,
			state,
			peerID,
			common.DatabaseDirectConversationListRequest{userId = userID},
			PendingDBRequest{requestType = .ListDirectConversations},
		)
	}
	MainRouterState_resendAllUserLists(pm, state)
	MainRouterState_messageReportsDatabaseBack(pm, state, time.tick_now())
	MainRouterState_attachmentsDatabaseBack(state, time.tick_now())
}
