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
// Once the connection is back the router does what a start does for what it keeps in memory:
//
// - Restricted accounts, and the accounts and roles clients were last told of, are read again and
//   what differs is announced (router_database_changes.odin), so a ban or a role changed in the
//   meantime reaches its sessions. The registration mode is not kept: every sign-in reads it.
// - The video settings are read again and announced if they differ.
// - Every session gets fresh lists of its rooms, the accounts it sees and its direct
//   conversations. At most one request per outage was carried out without the router hearing of
//   it, and its announcement went to nobody: a room made or changed, a member added or removed, a
//   member log entry of an encrypted room (clients fetch the log once a room's version in the list
//   is above theirs), a conversation. A client that signed in just before the outage got no
//   lists at all. The room list also corrects voice (MainRouterState_voiceFollowRoomList).
// - Every session gets its count of open message reports, and the pass that deletes old ones runs
//   again (router_message_reports.odin).
// - An attachment sweep or startup scan whose answer was lost may have deleted rows whose files
//   nobody deleted then: both run again. Uploads need nothing: a refused one is over for its
//   client, and its row and files go with the sweeper after an hour.
//
// Not healed: a message, an edit or a delete that was committed while its answer was lost. Its
// sender was told to check, and readers see it when they next fetch that history. And an
// encryption key published in the outage: the client publishes it again when it next connects.
// And a device list (#86) that was stored while its answer was lost: a session of a device that it
// removed goes on until it ends by itself, and nobody hears ServerUserDevicesChanged. No client can
// send one before DEVICE_LISTS_ENABLED; whoever enables it has to read the lists again here.

MainRouterState_databaseConnectionChanged :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	connected: bool,
) {
	state.databaseDisconnected = !connected
	if !connected {
		return
	}
	// The next tick reads them: first the changes whose read failed, then everything.
	retry := &state.databaseChangesRetry
	retry.loadRestricted = true
	retry.loadAccounts = true
	retry.failures = 0
	retry.waiting = true
	retry.dueAt = time.tick_now()

	if !state.video.loadPending {
		MainRouterState_videoLoadSettings(pm, state)
	}

	// Only what an append announced after a join check was sent matters here (#77), and nothing is
	// in the database now. A version it is behind on comes with the room lists; one it is ahead
	// of, from a member log an admin truncated in the lost request, would never be corrected.
	clear(&state.roomLogVersions)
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
